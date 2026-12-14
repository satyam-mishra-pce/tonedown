import AVFoundation
import CoreMedia
import Foundation
import Speech
import Synchronization

/// Finds profanity in the captured audio and flags it in the delay line before
/// it is played.
///
/// Streaming recognizers only give per-word timestamps once a phrase is
/// finalized, which can take several seconds. Instead, every `hop` seconds
/// this re-transcribes the most recent `window` seconds as a standalone clip.
/// The on-device model finishes a 2–3 s clip in tens of milliseconds and
/// returns exact word timings, so a word is usually pinned down within about
/// a second of being captured, well inside the playback delay.
///
/// Two policies share that loop. `settled` waits until a word has audio after
/// it, which suits delays of a second or more. `cutoff` acts on the word that
/// is still being said and takes marks back when a later pass disagrees, which
/// is what a delay of a fifth of a second needs (see `CutoffTracker`).
public final class SpeechWindowDetector: @unchecked Sendable {
    public enum Policy: String, Sendable, Codable, CaseIterable {
        case settled
        case cutoff

        /// The policy that suits a playback delay.
        public static func suited(to delaySeconds: Double) -> Policy {
            delaySeconds < 1.0 ? .cutoff : .settled
        }
    }

    private static let log = Log("speech")

    private let core: CensorCore
    private let board: MarkBoard
    private let filterBox: Mutex<ProfanityFilter>
    private let configBox: Mutex<DetectorConfiguration>
    private let policyBox: Mutex<Policy>
    private let tuningBox: Mutex<CutoffTracker.Tuning>
    private let pausedBox = Mutex(false)
    private let onEvent: @Sendable (DetectorEvent) -> Void
    /// Called with every pass's words (for the script follower).
    private let onWords: (@Sendable (DetectorWindow) -> Void)?

    public init(core: CensorCore,
                board: MarkBoard? = nil,
                configuration: DetectorConfiguration,
                filter: ProfanityFilter,
                policy: Policy = .settled,
                tuning: CutoffTracker.Tuning = CutoffTracker.Tuning(),
                onWords: (@Sendable (DetectorWindow) -> Void)? = nil,
                onEvent: @escaping @Sendable (DetectorEvent) -> Void) {
        self.core = core
        self.board = board ?? MarkBoard(core: core)
        self.filterBox = Mutex(filter)
        self.configBox = Mutex(configuration)
        self.policyBox = Mutex(policy)
        self.tuningBox = Mutex(tuning)
        self.onWords = onWords
        self.onEvent = onEvent
    }

    public func update(filter: ProfanityFilter) { filterBox.withLock { $0 = filter } }

    /// Applies new tunables. The locale only takes effect on the next `run`.
    public func update(configuration: DetectorConfiguration) { configBox.withLock { $0 = configuration } }

    public func update(policy: Policy) { policyBox.withLock { $0 = policy } }
    public func update(tuning: CutoffTracker.Tuning) { tuningBox.withLock { $0 = tuning } }

    /// While paused the detector keeps up with the audio but doesn't
    /// transcribe it: something else (audio read ahead) is deciding the bleeps.
    public var isPaused: Bool {
        get { pausedBox.withLock { $0 } }
        set { pausedBox.withLock { $0 = newValue } }
    }

    private var filter: ProfanityFilter { filterBox.withLock { $0 } }
    private var configuration: DetectorConfiguration { configBox.withLock { $0 } }
    private var policy: Policy { policyBox.withLock { $0 } }
    private var tuning: CutoffTracker.Tuning { tuningBox.withLock { $0 } }

    // MARK: Run loop

    /// Runs until the task is cancelled.
    public func run() async {
        let locale = configuration.locale
        guard let analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [Self.makeTranscriber(locale: locale)]) else {
            onEvent(.error("Speech recognition isn't available for \(locale.identifier)."))
            return
        }

