import Accelerate
import Foundation

/// Finds where live sound sits inside audio ToneDown has already read, and
/// keeps following it.
///
/// A player's output is the file's own audio, so a short stretch of it matches
/// one place in the file. Once that place is known, every swear found in the
/// file ahead of time has an exact time in the live stream. Pauses and seeks
/// break the match; the lock notices within a tenth of a second and searches
/// again with the sound that came after the break.
///
/// Times are seconds. Live time is the caller's clock (tap frames over the
/// tap's rate); file time is the position inside a reference.
/// Not thread-safe: one task feeds and steps it.
public final class WaveformLock {
    public struct Position: Sendable, Equatable {
        public var reference: Int
        /// File time minus live time.
        public var offset: Double
        /// What a check of this lock usually scores, 0...1.
        public var confidence: Double
        /// Live time from which this mapping holds: the start, pause or seek before it.
        public var validFrom: Double
        /// Live time through which the mapping was last confirmed.
        public var verifiedThrough: Double

        public func fileTime(atLive time: Double) -> Double { time + offset }
        public func liveTime(ofFile time: Double) -> Double { time - offset }
    }

    public enum Change: Sendable, Equatable {
        case locked(Position)
        /// The match broke at this live time; marks after it no longer apply.
        case lost(at: Double)
    }

    public struct Tuning: Sendable {
        /// Frames compared on each check while locked, and new frames between checks.
        public var verifyFrames = 12
        public var verifyEvery = 2
        /// A check counts against the lock when its similarity falls below this
        /// share of what the lock has been getting, or below the floor.
        public var trackShare = 0.6
        public var trackFloor = 0.35
        /// A match found within this many frames of where it should be is the
        /// same place after a small slip in the stream, not a new place.
        public var slipFrames = 8
        /// The newest few frames alone are checked too, to notice a break sooner.
        public var recentFrames = 5
        public var recentShare = 0.45
        public var recentFloor = 0.25
        /// Checks in a row that must fail before the lock is dropped. A search
        /// that finds the sound somewhere else ends the lock sooner.
        public var failuresToLose = 3
        /// Fewest loud frames after a break before the whole file is searched.
        public var minQuery = 10
        /// Frames used for the scan of every position.
        public var scanFrames = 40
        /// Most frames used to confirm a candidate.
        public var maxQuery = 300
        /// Fewest loud frames to resume where the sound stopped, or start at a file's beginning.
        public var minHintQuery = 8
        /// A quiet stretch this long (frames) may be a pause: a search uses only the sound after it.
        public var pauseFrames = 15
        /// A frame is quiet when it is this far below the loudest recent sound (20 dB).
        public var quietShare: Float = 0.01
        /// A match this close to identical is accepted on a smaller lead, and trusted at once.
        public var certainScore: Float = 0.94
        public var certainMargin: Float = 0.07
        /// Checks a weaker match must pass before it is reported, each at this
        /// share of the score it was found with.
        public var confirmChecks = 3
        public var confirmShare = 0.8
        public init() {}

        /// Similarity the sound needs at a likely place (where it paused, or a file's start).
        func hintAcceptance(frames: Int) -> Float {
            switch frames {
            case ..<12: 0.90
            case ..<20: 0.87
            case ..<40: 0.83
            default: 0.78
            }
        }

        /// Similarity a candidate needs, and its lead over the runner-up, for a query with `frames` loud frames.
        func acceptance(frames: Int) -> (score: Float, margin: Float) {
            switch frames {
            case ..<16: (0.90, 0.16)
            case ..<25: (0.88, 0.13)
            case ..<40: (0.86, 0.12)
            case ..<80: (0.84, 0.10)
            case ..<160: (0.80, 0.09)
            default: (0.76, 0.08)
            }
        }
    }

