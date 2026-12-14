import AVFoundation
import CoreMedia
import Foundation
import Speech

/// A stretch of a title to bleep, in media time (seconds on the video's own
/// timeline, the same clock as `HTMLMediaElement.currentTime`).
public struct LookaheadMark: Sendable, Equatable, Codable {
    public enum Source: String, Sendable, Codable { case speech, captions }

    public var start: Double
    public var end: Double
    public var category: ProfanityCategory
    /// The word, masked ("f***"). The unmasked word never leaves the service.
    public var masked: String
    public var source: Source
}

/// What a page needs to gate a video's sound.
public struct LookaheadUpdate: Sendable {
    public var marks: [LookaheadMark]
    /// Media time ToneDown has listened to. Sound outside it hasn't been checked.
    public var scanned: IntervalSet
    /// Media time whose audio ToneDown has received. Received but not yet
    /// scanned sound is about to be checked; pages hold it back briefly.
    public var received: IntervalSet
    /// Set when this video's audio can't be read (encrypted, unknown codec).
    public var failure: String?
}

/// Audio a look-ahead session can pull on demand, instead of having it pushed:
/// a local file, which is all there from the start.
public protocol LookaheadAudioSource: Sendable {
    var duration: Double { get }
    /// 16 kHz mono samples for `range`, or nil if they can't be read.
    func samples(_ range: Range<Double>) async -> [Float]?
}

/// Identifies one video: a page's media element on one bridge connection.
public struct LookaheadKey: Hashable, Sendable, CustomStringConvertible {
    public var connection: Int
    public var media: String

    public init(connection: Int, media: String) {
        self.connection = connection
        self.media = media
    }

    public var description: String { "\(connection)/\(media)" }
}