        do {
            try await Self.prewarm(locale: locale)
        } catch {
            onEvent(.error("Couldn't load the speech model: \(error.localizedDescription)"))
            return
        }
        onEvent(.ready)

        var state = State(core: core, analysisRate: analyzerFormat.sampleRate)
        var tracker = CutoffTracker(tuning: tuning)
        var lastPolicy = policy
        var wasPaused = false
        while !Task.isCancelled {
            if state.ingest() { tracker.reset() }
            let config = configuration
            let policy = self.policy
            if policy != lastPolicy {
                // Each policy keeps its own notes on what it marked.
                tracker.reset()
                state.hits.removeAll()
                lastPolicy = policy
            }
            if isPaused {
                wasPaused = true
                state.lastWindowEnd = state.ring.endIndex
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            if wasPaused {
                // Marks made before the pause were judged with audio that is gone now.
                wasPaused = false
                tracker.reset()
                state.hits.removeAll()
            }
            let rate = state.analysisRate
            switch policy {
            case .settled:
                let hop = Int64(config.hopSeconds * rate)
                guard state.ring.endIndex - state.lastWindowEnd >= hop else {
                    try? await Task.sleep(for: .milliseconds(10))
                    continue
                }
                let end = state.ring.endIndex
                let start = max(state.ring.startIndex, end - Int64(config.windowSeconds * rate))
                await analyze(start..<end, state: &state, format: analyzerFormat, locale: locale, config: config)
                state.lastWindowEnd = end
            case .cutoff:
                let tuning = self.tuning
                if tuning != tracker.tuning {
                    // Marks were judged with another window; start the notes afresh.
                    tracker.reset()
                    tracker.tuning = tuning
                }
                let end = state.ring.endIndex
                let start = max(state.ring.startIndex, state.streamStartIndex, end - Int64(tuning.window * rate))
                guard end - state.lastWindowEnd >= Int64(tuning.hop * rate), end - start >= Int64(0.3 * rate) else {
                    try? await Task.sleep(for: .milliseconds(4))
                    continue
                }
                await analyzeCutoff(start..<end, state: &state, tracker: &tracker, format: analyzerFormat,
                                    locale: locale, config: config)
                state.lastWindowEnd = end
            }
        }
    }