    public var tuning = Tuning()
    /// The confirmed place of the live sound, if any.
    public private(set) var position: Position?
    /// Counters for diagnostics.
    public private(set) var searches = 0
    public private(set) var lastSearchSeconds = 0.0
    /// Why the newest check failed, for logs.
    public private(set) var lastFailure = ""

    private var references: [Int: AudioFeatures] = [:]
    private var live = AudioFeatures()
    /// Whether each live frame is loud enough to count as sound.
    private var liveActive: [Bool] = []
    private let extractor = FeatureExtractor()
    /// The loudest recent live frame, falling to a tenth in about 7 s.
    private var recentPeak: Float = 0
    /// Absolute index of `live`'s first frame, and the live time of absolute frame 0.
    private var liveBase = 0
    private var liveOrigin = 0.0
    private var nextSampleTime: Double?
    /// Absolute live frame from which a search may use sound (after the last break).
    private var searchFrom = 0
    private var lastSearchEnd = 0
    private var lastVerifyEnd = 0
    private var failures = 0
    private var lastGoodFrame = 0
    /// Live level over file level while locked, to tell when the file expects sound.
    private var gain: Float = 1
    /// A match waiting to be confirmed before it is reported.
    private var provisional: (position: Position, checksLeft: Int)?
    /// Where the sound was when the lock was last lost: reference, file time.
    private var resumeHint: (reference: Int, fileTime: Double)?
    private var slips: [Double] = []
    private var shortLocks: [Double] = []
    private var lockedAt = 0.0
    private var suspendedUntil = -Double.infinity

    private static let trace = ProcessInfo.processInfo.environment["TONEDOWN_TRACE"] != nil
    private static let frameSeconds = 1 / AudioFeatures.framesPerSecond
    private static let keepFrames = 900
    private static let levelDecay: Float = 0.9967

    public init() {}

    // MARK: References

    /// Adds or replaces what is known of a reference's audio. Decoding a long
    /// file takes a while, so this is called again as more of it arrives.
    public func setReference(_ id: Int, features: AudioFeatures) {
        references[id] = features
    }

    /// Adds the next stretch of a reference's audio, as its file is decoded.
    /// The lock can find the player in what has arrived so far.
    public func appendReference(_ id: Int, features: AudioFeatures) {
        references[id, default: AudioFeatures()].append(contentsOf: features)
    }

    /// Returns the change, if the lock was on this reference.
    @discardableResult
    public func removeReference(_ id: Int) -> [Change] {
        references[id] = nil
        if resumeHint?.reference == id { resumeHint = nil }
        if provisional?.position.reference == id { provisional = nil }
        if let current = position, current.reference == id {
            position = nil
            failures = 0
            return [.lost(at: current.verifiedThrough)]
        }
        return []
    }

    public var hasReferences: Bool { !references.isEmpty }

    // MARK: Live audio

    private var liveEnd: Int { liveBase + live.count }

    private func liveTime(ofFrame frame: Int) -> Double {
        liveOrigin + Double(frame) * Self.frameSeconds
    }

    private func isActive(_ frame: Int) -> Bool { liveActive[frame - liveBase] }

    private func activeCount(from start: Int, length: Int) -> Int {
        var n = 0
        for frame in start..<(start + length) where liveActive[frame - liveBase] { n += 1 }
        return n
    }

    /// Feeds live 16 kHz mono samples whose first sample is at `startTime`.
    /// A gap in time restarts the live timeline. Returns what changed.
    public func ingest(_ samples: UnsafeBufferPointer<Float>, startTime: Double) -> [Change] {
        var changes: [Change] = []
        if let expected = nextSampleTime, abs(startTime - expected) > 0.004 {
            // The stream jumped (the engine restarted, or audio was dropped).
            if let current = position {
                changes.append(.lost(at: current.verifiedThrough))
                position = nil
            }
            resetLive(at: startTime)
        } else if nextSampleTime == nil {
            resetLive(at: startTime)
        }
        nextSampleTime = startTime + Double(samples.count) / AudioFeatures.sampleRate
        let before = live.count
        extractor.process(samples, into: &live)
        for index in before..<live.count {
            let level = live.levels[index]
            recentPeak = max(level, recentPeak * Self.levelDecay)
            liveActive.append(level > AudioFeatures.silence && level >= recentPeak * tuning.quietShare)
        }
        if live.count > Self.keepFrames * 2 {
            let drop = live.count - Self.keepFrames
            live.trim(keeping: Self.keepFrames)
            liveActive.removeFirst(drop)
            liveBase += drop
        }
        changes.append(contentsOf: step())
        return changes
    }

