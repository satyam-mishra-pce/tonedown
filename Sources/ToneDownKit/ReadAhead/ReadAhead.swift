import Foundation

/// Bleeps local video and audio files from marks found ahead of time.
///
/// When a player has a file open, ToneDown reads the file itself: the
/// recognizer hears all of it, with full context, well before the player gets
/// there. A waveform lock then finds where the player is by matching the live
/// sound against the file, and every mark gets an exact place in the delay
/// line. No word has to be recognized in the fraction of a second before it
/// plays, so the bleep covers the whole word.
public actor ReadAhead {
    public struct Status: Sendable, Equatable {
        public enum Phase: Sendable, Equatable {
            /// No file is known.
            case idle
            /// A file is open; ToneDown is reading it or waiting to hear it.
            case reading
            /// The live sound is matched to the file.
            case following
        }
        public var phase: Phase = .idle
        /// The file's name, for display.
        public var title: String?
        /// Share of the file listened to so far, 0...1.
        public var scanned: Double = 0
        /// Whether the sound about to play has been listened to, so the marks
        /// for it are complete and nothing else needs to listen live.
        public var covered = false

        public init() {}
    }

    public enum Event: Sendable {
        case status(Status)
        case censored(CensorEvent)
        /// Words about to play, for live captions while the live detector rests.
        case captions([CaptionWord])
    }

    private static let log = Log("readahead")
    /// Connection number for look-ahead sessions that belong to local files.
    public static let connection = -1
    /// Marks are placed this far ahead of the capture head.
    static let horizon = 3.0
    /// The sound from the playhead to this far ahead must be scanned before the lock counts as covering it.
    static let coverAhead = 1.5
    static let maxFiles = 3
    static let maxDuration = 6 * 3600.0

    private let core: CensorCore
    private let board: MarkBoard
    private let service: LookaheadService
    private let onEvent: @Sendable (Event) -> Void

    private struct File {
        var id: Int
        var url: URL
        var key: LookaheadKey
        var audio: MediaFileAudio
        var marks: [LookaheadMark] = []
        var scanned = IntervalSet()
        var lastSeen: ContinuousClock.Instant
        var decode: Task<Void, Never>?
        var decodedSeconds = 0.0
        /// Marks already reported as bleeped, by start time in milliseconds.
        var reported = Set<Int>()
    }

    private var files: [Int: File] = [:]
    private var opening = Set<URL>()
    private var failed: [URL: ContinuousClock.Instant] = [:]
    private var nextID = 1
    private let lock = WaveformLock()
    private var position: WaveformLock.Position?
    private var status = Status()
    private var closed = false
    private var lastPlayheadUpdate = ContinuousClock.now
    /// File time through which captions have been handed out under the current lock.
    private var captionedThrough = 0.0
    /// Marks waiting for their first frame to play, to be reported then.
    private var pendingReports: [(file: Int, mark: LookaheadMark, frames: Range<Int64>, inTime: Bool)] = []

    public init(core: CensorCore, board: MarkBoard, service: LookaheadService,
                onEvent: @escaping @Sendable (Event) -> Void) {
        self.core = core
        self.board = board
        self.service = service
        self.onEvent = onEvent
    }

    // MARK: Files

    /// Tells ToneDown which media files players have open right now. New
    /// ones are opened and read; ones that stay away for a while are dropped.
    public func setCandidates(_ urls: [URL]) async {
        guard !closed else { return }
        let now = ContinuousClock.now
        let wanted = Set(urls)
        for id in files.keys where wanted.contains(files[id]!.url) { files[id]!.lastSeen = now }
        for (id, file) in files where now - file.lastSeen > .seconds(20) { await close(id) }
        for url in urls where !files.values.contains(where: { $0.url == url }) && !opening.contains(url) {
            if let when = failed[url], now - when < .seconds(120) { continue }
            guard files.count + opening.count < Self.maxFiles else { break }
            opening.insert(url)
            Task { await self.open(url) }
        }
    }

    /// Opens one file directly (tools and tests).
    public func add(_ url: URL) async {
        guard !files.values.contains(where: { $0.url == url }), !opening.contains(url) else { return }
        opening.insert(url)
        await open(url)
    }

    private func open(_ url: URL) async {
        defer { opening.remove(url) }
        let audio: MediaFileAudio
        do {
            audio = try await MediaFileAudio(url: url)
        } catch {
            Self.log.info("Can't read ahead in \(url.lastPathComponent, privacy: .title): \(error.localizedDescription, privacy: .public)")
            failed[url] = .now
            return
        }
        // The engine may have stopped while the file was being opened.
        guard audio.duration <= Self.maxDuration, !closed else {
            failed[url] = .now
            return
        }
        let id = nextID
        nextID += 1
        let key = LookaheadKey(connection: Self.connection, media: "file-\(id)")
        var file = File(id: id, url: url, key: key, audio: audio, lastSeen: .now)
        await service.open(key, source: audio) { [weak self] update in
            Task { await self?.received(update, for: id) }
        }
        // Until the lock says otherwise, the start of the file is the best guess.
        await service.updatePlayhead(key, time: 0, rate: 1, paused: true, duration: audio.duration)
        // The engine may have stopped during those calls: don't leave a session listening to the file.
        guard !closed else {
            await service.close(key)
            return
        }
        // Cancelled when the file is closed, so holding the actor here is fine.
        let owner = self
        file.decode = Task.detached(priority: .userInitiated) {
            await Self.decodeFeatures(of: audio) { features, seconds in
                await owner.appendFeatures(features, decodedSeconds: seconds, for: id)
            }
        }
        files[id] = file
        Self.log.info("Reading ahead in \(url.lastPathComponent, privacy: .title) (\(audio.duration, format: .fixed(precision: 0)) s)")
        refreshStatus()
    }

    private func close(_ id: Int) async {
        guard let file = files.removeValue(forKey: id) else { return }
        file.decode?.cancel()
        for change in lock.removeReference(id) { await handle(change) }
        pendingReports.removeAll { $0.file == id }
        await service.close(file.key)
        Self.log.info("Stopped reading ahead in \(file.url.lastPathComponent, privacy: .title)")
        refreshStatus()
    }

    /// Drops every file (the engine is stopping).
    public func closeAll() async {
        closed = true
        for id in Array(files.keys) { await close(id) }
        board.clear(source: .readAhead)
    }

    /// Decodes a file's sound once, start to end, into lock features, and
    /// hands them over in pieces as it goes: the first after 2 s of audio,
    /// then every 30 s. So the lock can find the player in a long film
    /// before the whole of it is decoded.
    private static func decodeFeatures(of audio: MediaFileAudio,
                                       deliver: @escaping @Sendable (AudioFeatures, Double) async -> Void) async {
        let (pieces, continuation) = AsyncStream<(AudioFeatures, Double)>.makeStream()
        // The decoder calls back synchronously, so a second task carries the pieces to the actor.
        let carrier = Task {
            for await (piece, seconds) in pieces { await deliver(piece, seconds) }
        }
        let extractor = FeatureExtractor()
        var piece = AudioFeatures()
        var decoded = 0          // samples fed to the extractor so far
        var delivered = 0        // frames handed over so far
        var pieceFrames = Int(2 * AudioFeatures.framesPerSecond)
        let rate = MediaFileAudio.sampleRate
        do {
            try audio.decodeAll { start, samples in
                // Keep the features on the file's own timeline: a gap in the
                // sound (or a track that starts late) becomes silence, and a
                // stretch that overlaps what came before is dropped.
                let expected = Int((start * rate).rounded())
                var chunk = samples
                if expected > decoded + 16 {
                    let silence = [Float](repeating: 0, count: min(expected - decoded, Int(600 * rate)))
                    silence.withUnsafeBufferPointer { _ = extractor.process($0, into: &piece) }
                    decoded += silence.count
                } else if expected < decoded - 16 {
                    let overlap = min(samples.count, decoded - expected)
                    chunk = UnsafeBufferPointer(rebasing: samples[overlap...])
                }
                extractor.process(chunk, into: &piece)
                decoded += chunk.count
                if piece.count >= pieceFrames {
                    delivered += piece.count
                    continuation.yield((piece, Double(delivered) / AudioFeatures.framesPerSecond))
                    piece = AudioFeatures()
                    pieceFrames = Int(30 * AudioFeatures.framesPerSecond)
                }
                return !Task.isCancelled
            }
        } catch {
            log.error("Decoding failed: \(error.localizedDescription, privacy: .public)")
        }
        if piece.count > 0, !Task.isCancelled {
            delivered += piece.count
            continuation.yield((piece, Double(delivered) / AudioFeatures.framesPerSecond))
        }
        continuation.finish()
        if Task.isCancelled { carrier.cancel() }
        await carrier.value
    }

    private func appendFeatures(_ features: AudioFeatures, decodedSeconds: Double, for id: Int) {
        guard files[id] != nil else { return }
        files[id]!.decodedSeconds = decodedSeconds
        lock.appendReference(id, features: features)
    }

    private func received(_ update: LookaheadUpdate, for id: Int) {
        guard files[id] != nil else { return }
        files[id]!.marks = update.marks
        files[id]!.scanned = update.scanned
        applyMarks()
        refreshStatus()
    }

    // MARK: Live audio

    /// Runs until cancelled: feeds the lock with the captured audio and keeps
    /// the delay line's marks in step with it.
    public func run() async {
        let rate = core.sampleRate
        let resampler = Resampler(from: rate, to: AudioFeatures.sampleRate)
        var sourcePosition = core.writePosition
        var idle = true
        while !Task.isCancelled {
            guard lock.hasReferences else {
                // Nothing to match against: don't touch the audio at all.
                idle = true
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            if idle {
                idle = false
                sourcePosition = core.writePosition
                resampler.reset()
            }
            let write = core.writePosition
            var changes: [WaveformLock.Change] = []
            while sourcePosition < write {
                let wanted = Int(min(write - sourcePosition, Int64(resampler.maxInputFrames)))
                guard let read = resampler.withInputBuffer({ core.readMono(from: sourcePosition, into: $0, count: wanted) }) else {
                    // Fell too far behind (the Mac slept): start again from here.
                    sourcePosition = write
                    resampler.reset()
                    break
                }
                if read == 0 { break }
                let startTime = Double(sourcePosition) / rate
                resampler.process(frames: read) { samples in
                    changes.append(contentsOf: lock.ingest(samples, startTime: startTime))
                }
                sourcePosition += Int64(read)
            }
            for change in changes { await handle(change) }
            if let before = position {
                position = lock.position
                if let after = position, abs(after.offset - before.offset) > 0.008 {
                    // The stream slipped: sound was dropped or repeated between the player and the tap.
                    Self.log.info("The stream slipped by \((after.offset - before.offset) * 1000, format: .fixed(precision: 0)) ms at \(after.fileTime(atLive: after.verifiedThrough), format: .fixed(precision: 1)) s")
                }
                applyMarks()
                await reportPlayhead()
            }
            report()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func frame(atLive time: Double) -> Int64 {
        Int64((time * core.sampleRate).rounded())
    }

    private func handle(_ change: WaveformLock.Change) async {
        switch change {
        case .locked(let found):
            position = found
            captionedThrough = found.fileTime(atLive: Double(core.playPosition) / core.sampleRate)
            lastPlayheadUpdate = .now - .seconds(10)
            await reportPlayhead()
            applyMarks()
            if let file = files[found.reference] {
                Self.log.info("Following \(file.url.lastPathComponent, privacy: .title) at \(found.fileTime(atLive: found.verifiedThrough), format: .fixed(precision: 1)) s")
            }
        case .lost(let time):
            // Marks placed for sound after the break belong to a place the player has left.
            // Forget the place before anything waits: an update from the
            // look-ahead service arriving meanwhile must not put those marks back.
            let from = frame(atLive: time)
            let old = position
            position = nil
            Self.log.info("Lost the place at \(old?.fileTime(atLive: time) ?? -1, format: .fixed(precision: 1)) s: \(self.lock.lastFailure, privacy: .public)")
            board.clear(source: .readAhead, from: from)
            pendingReports.removeAll { $0.frames.lowerBound >= from }
            if let old, let file = files[old.reference] {
                await service.updatePlayhead(file.key, time: old.fileTime(atLive: time), rate: 1, paused: true,
                                             duration: file.audio.duration)
            }
        }
        refreshStatus()
    }

    /// Tells the look-ahead service where the player is, so it listens there first.
    private func reportPlayhead() async {
        guard let position, let file = files[position.reference] else { return }
        let now = ContinuousClock.now
        guard now - lastPlayheadUpdate >= .milliseconds(500) else { return }
        lastPlayheadUpdate = now
        let live = Double(core.writePosition) / core.sampleRate
        let at = position.fileTime(atLive: live)
        await service.updatePlayhead(file.key, time: at, rate: 1, paused: false, duration: file.audio.duration)
        // Captions for the next second or so of the file, placed where they will play.
        let until = at + 1.5
        if until > captionedThrough {
            let words = await service.words(file.key, in: captionedThrough..<until)
            captionedThrough = until
            if !words.isEmpty, self.position?.reference == position.reference {
                onEvent(.captions(words.map { word in
                    CaptionWord(text: word.text, range: frame(atLive: position.liveTime(ofFile: word.start))
                                    ..< max(frame(atLive: position.liveTime(ofFile: word.end)), frame(atLive: position.liveTime(ofFile: word.start)) + 1))
                }))
            }
        }
        refreshStatus()
    }

    // MARK: Marks

    /// Places the marks for the sound between the playback head and a few
    /// seconds past the capture head, under the current lock.
    private func applyMarks() {
        guard let position, let file = files[position.reference] else { return }
        let rate = core.sampleRate
        let play = core.playPosition
        let from = max(play, frame(atLive: position.validFrom))
        let to = core.writePosition + Int64(Self.horizon * rate)
        guard from < to else { return }
        let fileFrom = position.fileTime(atLive: Double(from) / rate)
        let fileTo = position.fileTime(atLive: Double(to) / rate)
        var ranges: [Range<Int64>] = []
        for mark in file.marks where mark.end > fileFrom && mark.start < fileTo {
            let range = frame(atLive: position.liveTime(ofFile: mark.start)) ..< frame(atLive: position.liveTime(ofFile: mark.end))
            ranges.append(range)
            let id = Int((mark.start * 1000).rounded())
            if !file.reported.contains(id), !pendingReports.contains(where: { $0.file == file.id && $0.mark.start == mark.start }) {
                pendingReports.append((file.id, mark, range, range.lowerBound >= play))
            }
        }
        board.replace(ranges, in: from..<to, source: .readAhead)
    }

    /// Reports each mark once, when its first frame plays.
    private func report() {
        guard !pendingReports.isEmpty else { return }
        let play = core.playPosition
        let rate = core.sampleRate
        var remaining: [(file: Int, mark: LookaheadMark, frames: Range<Int64>, inTime: Bool)] = []
        for pending in pendingReports {
            guard pending.frames.lowerBound <= play else {
                remaining.append(pending)
                continue
            }
            guard files[pending.file] != nil, board.ranges(of: .readAhead).contains(where: { $0.overlaps(pending.frames) }) else { continue }
            files[pending.file]!.reported.insert(Int((pending.mark.start * 1000).rounded()))
            onEvent(.censored(CensorEvent(id: UUID(), text: pending.mark.masked, category: pending.mark.category,
                                          range: pending.frames,
                                          leadSeconds: pending.inTime ? Double(pending.frames.lowerBound - play) / rate + 0.25 : -0.1,
                                          missedSeconds: pending.inTime ? 0 : 0.1, detectionLatency: 0, detectedAt: Date())))
        }
        pendingReports = remaining
    }

    // MARK: Status

    private func refreshStatus() {
        var fresh = Status()
        if let position, let file = files[position.reference] {
            fresh.phase = .following
            fresh.title = file.url.lastPathComponent
            fresh.scanned = scannedShare(file)
            let live = Double(core.writePosition) / core.sampleRate
            let at = position.fileTime(atLive: live)
            let end = min(file.audio.duration, at + Self.coverAhead)
            fresh.covered = at >= end || file.scanned.interval(containing: max(0, at))?.upperBound ?? -1 >= end - 0.05
        } else if let file = files.values.max(by: { $0.lastSeen < $1.lastSeen }) {
            fresh.phase = .reading
            fresh.title = file.url.lastPathComponent
            fresh.scanned = scannedShare(file)
        }
        guard fresh != status else { return }
        status = fresh
        onEvent(.status(fresh))
    }

    private func scannedShare(_ file: File) -> Double {
        let total = file.scanned.ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound }
        return min(1, total / max(file.audio.duration, 1))
    }

    public var currentStatus: Status { status }
    public var currentPosition: WaveformLock.Position? { position }
}