    /// One pass of the cut-off policy: transcribe up to the capture head and
    /// let the tracker re-decide the most recent stretch.
    private func analyzeCutoff(_ window: Range<Int64>, state: inout State, tracker: inout CutoffTracker,
                               format: AVAudioFormat, locale: Locale, config: DetectorConfiguration) async {
        let rate = state.analysisRate
        let windowStart = Double(window.lowerBound) / rate
        let cut = Double(window.upperBound) / rate
        let lag = Double(core.writePosition - state.sourceFrame(forAnalysisTime: cut)) / core.sampleRate

        // Nothing new to decide once speech has stopped and no mark is waiting
        // for its word to end. Skipping these passes is most of the CPU saved
        // between lines of dialogue.
        let recent = max(window.lowerBound, window.upperBound - Int64(Self.quietSpan * rate)) ..< window.upperBound
        if !tracker.hasOpenTail, state.ring.peak(in: recent) < config.silencePeak {
            if state.ring.peak(in: window) < config.silencePeak {
                state.commitBoundary = max(state.commitBoundary, cut - tracker.tuning.captionSettle)
            }
            onEvent(.metrics(DetectorMetrics(windowSeconds: cut - windowStart, processingSeconds: 0,
                                             lagSeconds: lag, skippedSilence: true)))
            return
        }

        guard let buffer = state.ring.makeBuffer(window, format: format) else { return }
        let clock = ContinuousClock.now
        let words: [TimedWord]
        do {
            words = try await Self.transcribe(
                buffer, startTime: CMTime(value: window.lowerBound, timescale: CMTimeScale(rate)), locale: locale)
        } catch {
            Self.log.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            onEvent(.error("Transcription failed: \(error.localizedDescription)"))
            try? await Task.sleep(for: .milliseconds(250))
            return
        }
        let elapsed = clock.duration(to: .now)
        let processing = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        if Self.trace {
            let line = words.suffix(8).map { String(format: "%@[%.2f-%.2f]", $0.text, $0.start, $0.end) }.joined(separator: " ")
            FileHandle.standardError.write(Data(String(format: "  · cut %.2f (%.0f ms): %@\n", cut, processing * 1000, line).utf8))
        }

        let atStart = window.lowerBound == state.streamStartIndex
        let detectorWindow = DetectorWindow(start: windowStart, cut: cut, atStreamStart: atStart, words: words,
                                            origin: state.origin, sourceRate: state.sourceRate, hold: tracker.tuning.hold)
        let played = state.analysisTime(forSourceFrame: core.playPosition)
        let decision = tracker.ingest(CutoffTracker.Window(start: windowStart, cut: cut, atStreamStart: atStart, words: words),
                                      filter: filter, padBefore: config.padBeforeSeconds,
                                      padAfter: config.padAfterSeconds, played: played)
        func frames(_ range: Range<Double>) -> Range<Int64> {
            state.sourceFrame(forAnalysisTime: range.lowerBound) ..< state.sourceFrame(forAnalysisTime: range.upperBound)
        }
        board.replace(decision.ranges.map(frames), in: frames(decision.zone), source: .live)
        for hit in decision.confirmed {
            onEvent(.censored(CensorEvent(id: UUID(), text: hit.text, category: hit.category, range: frames(hit.range),
                                          leadSeconds: hit.lead, missedSeconds: hit.missed,
                                          // How long after the word ended it was first noticed: zero when it was caught mid-word.
                                          detectionLatency: max(0, hit.noticedAfter - (hit.wordEnd - hit.wordStart)),
                                          detectedAt: Date())))
        }
        onWords?(detectorWindow)

        let leftEdge = atStart ? -Double.infinity : windowStart + tracker.tuning.leftGuard
        commitCaptions(words, from: leftEdge, settledEnd: cut - tracker.tuning.captionSettle, state: &state)
        onEvent(.metrics(DetectorMetrics(windowSeconds: cut - windowStart, processingSeconds: processing,
                                         lagSeconds: lag, skippedSilence: false)))
        board.prune()
    }

    /// Once this much audio up to the capture head is silent, the cut-off
    /// policy stops transcribing until sound returns.
    static let quietSpan = 0.5