    private func resetLive(at time: Double) {
        extractor.reset()
        live = AudioFeatures()
        liveActive = []
        liveBase = 0
        liveOrigin = time
        searchFrom = 0
        lastSearchEnd = 0
        lastVerifyEnd = 0
        failures = 0
        provisional = nil
    }

    // MARK: Tracking

    private func step() -> [Change] {
        guard !references.isEmpty else { return [] }
        if let current = position {
            guard liveEnd - lastVerifyEnd >= tuning.verifyEvery else { return [] }
            lastVerifyEnd = liveEnd
            return verify(current)
        }
        if let waiting = provisional {
            guard liveEnd - lastVerifyEnd >= tuning.verifyEvery else { return [] }
            lastVerifyEnd = liveEnd
            guard let reference = references[waiting.position.reference],
                  let checked = check(waiting.position, reference: reference, share: tuning.confirmShare) else {
                provisional = nil   // a chance match: keep looking
                return []
            }
            if waiting.checksLeft <= 1 { return publish(checked) }
            provisional = (checked, waiting.checksLeft - 1)
            return []
        }
        guard liveEnd - lastSearchEnd >= 3, liveTime(ofFrame: liveEnd) >= suspendedUntil else { return [] }
        lastSearchEnd = liveEnd
        guard let found = search() else { return [] }
        if found.certain || tuning.confirmChecks <= 0 { return publish(found.position) }
        provisional = (found.position, tuning.confirmChecks)
        lastVerifyEnd = liveEnd
        return []
    }

    private func publish(_ found: Position) -> [Change] {
        if Self.trace {
            FileHandle.standardError.write(Data(String(format: "    locked at %.2f: file %.2f s, score %.3f\n",
                                                       liveTime(ofFrame: liveEnd), found.verifiedThrough + found.offset, found.confidence).utf8))
        }
        provisional = nil
        position = found
        lockedAt = found.validFrom
        failures = 0
        lastGoodFrame = liveEnd
        lastVerifyEnd = liveEnd
        return [.locked(found)]
    }

    /// Whether the file has sound at frame `index`, judged at the live stream's level.
    private func expectsSound(_ reference: AudioFeatures, at index: Int) -> Bool {
        guard index >= 0, index < reference.count else { return false }
        let level = reference.levels[index] * gain
        return level > AudioFeatures.silence && level >= recentPeak * tuning.quietShare
    }