/// Listens to web video before it plays.
///
/// A browser extension forwards the audio a player appends to its MediaSource,
/// usually 20 to 50 s ahead of the playhead. The service decodes it, transcribes
/// it with the on-device recognizer outward from the playhead, and returns the
/// media-time stretches to bleep. The page silences them itself, so there is no
/// delay: play, pause and seek stay instant.
public actor LookaheadService {
    private static let log = Log("lookahead")

    /// Audio after the playhead considered for scanning.
    static let horizon = 300.0
    /// Context transcribed on each side of the stretch a window decides.
    static let leftContext = 2.0
    static let rightContext = 1.5
    /// Stretch decided by a window when the playhead is close (keeps latency low) and otherwise.
    static let urgentCore = 2.5
    static let normalCore = 20.0
    /// When the playhead is already on unchecked sound (after a seek), the page
    /// is holding it silent: decide a short stretch with less context, fast.
    static let immediateCore = 1.5
    static let immediateContext = 1.0
    /// Audio that plays later than this can wait until a full window's worth has arrived.
    static let soonLead = 12.0
    static let bulkMinimum = 8.0
    /// The second pass re-hears audio the first pass decided, on a different window grid.
    /// The recognizer misses different words depending on where windows start.
    static let secondPassCore = 11.0
    static let secondPassMinimum = 4.0
    /// A local file is all there and nobody is waiting on it, so it gets two
    /// more passes with long windows. Each pass finds a few words the others miss.
    static let filePassCores = [secondPassCore, 47.0, 61.0]
    /// Marks known ahead cost no reaction time, so they can afford wider
    /// padding than live ones: word timings from different windows differ by
    /// up to a tenth of a second.
    static let minimumPad = 0.1
    /// Audio kept behind the playhead, for rewinds.
    static let keepBehind = 30.0

    public typealias Sink = @Sendable (LookaheadUpdate) -> Void

    private var sessions: [LookaheadKey: Session] = [:]
    private var filter: ProfanityFilter
    private var configuration: DetectorConfiguration
    private var wake: CheckedContinuation<Void, Never>?
    private var analyzerFormat: AVAudioFormat?
    private var consecutiveFailures = 0
    public private(set) var isReady = false

    /// Called after every transcribed window (for diagnostics).
    private var onWindow: (@Sendable (WindowStats) -> Void)?

    public struct WindowStats: Sendable {
        public var key: LookaheadKey
        public var core: Range<Double>
        public var audioSeconds: Double
        public var processingSeconds: Double
        /// How far ahead of the playhead the decided stretch started (negative: already playing).
        public var lead: Double
    }

    public init(filter: ProfanityFilter, configuration: DetectorConfiguration) {
        self.filter = filter
        self.configuration = configuration
    }

    public func setWindowObserver(_ observer: (@Sendable (WindowStats) -> Void)?) { onWindow = observer }

    // MARK: Settings

    public func update(filter: ProfanityFilter) {
        guard filter != self.filter else { return }
        self.filter = filter
        for session in sessions.values {
            session.rebuildMarks(filter: filter, configuration: configuration)
            session.send()
        }
    }

    public func update(configuration: DetectorConfiguration) {
        let localeChanged = configuration.localeIdentifier != self.configuration.localeIdentifier
        self.configuration = configuration
        if localeChanged { analyzerFormat = nil }
        for session in sessions.values {
            session.rebuildMarks(filter: filter, configuration: configuration)
            session.send()
        }
    }

    // MARK: Sessions

    public func open(_ key: LookaheadKey, sink: @escaping Sink) {
        sessions[key] = Session(key: key, sink: sink)
    }

    /// Opens a session whose audio is all available from the start (a local
    /// file). The whole of it gets scanned, nearest the playhead first.
    public func open(_ key: LookaheadKey, source: any LookaheadAudioSource, sink: @escaping Sink) {
        let session = Session(key: key, sink: sink)
        session.source = source
        session.duration = source.duration
        session.extraPasses = Self.filePassCores.map { ExtraPass(core: $0) }
        sessions[key] = session
        signal()
    }

    /// Seconds of a session's audio scanned so far, and its length if known.
    public func progress(_ key: LookaheadKey) -> (scanned: Double, duration: Double?)? {
        guard let session = sessions[key] else { return nil }
        return (session.scanned.ranges.reduce(0) { $0 + $1.upperBound - $1.lowerBound }, session.duration)
    }

    public func close(_ key: LookaheadKey) {
        sessions[key] = nil
    }

    /// Drops every video of a connection (the browser went away).
    public func closeConnection(_ connection: Int) {
        sessions = sessions.filter { $0.key.connection != connection }
    }

    public func addTrack(_ key: LookaheadKey, track: String, mimeType: String) {
        guard let session = sessions[key] else { return }
        session.tracks[track] = AudioTrackPipeline(mimeType: mimeType)
    }

    /// Bytes from one `SourceBuffer.appendBuffer` call on an audio track.
    public func append(_ key: LookaheadKey, track: String, bytes: [UInt8], timestampOffset: Double) {
        guard let session = sessions[key], let pipeline = session.tracks[track] else { return }
        let chunks = pipeline.append(bytes, timestampOffset: timestampOffset)
        for chunk in chunks {
            session.timeline.insert(chunk)
            session.received.insert(chunk.start..<chunk.end)
        }
        if !chunks.isEmpty { session.send() }
        if let failure = pipeline.failure, session.failure == nil {
            Self.log.error("\(key, privacy: .public): \(failure, privacy: .public)")
            session.failure = failure
            session.send()
        }
        if !chunks.isEmpty { signal() }
    }

    public func abort(_ key: LookaheadKey, track: String) {
        sessions[key]?.tracks[track]?.abort()
    }

    public func updatePlayhead(_ key: LookaheadKey, time: Double, rate: Double, paused: Bool, duration: Double?) {
        guard let session = sessions[key] else { return }
        session.playhead = Playhead(time: time, rate: rate, paused: paused, at: .now)
        if let duration, duration.isFinite, duration > 0 { session.duration = duration }
        signal()
    }

    /// Words heard so far, for tests and tools.
    public func words(_ key: LookaheadKey) -> [TimedWord] { sessions[key]?.words ?? [] }

    /// Words the first pass heard in a stretch of a session's audio, in order (for live captions).
    public func words(_ key: LookaheadKey, in range: Range<Double>) -> [TimedWord] {
        guard let words = sessions[key]?.words else { return [] }
        return words.filter { $0.start >= range.lowerBound && $0.start < range.upperBound }
    }
    public func update(for key: LookaheadKey) -> LookaheadUpdate? { sessions[key]?.makeUpdate() }
    public func bufferedSeconds(_ key: LookaheadKey) -> Double { sessions[key]?.timeline.totalSeconds ?? 0 }

    // MARK: Scheduling

    /// Runs until cancelled: picks the most urgent unscanned stretch across all
    /// videos, transcribes it, and sends the new marks.
    ///
    /// Two transcriptions can run at once: one slot is kept for sound the
    /// playhead is about to reach (after a seek the page holds it silent until
    /// it's checked), so it never waits behind a long background window.
    public func run() async {
        await withTaskGroup(of: Void.self) { group in
            while !Task.isCancelled {
                var started = false
                if !urgentRunning, let job = nextJob(urgentOnly: true) {
                    urgentRunning = true
                    started = true
                    sessions[job.key]?.claim(job)
                    group.addTask { await self.execute(job, urgentSlot: true) }
                }
                if !backgroundRunning, let job = nextJob(urgentOnly: false) {
                    backgroundRunning = true
                    started = true
                    sessions[job.key]?.claim(job)
                    group.addTask { await self.execute(job, urgentSlot: false) }
                }
                if !started { await idle() }
            }
            group.cancelAll()
        }
    }

    private var urgentRunning = false
    private var backgroundRunning = false

    /// Waits for new audio, a playhead change or a finished window.
    private func idle() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { wake = $0 }
        } onCancel: {
            Task { await self.signal() }
        }
    }

    private func execute(_ job: Job, urgentSlot: Bool) async {
        await perform(job)
        sessions[job.key]?.release(job)
        if urgentSlot { urgentRunning = false } else { backgroundRunning = false }
        signal()
    }

    /// Loads the speech model so the first window isn't slowed by it.
    public func prepare() async throws {
        let locale = configuration.locale
        try await SpeechWindowDetector.prewarm(locale: locale)
        analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [SpeechWindowDetector.makeTranscriber(locale: locale)])
        isReady = true
    }

    private func signal() {
        if let wake {
            self.wake = nil
            wake.resume()
        }
    }

    struct Job: Sendable {
        var key: LookaheadKey
        var core: Range<Double>
        var window: Range<Double>
        var score: Double
        var playhead: Double
        var pass = 1
        /// Sound the playhead reaches within a few seconds.
        var urgent: Bool { pass == 1 && score < 1000 }
    }

    private func nextJob(urgentOnly: Bool) -> Job? {
        let now = ContinuousClock.now
        var best: Job?
        for session in sessions.values where session.failure == nil {
            guard let job = session.nextJob(now: now, urgentOnly: urgentOnly) else { continue }
            if best == nil || job.score < best!.score { best = job }
        }
        return best
    }

    private func perform(_ job: Job) async {
        // The audio went away (evicted, or the video closed). It isn't counted as
        // heard: if the player appends it again, it gets scanned then.
        guard let session = sessions[job.key] else { return }
        let samples: ArraySlice<Float>
        if let source = session.source {
            guard let pulled = await source.samples(job.window) else {
                if sessions[job.key] === session, session.failure == nil {
                    session.failure = "ToneDown can't read this file's sound."
                    session.send()
                }
                return
            }
            samples = pulled[...]
        } else {
            guard let held = session.timeline.samples(job.window) else { return }
            samples = held
        }
        if analyzerFormat == nil {
            do { try await prepare() } catch {
                Self.log.error("Speech model unavailable: \(error.localizedDescription, privacy: .public)")
                fail(all: "The speech model isn't available.")
                return
            }
        }
        let locale = configuration.locale
        let clock = ContinuousClock.now
        let words: [TimedWord]
        do {
            guard let buffer = Self.makeBuffer(samples, format: analyzerFormat) else {
                // Can't happen with the analyzer formats in use; don't retry forever if it does.
                session.failure = "ToneDown can't prepare this sound for the recognizer."
                session.send()
                return
            }
            words = try await SpeechWindowDetector.transcribe(buffer, startTime: .zero, locale: locale)
            consecutiveFailures = 0
        } catch {
            consecutiveFailures += 1
            Self.log.error("Look-ahead transcription failed: \(error.localizedDescription, privacy: .public)")
            if consecutiveFailures >= 3 { fail(all: "Speech recognition failed: \(error.localizedDescription)") }
            try? await Task.sleep(for: .milliseconds(200))
            return
        }
        let elapsed = ContinuousClock.now - clock
        // The session may have closed, or been reset by a seek, while we waited.
        guard let current = sessions[job.key], current === session else { return }
        let shifted = words.map { TimedWord(text: $0.text, start: $0.start + job.window.lowerBound,
                                            end: $0.end + job.window.lowerBound) }
        session.apply(words: shifted, core: job.core, pass: job.pass)
        session.rebuildMarks(filter: filter, configuration: configuration)
        let playhead = session.playhead.estimate(at: .now)
        if session.source == nil {
            session.timeline.evict(outside: (playhead - Self.keepBehind)..<(playhead + Self.horizon + 60))
        }
        session.send()
        onWindow?(WindowStats(key: job.key, core: job.core, audioSeconds: job.window.upperBound - job.window.lowerBound,
                              processingSeconds: Double(elapsed.components.seconds)
                                  + Double(elapsed.components.attoseconds) / 1e18,
                              lead: job.core.lowerBound - job.playhead))
    }

    private func fail(all reason: String) {
        for session in sessions.values where session.failure == nil {
            session.failure = reason
            session.send()
        }
    }

    public static func makeBuffer(_ samples: ArraySlice<Float>, format: AVAudioFormat?) -> AVAudioPCMBuffer? {
        let rate = PCMTimeline.rate
        let target = format ?? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)!
        let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false)!
        guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { input.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        if target.sampleRate == rate, target.channelCount == 1, target.commonFormat == .pcmFormatFloat32 { return input }
        if target.sampleRate == rate, target.channelCount == 1, target.commonFormat == .pcmFormatInt16,
           let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(samples.count)) {
            output.frameLength = AVAudioFrameCount(samples.count)
            let out = output.int16ChannelData![0]
            var i = 0
            for sample in samples {
                out[i] = Int16(max(-1, min(1, sample)) * Float(Int16.max))
                i += 1
            }
            return output
        }
        // Any other analyzer format: let AVAudioConverter do it.
        guard let converter = AVAudioConverter(from: source, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity:
                  AVAudioFrameCount(Double(samples.count) * target.sampleRate / rate) + 64) else { return nil }
        var consumed = false
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed { status.pointee = .endOfStream; return nil }
            consumed = true
            status.pointee = .haveData
            return input
        }
        return error == nil ? output : nil
    }
}