    private func analyze(_ window: Range<Int64>, state: inout State, format: AVAudioFormat,
                         locale: Locale, config: DetectorConfiguration) async {
        let rate = state.analysisRate
        let windowStart = Double(window.lowerBound) / rate
        let windowEnd = Double(window.upperBound) / rate
        let trustedEnd = windowEnd - config.rightGuardSeconds
        let lag = Double(core.writePosition - state.sourceFrame(forAnalysisTime: windowEnd)) / core.sampleRate

        if state.ring.peak(in: window) < config.silencePeak {
            state.commitBoundary = max(state.commitBoundary, windowEnd - config.captionSettleSeconds)
            onEvent(.metrics(DetectorMetrics(windowSeconds: windowEnd - windowStart, processingSeconds: 0,
                                             lagSeconds: lag, skippedSilence: true)))
            return
        }

        guard let buffer = state.ring.makeBuffer(window, format: format) else { return }
        let clock = ContinuousClock.now
        let words: [TimedWord]
        let alternatives: [[TimedWord]]
        do {
            (words, alternatives) = try await Self.transcribeWithAlternatives(
                buffer, startTime: CMTime(value: window.lowerBound, timescale: CMTimeScale(rate)),
                locale: locale, alternatives: Self.useAlternatives)
        } catch {
            Self.log.error("Transcription failed: \(error.localizedDescription, privacy: .public)")
            onEvent(.error("Transcription failed: \(error.localizedDescription)"))
            try? await Task.sleep(for: .milliseconds(250))
            return
        }
        if Self.trace {
            let line = words.map { String(format: "%@[%.2f]", $0.text, $0.start) }.joined(separator: " ")
            FileHandle.standardError.write(Data(String(format: "  · win %.2f–%.2f: %@\n", windowStart, windowEnd, line).utf8))
            for alt in alternatives {
                let l = alt.map { String(format: "%@[%.2f]", $0.text, $0.start) }.joined(separator: " ")
                FileHandle.standardError.write(Data("      alt: \(l)\n".utf8))
            }
        }
        let elapsed = clock.duration(to: .now)
        let processing = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18

        // A word near the start of the window has no left context unless the
        // window starts at the very beginning of the stream.
        let leftEdge = window.lowerBound == state.streamStartIndex
            ? -Double.infinity : windowStart + config.leftGuardSeconds

        // 1. Censor.
        let filter = self.filter
        for (readingIndex, reading) in ([words] + alternatives).enumerated() {
            for match in filter.matches(in: reading.map(\.text)) {
                let first = reading[match.words.lowerBound], last = reading[match.words.upperBound]
                guard first.start >= leftEdge, last.end <= trustedEnd else { continue }
                let text = reading[match.words].map(\.text).joined(separator: " ")
                // Timestamps are tightest for primary readings with plenty of
                // audio on both sides; others get extra padding and never
                // override a good estimate.
                let lowContext = leftEdge.isFinite && first.start - windowStart < config.lowContextSeconds
                let good = readingIndex == 0 && !lowContext
                let end = min(last.end, first.start + Self.plausibleDuration(of: text))
                register(text: text, category: match.category, start: first.start, end: max(end, first.start + 0.1),
                         good: good, state: &state, config: config)
            }
        }

        // 2. Captions.
        commitCaptions(words, from: leftEdge, settledEnd: windowEnd - config.captionSettleSeconds, state: &state)
        onWords?(DetectorWindow(start: windowStart, cut: windowEnd, atStreamStart: !leftEdge.isFinite, words: words,
                                origin: state.origin, sourceRate: state.sourceRate,
                                hold: config.hopSeconds + CutoffTracker.Tuning().holdExtra))

        onEvent(.metrics(DetectorMetrics(windowSeconds: windowEnd - windowStart, processingSeconds: processing,
                                         lagSeconds: lag, skippedSilence: false)))
        board.prune()
    }

    /// Live captions: each pass commits the words that have settled (enough
    /// audio after them) and that no earlier pass committed.
    private func commitCaptions(_ words: [TimedWord], from leftEdge: Double, settledEnd: Double, state: inout State) {
        let from = max(state.commitBoundary, leftEdge)
        var committed: [CaptionWord] = []
        for word in words where word.mid >= from && word.mid < settledEnd {
            let key = ProfanityFilter.normalize(word.text)
            if let last = state.lastCaption {
                if word.start < last.end - 0.12 { continue }
                if key == last.key && word.start - last.start < 0.35 { continue }
            }
            state.lastCaption = (key, word.start, word.end)
            committed.append(CaptionWord(text: word.text,
                                         range: state.sourceFrame(forAnalysisTime: word.start)
                                             ..< state.sourceFrame(forAnalysisTime: word.end)))
        }
        state.commitBoundary = max(state.commitBoundary, settledEnd)
        if !committed.isEmpty { onEvent(.captions(committed)) }
    }