    /// Compares the newest live frames with the file under `current`. Returns
    /// the refreshed position if they still agree.
    private func check(_ current: Position, reference: AudioFeatures, share: Double? = nil) -> Position? {
        let length = min(tuning.verifyFrames, liveEnd - liveBase)
        let start = liveEnd - length
        let startTime = liveTime(ofFrame: start)
        let index = Int(((startTime + current.offset) * AudioFeatures.framesPerSecond).rounded())
        let liveSound = activeCount(from: start, length: length)
        guard index >= 0 else {
            lastFailure = "before the file's start"
            return nil
        }
        guard index + length <= reference.count else {
            // Past what has been decoded, or past the end of the file: fine while it's quiet.
            lastFailure = "past the end of what is decoded"
            return liveSound < 3 ? current : nil
        }
        var expected = 0
        for i in 0..<length where expectsSound(reference, at: index + i) { expected += 1 }
        var updated = current
        // One side clearly has sound and the other clearly doesn't: paused, or somewhere else.
        let most = length * 2 / 3, few = length / 6
        if (liveSound >= most && expected <= few) || (expected >= most && liveSound <= few) {
            lastFailure = "sound on one side only (live \(liveSound), file \(expected) of \(length) frames)"
            return nil
        }
        guard liveSound >= 4, expected >= 4, let query = FeatureQuery(live, from: start - liveBase, length: length) else {
            // Quiet, or too close to the edge of quiet to compare: nothing contradicts.
            updated.verifiedThrough = liveTime(ofFrame: liveEnd)
            return updated
        }
        let reach = tuning.slipFrames
        var best: Float = -1
        var bestLag = 0
        var scores: [Float] = []
        for lag in -reach...reach {
            let score = query.score(reference, at: index + lag)
            scores.append(score)
            if score > best { best = score; bestLag = lag }
        }
        let usual = current.confidence
        guard Double(best) >= max(tuning.trackFloor, (share ?? tuning.trackShare) * usual) else {
            lastFailure = String(format: "similarity %.2f at lag %d (usual %.2f)", best, bestLag, usual)
            return nil
        }
        // Where the peak sits between frames, from a parabola through its neighbours.
        let i = bestLag + reach
        var fraction = 0.0
        if i > 0, i < scores.count - 1, scores[i - 1] >= 0, scores[i + 1] >= 0 {
            let a = Double(scores[i - 1]), b = Double(scores[i]), c = Double(scores[i + 1])
            let curve = a - 2 * b + c
            if curve < -1e-6 { fraction = max(-0.5, min(0.5, 0.5 * (a - c) / curve)) }
        }
        let measured = (Double(index + bestLag) + fraction) * Self.frameSeconds - startTime
        if abs(measured - current.offset) < 0.012 {
            // The true offset doesn't change while locked: average the noise out slowly.
            updated.offset = current.offset + 0.15 * (measured - current.offset)
        } else if share == nil, slips.filter({ startTime - $0 < 1.5 }).count < 2, Double(best) >= 0.85 * usual {
            // The stream slipped a few hundredths of a second (the audio device
            // was reconfigured, or a glitch dropped some sound and the next
            // buffer made up for it). Same place, new offset. More of these in
            // a row is a player running at another speed.
            slips.removeAll { startTime - $0 >= 1.5 }
            slips.append(startTime)
            updated.offset = measured
        } else {
            lastFailure = String(format: "offset moved by %.0f ms", (measured - current.offset) * 1000)
            return nil
        }
        // While a match is being confirmed, the score it was found with is the bar.
        if share == nil { updated.confidence = usual + 0.1 * (Double(best) - usual) }

        // The newest frames alone: after a seek they stop matching at once,
        // while the longer block is still mostly old sound.
        let recent = tuning.recentFrames
        if length > recent, activeCount(from: liveEnd - recent, length: recent) >= recent - 1,
           let recentQuery = FeatureQuery(live, from: liveEnd - recent - liveBase, length: recent) {
            let recentIndex = index + (length - recent)
            var expectedRecent = 0
            for i in 0..<recent where expectsSound(reference, at: recentIndex + i) { expectedRecent += 1 }
            if expectedRecent >= recent - 1 {
                var recentBest: Float = -1
                for lag in -1...1 { recentBest = max(recentBest, recentQuery.score(reference, at: recentIndex + lag)) }
                if Double(recentBest) < max(tuning.recentFloor, tuning.recentShare * usual) {
                    lastFailure = String(format: "newest frames similarity %.2f (usual %.2f)", recentBest, usual)
                    return nil
                }
            }
        }

        // Keep the level ratio current, so "the file has sound here" stays right.
        let livePeak = live.peakLevel(from: start - liveBase, length: length)
        let filePeak = reference.peakLevel(from: index, length: length)
        if livePeak > AudioFeatures.silence, filePeak > AudioFeatures.silence {
            gain += 0.2 * (livePeak / filePeak - gain)
        }
        updated.verifiedThrough = liveTime(ofFrame: liveEnd)
        return updated
    }