// MARK: - Session

struct Playhead {
    var time: Double = 0
    var rate: Double = 1
    var paused: Bool = true
    var at: ContinuousClock.Instant = .now

    func estimate(at now: ContinuousClock.Instant) -> Double {
        guard !paused else { return time }
        let elapsed = now - at
        return time + (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * rate
    }
}

/// One video's state. Owned by the service actor.
final class Session {
    let key: LookaheadKey
    let sink: LookaheadService.Sink
    var tracks: [String: AudioTrackPipeline] = [:]
    var timeline = PCMTimeline()
    var scanned = IntervalSet()
    var received = IntervalSet()
    var words: [TimedWord] = []
    /// Passes after the first: audio it decided, heard again through windows
    /// that start in other places. The recognizer misses different words
    /// depending on where its windows start.
    var extraPasses = [ExtraPass(core: LookaheadService.secondPassCore)]
    /// Stretches being transcribed right now, by slot.
    var busyUrgent = IntervalSet()
    var busyBackground = IntervalSet()
    var marks: [LookaheadMark] = []
    var playhead = Playhead()
    var duration: Double?
    var failure: String?
    /// Set for sessions that pull their audio (local files).
    var source: (any LookaheadAudioSource)?

    /// What audio there is to scan.
    var coverage: IntervalSet {
        if let source { return IntervalSet([0..<source.duration]) }
        return timeline.coverage
    }