    private func register(text: String, category: ProfanityCategory, start: Double, end: Double,
                          good: Bool, state: inout State, config: DetectorConfiguration) {
        let extraPad = good ? 0 : config.lowContextPadSeconds
        let wordRange = state.sourceFrame(forAnalysisTime: start)..<state.sourceFrame(forAnalysisTime: end)
        let padded = state.sourceFrame(forAnalysisTime: start - config.padBeforeSeconds - extraPad)
            ..< state.sourceFrame(forAnalysisTime: end + config.padAfterSeconds + extraPad)

        // Overlapping windows see the same word several times (with slightly
        // different timings); merge repeats instead of reporting them again.
        let key = ProfanityFilter.normalize(text)
        let sameWordSlack = Int64(core.sampleRate * 0.6)
        if let index = state.hits.firstIndex(where: {
            $0.word.overlapFraction(with: wordRange) > 0.2
                || ($0.key == key && abs($0.word.lowerBound - wordRange.lowerBound) < sameWordSlack)
        }) {
            refine(hit: index, with: padded, good: good, text: text, state: &state)
            return
        }

        let playhead = core.playPosition
        let missed = board.mark(padded, source: .live)
        let rate = core.sampleRate
        let event = CensorEvent(id: UUID(),
                                text: text,
                                category: category,
                                range: padded,
                                leadSeconds: Double(padded.lowerBound - playhead) / rate,
                                missedSeconds: Double(missed) / rate,
                                detectionLatency: Double(core.writePosition - wordRange.upperBound) / rate,
                                detectedAt: Date())
        state.hits.append(Hit(word: wordRange, padded: padded, key: key, hasGoodEstimate: good))
        let horizon = playhead - Int64(rate * 30)
        state.hits.removeAll { $0.padded.upperBound < horizon }
        onEvent(.censored(event))
    }

    /// Folds a repeat detection of a known word into its flagged range.
    /// Good estimates are unioned (they agree to within a few tens of ms); the
    /// first good estimate replaces earlier rough ones; rough estimates never
    /// widen a good range. Only unplayed frames are ever changed.
    private func refine(hit index: Int, with padded: Range<Int64>, good: Bool, text: String, state: inout State) {
        var hit = state.hits[index]
        let target: Range<Int64>
        if good && !hit.hasGoodEstimate {
            target = padded
            hit.hasGoodEstimate = true
        } else if good == hit.hasGoodEstimate {
            target = min(hit.padded.lowerBound, padded.lowerBound) ..< max(hit.padded.upperBound, padded.upperBound)
        } else {
            return
        }
        guard target != hit.padded else { return }
        if Self.trace {
            let r = core.sampleRate
            FileHandle.standardError.write(Data(String(format: "  ~ refine %@ %.2f–%.2f → %.2f–%.2f%@\n", text,
                Double(hit.padded.lowerBound) / r, Double(hit.padded.upperBound) / r,
                Double(target.lowerBound) / r, Double(target.upperBound) / r, good ? "" : " (rough)").utf8))
        }
        if hit.padded.lowerBound < target.lowerBound {
            board.unmark(hit.padded.lowerBound ..< min(target.lowerBound, hit.padded.upperBound), source: .live)
        }
        if hit.padded.upperBound > target.upperBound {
            board.unmark(max(target.upperBound, hit.padded.lowerBound) ..< hit.padded.upperBound, source: .live)
        }
        board.mark(target, source: .live)
        hit.padded = target
        state.hits[index] = hit
    }

    /// Upper bound on how long a spoken word can plausibly last. Recognizers
    /// fold the pause after a word into a trailing comma or full stop, which
    /// would otherwise bleep the silence and the start of the next phrase.
    static func plausibleDuration(of text: String) -> Double {
        let letters = text.filter { $0.isLetter || $0.isNumber }.count
        return 0.2 + 0.085 * Double(max(letters, 2))
    }

    // MARK: Transcription