    private func verify(_ current: Position) -> [Change] {
        guard let reference = references[current.reference] else {
            position = nil
            return [.lost(at: liveTime(ofFrame: liveEnd))]
        }
        if let updated = check(current, reference: reference) {
            failures = 0
            lastGoodFrame = liveEnd
            position = updated
            return []
        }
        failures += 1
        // Find the frame where the sound stopped following the file.
        let breakFrame = estimateBreak(current, reference: reference)
        let lostAt = liveTime(ofFrame: breakFrame)
        // If the sound after the break is already found somewhere else, move there at once.
        let savedFrom = searchFrom, savedHint = resumeHint
        searchFrom = breakFrame
        resumeHint = (current.reference, lostAt + current.offset)
        if let found = search(), found.certain,
           found.position.reference != current.reference || abs(found.position.offset - current.offset) > 0.05 {
            noteLoss(at: lostAt)
            lastSearchEnd = liveEnd
            return [.lost(at: lostAt)] + publish(found.position)
        }
        guard failures >= tuning.failuresToLose else {
            searchFrom = savedFrom
            resumeHint = savedHint
            return []
        }
        noteLoss(at: lostAt)
        position = nil
        failures = 0
        lastSearchEnd = liveEnd
        return [.lost(at: lostAt)]
    }

    /// The first live frame that no longer matches the file under `current`:
    /// frame by frame from before the last good check, smoothed over three.
    private func estimateBreak(_ current: Position, reference: AudioFeatures) -> Int {
        let from = max(liveBase, lastGoodFrame - tuning.verifyFrames)
        var lastMatching = from - 1
        var window: [Float] = []
        for frame in from..<liveEnd {
            let index = Int(((liveTime(ofFrame: frame) + current.offset) * AudioFeatures.framesPerSecond).rounded())
            let sound = isActive(frame), expected = expectsSound(reference, at: index)
            var score: Float = 0
            if sound && expected, let query = FeatureQuery(live, from: frame - liveBase, length: 1) {
                score = max(query.score(reference, at: index), query.score(reference, at: index - 1),
                            query.score(reference, at: index + 1))
            } else if !sound && !expected {
                score = 1
            }
            window.append(score)
            if window.count > 3 { window.removeFirst() }
            if window.reduce(0, +) / Float(window.count) >= 0.6 { lastMatching = frame }
        }
        // The smoothing lags by a frame; err on the side of the break being earlier.
        return max(liveBase, min(liveEnd, lastMatching))
    }

    /// A player running faster or slower than normal matches for a moment and
    /// then drifts away, over and over. After a few locks in a row that each
    /// lasted a fraction of a second, stop chasing for a while.
    private func noteLoss(at time: Double) {
        guard time - lockedAt < 0.5 else {
            shortLocks.removeAll()
            return
        }
        shortLocks.append(time)
        shortLocks.removeAll { $0 < time - 6 }
        if shortLocks.count >= 4 {
            suspendedUntil = time + 20
            shortLocks.removeAll()
        }
    }

    // MARK: Search

    private struct Candidate {
        var reference: Int
        var index: Int
        var score: Float
    }