    /// The continuous stretch of audio holding `t`.
    func run(containing t: Double) -> Range<Double>? {
        if let source { return t >= 0 && t < source.duration ? 0..<source.duration : nil }
        return timeline.run(containing: t)
    }

    init(key: LookaheadKey, sink: @escaping LookaheadService.Sink) {
        self.key = key
        self.sink = sink
    }

    func makeUpdate() -> LookaheadUpdate {
        LookaheadUpdate(marks: marks, scanned: scanned, received: received, failure: failure)
    }

    func send() { sink(makeUpdate()) }

    /// The most useful stretch to transcribe next, scored so lower is more urgent.
    /// With `urgentOnly`, only sound the playhead reaches within a few seconds;
    /// that may repeat part of a background window in flight, for speed.
    func nextJob(now: ContinuousClock.Instant, urgentOnly: Bool = false) -> LookaheadService.Job? {
        let p = playhead.estimate(at: now)
        var todo = coverage.subtracting(scanned).subtracting(busyUrgent)
        if !urgentOnly { todo = todo.subtracting(busyBackground) }
        var best: LookaheadService.Job?
        let wholeFile = source != nil
        for gap in todo.ranges {
            // Sound that already played (and isn't about to play again) isn't worth the time.
            // A local file is scanned whole, since a seek can land anywhere at once.
            let behind = wholeFile && gap.upperBound <= p - 0.5
            let lo = behind ? gap.lowerBound : max(gap.lowerBound, p - 0.5)
            guard gap.upperBound - lo > 0.04, wholeFile || lo < p + LookaheadService.horizon,
                  let run = run(containing: lo + 1e-4) else { continue }
            let lead = behind ? 100_000 + (p - gap.upperBound) : lo - p
            let urgent = lead <= 3.0
            if urgentOnly && !urgent { continue }
            let immediate = lead <= 0.25
            let core = immediate ? LookaheadService.immediateCore
                : urgent ? LookaheadService.urgentCore : LookaheadService.normalCore
            var hi = min(gap.upperBound, lo + core)
            // A word cut off by the end of the decoded audio needs what comes next,
            // unless the title ends there.
            let titleEnds = duration.map { run.upperBound >= $0 - 0.3 } ?? false
            let growingEdge = !titleEnds && gap.upperBound >= run.upperBound - 1e-6
            if growingEdge {
                hi = min(hi, run.upperBound - (immediate ? LookaheadService.immediateContext : LookaheadService.rightContext))
            }
            let minimum = urgent ? 0.04 : lead <= LookaheadService.soonLead || !growingEdge
                ? 0.5 : LookaheadService.bulkMinimum
            guard hi - lo >= minimum else { continue }
            let left = immediate ? LookaheadService.immediateContext : LookaheadService.leftContext
            let right = immediate ? LookaheadService.immediateContext : LookaheadService.rightContext
            let window = max(run.lowerBound, lo - left) ..< min(run.upperBound, hi + right)
            let score = (urgent ? 0 : 1000) + (behind ? lead : abs(lo - p))
            if best == nil || score < best!.score {
                best = LookaheadService.Job(key: key, core: lo..<hi, window: window, score: score, playhead: p)
            }
        }
        guard !urgentOnly else { return best }
        // Later passes. For streamed video they wait until the first pass has
        // nothing to do. For a local file they take turns with it: hearing the
        // next minutes again matters more than a first hearing of sound an hour away.
        for index in extraPasses.indices {
            if let job = extraPassJob(index, playhead: p), best == nil || job.score < best!.score { best = job }
        }
        return best
    }