    /// Loads the speech model and keeps it resident for the life of the process,
    /// so the first window after starting isn't slowed by model loading.
    public static func prewarm(locale: Locale) async throws {
        // Apps must hold a reservation for each locale they transcribe in.
        // Installing the model makes one, but the model may have come with
        // macOS or another app.
        if await !AssetInventory.reservedLocales.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            _ = try? await AssetInventory.reserve(locale: locale)
        }
        let transcriber = makeTranscriber(locale: locale)
        let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber])
        let warmup = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
        try await warmup.prepareToAnalyze(in: format)
        await warmup.cancelAndFinishNow()
    }

    static let trace = ProcessInfo.processInfo.environment["TONEDOWN_TRACE"] != nil

    static let analyzerOptions = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)

    static let useAlternatives = ProcessInfo.processInfo.environment["TONEDOWN_ALTERNATIVES"] != nil

    public static func makeTranscriber(locale: Locale, alternatives: Bool = false) -> SpeechTranscriber {
        SpeechTranscriber(locale: locale, transcriptionOptions: [],
                          reportingOptions: alternatives ? [.alternativeTranscriptions] : [],
                          attributeOptions: [.audioTimeRange])
    }

    /// Transcribes one clip to completion and returns its words, timed in the
    /// same timeline as `startTime`.
    public static func transcribe(_ buffer: AVAudioPCMBuffer, startTime: CMTime, locale: Locale) async throws -> [TimedWord] {
        try await transcribeWithAlternatives(buffer, startTime: startTime, locale: locale, alternatives: false).primary
    }

    /// Like `transcribe`, optionally also returning the recognizer's alternative readings.
    static func transcribeWithAlternatives(_ buffer: AVAudioPCMBuffer, startTime: CMTime, locale: Locale,
                                           alternatives: Bool) async throws -> (primary: [TimedWord], alternatives: [[TimedWord]]) {
        let transcriber = makeTranscriber(locale: locale, alternatives: alternatives)
        let analyzer = SpeechAnalyzer(modules: [transcriber], options: analyzerOptions)
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        continuation.yield(AnalyzerInput(buffer: buffer, bufferStartTime: startTime))
        continuation.finish()

        async let collected: ([TimedWord], [[TimedWord]]) = {
            var words: [TimedWord] = []
            var others: [[TimedWord]] = []
            for try await result in transcriber.results where result.isFinal {
                words.append(contentsOf: TimedWord.words(from: result.text))
                for alternative in result.alternatives.dropFirst() {
                    others.append(TimedWord.words(from: alternative))
                }
            }
            return (words, others)
        }()
        do {
            try await analyzer.start(inputSequence: stream)
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            await analyzer.cancelAndFinishNow()
            _ = try? await collected
            throw error
        }
        let (words, others) = try await collected
        return (words.sorted { $0.start < $1.start }, others)
    }

    /// Ways to run the recognizer on one clip, for experiments.
    public struct Variant: Sendable {
        /// Words the recognizer should expect.
        public var contextualStrings: [String] = []
        public var alternatives = false
        /// Apple's dictation model instead of the transcription model.
        public var dictation = false
        public var fastResults = false
        public init() {}
    }

    /// Transcribes one clip with a recognizer variant. Returns the primary
    /// reading and any alternatives.
    public static func transcribe(_ buffer: AVAudioPCMBuffer, startTime: CMTime, locale: Locale,
                                  variant: Variant) async throws -> (primary: [TimedWord], alternatives: [[TimedWord]]) {
        let context = AnalysisContext()
        if !variant.contextualStrings.isEmpty { context.contextualStrings[.general] = variant.contextualStrings }
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        continuation.yield(AnalyzerInput(buffer: buffer, bufferStartTime: startTime))
        continuation.finish()

        func run<Module: SpeechModule>(_ module: Module, texts: @escaping @Sendable (Module.Result) -> (AttributedString, [AttributedString])?)
            async throws -> ([TimedWord], [[TimedWord]]) {
            let analyzer = SpeechAnalyzer(modules: [module], options: analyzerOptions)
            try await analyzer.setContext(context)
            async let collected: ([TimedWord], [[TimedWord]]) = {
                var words: [TimedWord] = []
                var others: [[TimedWord]] = []
                for try await result in module.results {
                    guard let (text, alternatives) = texts(result) else { continue }
                    words.append(contentsOf: TimedWord.words(from: text))
                    for alternative in alternatives.dropFirst() { others.append(TimedWord.words(from: alternative)) }
                }
                return (words, others)
            }()
            do {
                try await analyzer.start(inputSequence: stream)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch {
                await analyzer.cancelAndFinishNow()
                _ = try? await collected
                throw error
            }
            let (words, others) = try await collected
            return (words.sorted { $0.start < $1.start }, others)
        }

        if variant.dictation {
            let module = DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [],
                                              reportingOptions: variant.alternatives ? [.alternativeTranscriptions] : [],
                                              attributeOptions: [.audioTimeRange])
            return try await run(module) { result in (result.text, result.alternatives) }
        }
        var reporting: Set<SpeechTranscriber.ReportingOption> = []
        if variant.alternatives { reporting.insert(.alternativeTranscriptions) }
        if variant.fastResults { reporting.insert(.fastResults) }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: reporting,
                                       attributeOptions: [.audioTimeRange])
        return try await run(module) { result in result.isFinal ? (result.text, result.alternatives) : nil }
    }
}