    private func search() -> (position: Position, certain: Bool)? {
        // Sound before a pause belongs to the old place, so the query starts
        // after the last long quiet stretch since the break.
        let earliest = max(searchFrom, liveBase, liveEnd - tuning.maxQuery)
        guard liveEnd - earliest >= tuning.minHintQuery else { return nil }
        var queryStart = earliest
        var quietRun = earliest == 0 ? tuning.pauseFrames : 0
        var afterQuiet = earliest == 0
        for frame in earliest..<liveEnd {
            if isActive(frame) {
                if quietRun >= tuning.pauseFrames {
                    queryStart = frame
                    afterQuiet = true
                }
                quietRun = 0
            } else {
                quietRun += 1
            }
        }
        guard quietRun < 3 else { return nil }   // quiet right now: nothing to match yet
        let queryLength = liveEnd - queryStart
        guard queryLength >= tuning.minHintQuery,
              let query = FeatureQuery(live, from: queryStart - liveBase, length: queryLength),
              query.effectiveFrames >= tuning.minHintQuery else { return nil }
        let frames = query.effectiveFrames
        let clock = ContinuousClock.now
        defer {
            let took = ContinuousClock.now - clock
            lastSearchSeconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
            searches += 1
        }
        let startTime = liveTime(ofFrame: queryStart)

        // 1. The likely places: where the sound stopped (a pause ends where it
        //    began), and the start of each file when sound has just begun.
        if afterQuiet {
            var hints: [(reference: Int, range: ClosedRange<Int>)] = []
            if let resumeHint {
                let index = Int((resumeHint.fileTime * AudioFeatures.framesPerSecond).rounded())
                hints.append((resumeHint.reference, (index - 8)...(index + 14)))
            }
            for id in references.keys { hints.append((id, 0...6)) }
            let needed = tuning.hintAcceptance(frames: frames)
            for hint in hints {
                guard let reference = references[hint.reference] else { continue }
                var best = Candidate(reference: hint.reference, index: 0, score: -1)
                for index in hint.range {
                    let score = query.score(reference, at: index)
                    if score > best.score { best = Candidate(reference: hint.reference, index: index, score: score) }
                }
                if best.score >= needed, let found = makePosition(best, query: query, startTime: startTime) {
                    if Self.trace {
                        FileHandle.standardError.write(Data(String(
                            format: "    hint at %.2f: %d loud frames, %.3f at %.2f s (range from %d)\n", liveTime(ofFrame: liveEnd),
                            frames, best.score, Double(best.index) * Self.frameSeconds, hint.range.lowerBound).utf8))
                    }
                    return (found, true)
                }
            }
        }

        // 2. Everywhere. Scan with the newest frames, then confirm the best few with the whole query.
        guard frames >= tuning.minQuery else { return nil }
        let scanLength = min(queryLength, tuning.scanFrames)
        let scanStart = liveEnd - scanLength
        guard let scanQuery = scanLength == queryLength ? query
                : FeatureQuery(live, from: scanStart - liveBase, length: scanLength) else { return nil }
        var candidates: [Candidate] = []
        for (id, reference) in references {
            candidates.append(contentsOf: scan(reference, id: id, query: scanQuery))
        }
        // Re-score with the full query, at the index its first frame would have.
        var confirmed: [Candidate] = []
        for candidate in candidates {
            guard let reference = references[candidate.reference] else { continue }
            let index = candidate.index - (scanStart - queryStart)
            let score = query.score(reference, at: index)
            if score > -1 { confirmed.append(Candidate(reference: candidate.reference, index: index, score: score)) }
        }
        confirmed.sort { $0.score > $1.score }
        guard let best = confirmed.first else { return nil }
        let runnerUp = confirmed.dropFirst().first { $0.reference != best.reference || abs($0.index - best.index) > 8 }
        let (needed, margin) = tuning.acceptance(frames: frames)
        let lead = best.score - (runnerUp?.score ?? 0)
        if Self.trace {
            FileHandle.standardError.write(Data(String(
                format: "    search at %.2f: query %d frames (%d loud), best %.3f at %.2f s, runner-up %.3f, need %.2f / %.2f\n",
                liveTime(ofFrame: liveEnd), queryLength, frames, best.score, Double(best.index) * Self.frameSeconds,
                runnerUp?.score ?? 0, needed, margin).utf8))
        }
        let certain = best.score >= tuning.certainScore && lead >= tuning.certainMargin
        guard certain || (best.score >= needed && lead >= margin),
              let found = makePosition(best, query: query, startTime: startTime) else { return nil }
        return (found, certain)
    }