    func claim(_ job: LookaheadService.Job) {
        if job.pass >= 2 { extraPasses[job.pass - 2].busy.insert(job.core) }
        else if job.urgent { busyUrgent.insert(job.core) }
        else { busyBackground.insert(job.core) }
    }

    func release(_ job: LookaheadService.Job) {
        if job.pass >= 2 {
            if extraPasses.indices.contains(job.pass - 2) { extraPasses[job.pass - 2].busy.remove(job.core) }
        } else if job.urgent { busyUrgent.remove(job.core) }
        else { busyBackground.remove(job.core) }
    }

    private func extraPassJob(_ index: Int, playhead p: Double) -> LookaheadService.Job? {
        let pass = extraPasses[index]
        // Streamed audio: re-hear what the first pass has decided. A local file
        // is all there, so each pass walks the whole of it on its own grid:
        // following the first pass would give every pass the same windows.
        let wholeFile = source != nil
        let todo = (wholeFile ? coverage : scanned).subtracting(pass.scanned).subtracting(pass.busy)
        for gap in todo.ranges {
            let lo = max(gap.lowerBound, p + 0.5)
            guard gap.upperBound - lo > 0.04, wholeFile || lo < p + LookaheadService.horizon,
                  let run = run(containing: lo + 1e-4) else { continue }
            var hi = min(gap.upperBound, lo + pass.core)
            let titleEnds = duration.map { gap.upperBound >= $0 - 0.3 } ?? false
            if wholeFile {
                // Windows end on multiples of the pass's own length, so no two passes cut at the same places.
                let boundary = (lo / pass.core).rounded(.down) * pass.core + pass.core
                if boundary - lo >= LookaheadService.secondPassMinimum { hi = min(hi, boundary) }
            } else if !titleEnds && hi > gap.upperBound - 3 {
                // Don't end where the first pass's newest window ends, or both passes
                // would cut the same word. That tail is heard once the first pass moves on.
                hi = gap.upperBound - 3
            }
            hi = min(hi, run.upperBound - (titleEnds ? 0 : LookaheadService.rightContext))
            guard hi - lo >= LookaheadService.secondPassMinimum || (titleEnds && hi - lo > 0.04) else { continue }
            let window = max(run.lowerBound, lo - LookaheadService.leftContext)
                ..< min(run.upperBound, hi + LookaheadService.rightContext)
            let score = source == nil ? 5000 + lo - p : 1000 + (lo - p) + 150 * Double(index + 1)
            return LookaheadService.Job(key: key, core: lo..<hi, window: window, score: score, playhead: p, pass: index + 2)
        }
        return nil
    }