// MARK: - Analysis state

private struct Hit {
    var word: Range<Int64>
    /// Frames currently flagged in the delay line.
    var padded: Range<Int64>
    var key: String
    /// Whether `padded` comes from at least one well-contextualised estimate.
    var hasGoodEstimate: Bool
}

private extension Range where Bound == Int64 {
    func overlapFraction(with other: Range<Int64>) -> Double {
        let overlap = Swift.min(upperBound, other.upperBound) - Swift.max(lowerBound, other.lowerBound)
        guard overlap > 0 else { return 0 }
        let shorter = Swift.max(Swift.min(count, other.count), 1)
        return Double(overlap) / Double(shorter)
    }
}

/// Mutable state owned by the detector's run loop.
private struct State {
    let core: CensorCore
    let analysisRate: Double
    let sourceRate: Double
    var ring: AnalysisRing
    var resampler: Resampler
    /// Next delay-line frame to pull.
    var sourcePosition: Int64
    /// Delay-line frame corresponding to analysis sample 0.
    var origin: Int64
    var streamStartIndex: Int64 = 0
    var lastWindowEnd: Int64 = 0
    var commitBoundary: Double = -.infinity
    var lastCaption: (key: String, start: Double, end: Double)?
    var hits: [Hit] = []

    init(core: CensorCore, analysisRate: Double) {
        self.core = core
        self.analysisRate = analysisRate
        self.sourceRate = core.sampleRate
        self.ring = AnalysisRing(capacity: Int(analysisRate * 12))
        self.resampler = Resampler(from: core.sampleRate, to: analysisRate)
        self.sourcePosition = core.writePosition
        self.origin = sourcePosition
    }

    func sourceFrame(forAnalysisTime seconds: Double) -> Int64 {
        origin + Int64((seconds * sourceRate).rounded())
    }

    func analysisTime(forSourceFrame frame: Int64) -> Double {
        Double(frame - origin) / sourceRate
    }

    /// Pulls newly captured audio, downmixed and resampled, into the ring.
    /// Returns true if it had to restart the timeline.
    @discardableResult
    mutating func ingest() -> Bool {
        let write = core.writePosition
        while sourcePosition < write {
            let wanted = Int(min(write - sourcePosition, Int64(resampler.maxInputFrames)))
            guard let read = resampler.withInputBuffer({ core.readMono(from: sourcePosition, into: $0, count: wanted) }) else {
                // Fell too far behind (e.g. the Mac slept): restart the timeline here.
                sourcePosition = write
                origin = sourcePosition - Int64((Double(ring.endIndex) * sourceRate / analysisRate).rounded())
                ring.reset(at: ring.endIndex)
                streamStartIndex = ring.endIndex
                resampler.reset()
                return true
            }
            if read == 0 { return false }
            resampler.process(frames: read) { ring.append($0) }
            sourcePosition += Int64(read)
        }
        return false
    }
}

/// Recent analysis-rate audio addressed by absolute sample index.
struct AnalysisRing {
    private var samples: [Float] = []
    private let capacity: Int
    private(set) var startIndex: Int64 = 0
    var endIndex: Int64 { startIndex + Int64(samples.count) }