    private func makePosition(_ candidate: Candidate, query: FeatureQuery, startTime: Double) -> Position? {
        guard let reference = references[candidate.reference] else { return nil }
        let before = query.score(reference, at: candidate.index - 1)
        let after = query.score(reference, at: candidate.index + 1)
        var fraction = 0.0
        if before >= 0, after >= 0 {
            let a = Double(before), b = Double(candidate.score), c = Double(after)
            let curve = a - 2 * b + c
            if curve < -1e-6 { fraction = max(-0.5, min(0.5, 0.5 * (a - c) / curve)) }
        }
        let offset = (Double(candidate.index) + fraction) * Self.frameSeconds - startTime
        // Start the level ratio from this match.
        let start = Int(((startTime - liveOrigin) * AudioFeatures.framesPerSecond).rounded()) - liveBase
        if start >= 0, start + query.length <= live.count {
            let livePeak = live.peakLevel(from: start, length: query.length)
            let filePeak = reference.peakLevel(from: max(0, candidate.index), length: min(query.length, reference.count - max(0, candidate.index)))
            if livePeak > AudioFeatures.silence, filePeak > AudioFeatures.silence { gain = livePeak / filePeak }
        }
        return Position(reference: candidate.reference, offset: offset, confidence: Double(candidate.score),
                        validFrom: startTime, verifiedThrough: liveTime(ofFrame: liveEnd))
    }

    /// The best few places in one reference for a query, by similarity.
    private func scan(_ reference: AudioFeatures, id: Int, query: FeatureQuery) -> [Candidate] {
        let length = query.length
        let positions = reference.count - length + 1
        guard positions > 0 else { return [] }
        let dims = AudioFeatures.dims
        let span = length * dims
        let keep = 6
        let chunks = max(1, min(ProcessInfo.processInfo.activeProcessorCount, positions / 4096))
        let chunkSize = (positions + chunks - 1) / chunks
        var results = [[Candidate]](repeating: [], count: chunks)
        let norm = query.norm
        query.weighted.withUnsafeBufferPointer { weighted in
            query.weights.withUnsafeBufferPointer { weights in
                reference.values.withUnsafeBufferPointer { values in
                    reference.energies.withUnsafeBufferPointer { energies in
                        results.withUnsafeMutableBufferPointer { output in
                            // Pointers are only read; each chunk writes its own slot.
                            nonisolated(unsafe) let weighted = weighted, weights = weights, values = values,
                                                    energies = energies, output = output
                            DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                                let from = chunk * chunkSize, to = min(positions, from + chunkSize)
                                var top: [Candidate] = []
                                var floor: Float = 0.3
                                for k in from..<to {
                                    var other: Float = 0
                                    vDSP_dotpr(weights.baseAddress!, 1, energies.baseAddress! + k, 1, &other, vDSP_Length(length))
                                    guard other > 1e-9 else { continue }
                                    var dot: Float = 0
                                    vDSP_dotpr(weighted.baseAddress!, 1, values.baseAddress! + k * dims, 1, &dot, vDSP_Length(span))
                                    let score = dot / (norm * other.squareRoot())
                                    guard score > floor else { continue }
                                    if let near = top.firstIndex(where: { abs($0.index - k) <= 8 }) {
                                        if score > top[near].score { top[near] = Candidate(reference: id, index: k, score: score) }
                                    } else {
                                        top.append(Candidate(reference: id, index: k, score: score))
                                        if top.count > keep {
                                            top.sort { $0.score > $1.score }
                                            top.removeLast()
                                            floor = top.last!.score
                                        }
                                    }
                                }
                                output[chunk] = top
                            }
                        }
                    }
                }
            }
        }
        var merged = results.flatMap { $0 }
        merged.sort { $0.score > $1.score }
        return Array(merged.prefix(keep))
    }
}