    /// Takes a window's words for the stretch it decided.
    func apply(words fresh: [TimedWord], core: Range<Double>, pass: Int = 1) {
        guard pass == 1 || extraPasses.indices.contains(pass - 2) else { return }
        var list = pass == 1 ? words : extraPasses[pass - 2].words
        list.removeAll { core.contains($0.mid) }
        let kept = list
        for word in fresh where core.contains(word.mid) {
            // Neighbouring windows can both claim a word at their shared edge.
            let duplicate = kept.contains { other in
                let overlap = min(other.end, word.end) - max(other.start, word.start)
                return overlap > 0.5 * max(0.01, min(other.end - other.start, word.end - word.start))
            }
            if !duplicate { list.append(word) }
        }
        list.sort { $0.start < $1.start }
        if pass == 1 {
            words = list
            scanned.insert(core)
        } else {
            extraPasses[pass - 2].words = list
            extraPasses[pass - 2].scanned.insert(core)
        }
    }

    func rebuildMarks(filter: ProfanityFilter, configuration: DetectorConfiguration) {
        func marks(in list: [TimedWord]) -> [LookaheadMark] {
            filter.matches(in: list.map(\.text)).map { match in
                let first = list[match.words.lowerBound], last = list[match.words.upperBound]
                let text = list[match.words].map(\.text).joined(separator: " ")
                let end = min(last.end, first.start + SpeechWindowDetector.plausibleDuration(of: text))
                return LookaheadMark(start: first.start - max(configuration.padBeforeSeconds, LookaheadService.minimumPad),
                                     end: max(end, first.start + 0.1) + max(configuration.padAfterSeconds, LookaheadService.minimumPad),
                                     category: match.category, masked: ProfanityFilter.masked(text), source: .speech)
            }
        }
        var result = marks(in: words)
        for pass in extraPasses {
            for mark in marks(in: pass.words) {
                // Passes usually hear the same word: keep one mark covering every hearing.
                let same = result.firstIndex { other in
                    let overlap = min(other.end, mark.end) - max(other.start, mark.start)
                    return overlap > 0.5 * min(other.end - other.start, mark.end - mark.start)
                }
                if let same {
                    result[same].start = min(result[same].start, mark.start)
                    result[same].end = max(result[same].end, mark.end)
                } else {
                    result.append(mark)
                }
            }
        }
        self.marks = result.sorted { $0.start < $1.start }
    }
}

/// One of a session's later passes.
struct ExtraPass {
    /// Longest stretch one window decides.
    var core: Double
    var scanned = IntervalSet()
    var words: [TimedWord] = []
    var busy = IntervalSet()
}