    init(capacity: Int) {
        self.capacity = capacity
        samples.reserveCapacity(capacity * 2)
    }

    mutating func append(_ chunk: UnsafeBufferPointer<Float>) {
        samples.append(contentsOf: chunk)
        if samples.count > capacity * 2 {
            let drop = samples.count - capacity
            samples.removeFirst(drop)
            startIndex += Int64(drop)
        }
    }

    mutating func reset(at index: Int64) {
        samples.removeAll(keepingCapacity: true)
        startIndex = index
    }

    func peak(in range: Range<Int64>) -> Float {
        let lo = Int(range.lowerBound - startIndex), hi = Int(range.upperBound - startIndex)
        guard lo >= 0, hi <= samples.count, lo < hi else { return 0 }
        var peak: Float = 0
        for i in lo..<hi { peak = max(peak, abs(samples[i])) }
        return peak
    }

    /// Copies a range into a buffer of the analyzer's format (Int16 or Float32 mono).
    func makeBuffer(_ range: Range<Int64>, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let lo = Int(range.lowerBound - startIndex), hi = Int(range.upperBound - startIndex)
        guard lo >= 0, hi <= samples.count, lo < hi,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(hi - lo))
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(hi - lo)
        let channels = Int(format.channelCount)
        if let int16 = buffer.int16ChannelData {
            let stride = format.isInterleaved ? channels : 1
            for i in lo..<hi {
                let value = Int16(max(-1, min(1, samples[i])) * Float(Int16.max))
                for c in 0..<channels {
                    if format.isInterleaved { int16[0][(i - lo) * stride + c] = value }
                    else { int16[c][i - lo] = value }
                }
            }
        } else if let float = buffer.floatChannelData {
            let stride = format.isInterleaved ? channels : 1
            for i in lo..<hi {
                for c in 0..<channels {
                    if format.isInterleaved { float[0][(i - lo) * stride + c] = samples[i] }
                    else { float[c][i - lo] = samples[i] }
                }
            }
        } else {
            return nil
        }
        return buffer
    }
}

/// Streaming mono sample-rate converter (delay-line rate → analyzer rate).
struct Resampler {
    let maxInputFrames = 8192
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private let converter: AVAudioConverter?
    private let ratio: Double

    init(from sourceRate: Double, to targetRate: Double) {
        let inFormat = AVAudioFormat(standardFormatWithSampleRate: sourceRate, channels: 1)!
        let outFormat = AVAudioFormat(standardFormatWithSampleRate: targetRate, channels: 1)!
        ratio = targetRate / sourceRate
        input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(maxInputFrames))!
        output = AVAudioPCMBuffer(pcmFormat: outFormat,
                                  frameCapacity: AVAudioFrameCount(Double(maxInputFrames) * ratio) + 64)!
        if sourceRate == targetRate {
            converter = nil
        } else {
            converter = AVAudioConverter(from: inFormat, to: outFormat)
            converter?.primeMethod = .none
            converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        }
    }

    func reset() { converter?.reset() }

    /// Lets the caller fill the input buffer; returns its result unchanged.
    func withInputBuffer<R>(_ body: (UnsafeMutablePointer<Float>) -> R) -> R {
        body(input.floatChannelData![0])
    }

    func process(frames: Int, emit: (UnsafeBufferPointer<Float>) -> Void) {
        input.frameLength = AVAudioFrameCount(frames)
        guard let converter else {
            emit(UnsafeBufferPointer(start: input.floatChannelData![0], count: frames))
            return
        }
        output.frameLength = 0
        let source = input
        let consumed = Flag()
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if consumed.value {
                status.pointee = .noDataNow
                return nil
            }
            consumed.value = true
            status.pointee = .haveData
            return source
        }
        if output.frameLength > 0 {
            emit(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
        }
    }

    private final class Flag: @unchecked Sendable { var value = false }
}
