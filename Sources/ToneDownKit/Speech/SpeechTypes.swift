import CoreMedia
import Foundation
import Speech

/// A recognized word with its position in the analysis timeline (seconds).
public struct TimedWord: Sendable, Equatable {
    public var text: String
    public var start: Double
    public var end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }

    public var mid: Double { (start + end) / 2 }

    /// Splits a transcription into words. Runs carry the audio time range of
    /// each token; tokens without leading whitespace continue the previous
    /// word, and a run holding several words gets its range shared out by
    /// character count.
    public static func words(from text: AttributedString) -> [TimedWord] {
        var words: [TimedWord] = []
        var current: TimedWord?

        func flush() {
            if let word = current, !word.text.isEmpty { words.append(word) }
            current = nil
        }

        for run in text.runs {
            let piece = String(text[run.range].characters)
            guard let range = run.audioTimeRange, range.duration.seconds.isFinite else {
                if piece.contains(where: \.isWhitespace) { flush() }
                else if current != nil { current!.text += piece }
                continue
            }
            let start = range.start.seconds, end = range.end.seconds
            let tokens = piece.split(whereSeparator: \.isWhitespace).map(String.init)
            if tokens.isEmpty { flush(); continue }
            let continues = !(piece.first?.isWhitespace ?? true) && current != nil

            if tokens.count == 1 {
                if continues {
                    current!.text += tokens[0]
                    current!.end = max(current!.end, end)
                } else {
                    flush()
                    current = TimedWord(text: tokens[0], start: start, end: end)
                }
                if piece.last?.isWhitespace == true { flush() }
                continue
            }

            // Several words in one run: distribute the time range.
            let totalCharacters = Double(tokens.reduce(0) { $0 + $1.count })
            var cursor = start
            for (index, token) in tokens.enumerated() {
                let share = (end - start) * Double(token.count) / max(totalCharacters, 1)
                let word = TimedWord(text: token, start: cursor, end: cursor + share)
                cursor += share
                if index == 0 && continues {
                    current!.text += token
                    current!.end = word.end
                    flush()
                } else {
                    flush()
                    current = word
                }
            }
            if piece.last?.isWhitespace == true { flush() }
        }
        flush()
        return words
    }
}

/// A word ToneDown censored (or tried to).
public struct CensorEvent: Sendable, Identifiable, Equatable {
    public let id: UUID
    /// What the recognizer heard. Only show it masked.
    public var text: String
    public var category: ProfanityCategory
    /// Censored frame range in the delay line (includes padding).
    public var range: Range<Int64>
    /// How far ahead of playback the word was flagged. Negative means late.
    public var leadSeconds: Double
    /// Seconds of the word that had already played before it was flagged.
    public var missedSeconds: Double
    /// Seconds between the end of the word being captured and its detection.
    public var detectionLatency: Double
    public var detectedAt: Date

    public init(id: UUID, text: String, category: ProfanityCategory, range: Range<Int64>, leadSeconds: Double,
                missedSeconds: Double, detectionLatency: Double, detectedAt: Date) {
        self.id = id
        self.text = text
        self.category = category
        self.range = range
        self.leadSeconds = leadSeconds
        self.missedSeconds = missedSeconds
        self.detectionLatency = detectionLatency
        self.detectedAt = detectedAt
    }

    public var masked: String { ProfanityFilter.masked(text) }
    /// Seconds since the word was found, never negative. A bleep is found a
    /// moment before its word plays, so its time can be just ahead of the clock.
    public func age(at now: Date) -> TimeInterval { max(0, now.timeIntervalSince(detectedAt)) }
    /// The bleep began by the end of the word's first sound. At the
    /// automatic 0.2 s delay, when ToneDown can only listen, that first
    /// sound often gets out: "fu" is heard, the rest is bleeped.
    public var wasCaughtInTime: Bool { missedSeconds <= Self.firstSound }
    /// The bleep covered the whole word.
    public var wasWhole: Bool { missedSeconds <= 0.02 }
    /// How long the first sound of a word lasts, roughly.
    public static let firstSound = 0.15
}

/// A transcribed word for live captions, positioned in the delay line.
public struct CaptionWord: Sendable, Equatable, Identifiable {
    public var id: Int64 { range.lowerBound }
    public var text: String
    public var range: Range<Int64>

    public init(text: String, range: Range<Int64>) {
        self.text = text
        self.range = range
    }

    /// Whether most of this word falls inside a censored range.
    public func isCensored(by ranges: some Sequence<Range<Int64>>) -> Bool {
        let length = max(range.count, 1)
        for censored in ranges {
            let overlap = min(range.upperBound, censored.upperBound) - max(range.lowerBound, censored.lowerBound)
            if overlap * 2 >= length { return true }
        }
        return false
    }

    /// Whether to show this word masked in the captions: most of it falls
    /// inside a bleep, and it is the word that was bleeped there. A bleep's
    /// padding can cover most of a short word next to it ("you" in "bitch
    /// you"), which played and isn't a swear, so it stays as it is.
    public func isBleeped(by events: some Sequence<CensorEvent>, filter: ProfanityFilter) -> Bool {
        let covering = events.filter { isCensored(by: CollectionOfOne($0.range)) }
        guard !covering.isEmpty else { return false }
        if filter.match(word: text) != nil { return true }
        // A word the filter doesn't catch now but was bleeped as heard: part
        // of a phrase ("god damn"), or caught under other settings. Events
        // known ahead carry the word masked ("g** d***"), so compare shapes.
        let key = ProfanityFilter.normalize(text)
        guard !key.isEmpty else { return false }
        let shape = Self.shape(ProfanityFilter.masked(text))
        return covering.contains { event in
            event.text.split(whereSeparator: \.isWhitespace).contains { token in
                token.contains("*") ? Self.shape(String(token)) == shape : ProfanityFilter.normalize(String(token)) == key
            }
        }
    }

    /// "F***!" → "f***".
    private static func shape(_ text: String) -> String {
        String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "*" })
    }
}

public struct DetectorMetrics: Sendable, Equatable {
    /// Audio length of the analysed window.
    public var windowSeconds: Double
    /// Wall time spent transcribing it.
    public var processingSeconds: Double
    /// How far the analysis trails the capture head.
    public var lagSeconds: Double
    public var skippedSilence: Bool
}

/// One pass of the live recognizer: the words it heard in the audio up to
/// the capture head, timed in seconds on the detector's own timeline.
public struct DetectorWindow: Sendable {
    public var start: Double
    public var cut: Double
    public var atStreamStart: Bool
    public var words: [TimedWord]
    /// Delay-line frame of analysis time zero, and the delay line's rate.
    public var origin: Int64
    public var sourceRate: Double
    /// How long a mark for a word still being said should stay open past the
    /// cut: long enough to reach the next pass.
    public var hold: Double

    public init(start: Double, cut: Double, atStreamStart: Bool, words: [TimedWord], origin: Int64, sourceRate: Double,
                hold: Double = 0.2) {
        self.start = start
        self.cut = cut
        self.atStreamStart = atStreamStart
        self.words = words
        self.origin = origin
        self.sourceRate = sourceRate
        self.hold = hold
    }

    /// The delay-line frame of a time on the detector's timeline.
    public func frame(at seconds: Double) -> Int64 {
        origin + Int64((seconds * sourceRate).rounded())
    }
}

public enum DetectorEvent: Sendable {
    case ready
    case censored(CensorEvent)
    case captions([CaptionWord])
    case metrics(DetectorMetrics)
    case error(String)
}

/// Tunables for windowed detection.
public struct DetectorConfiguration: Sendable, Equatable, Codable {
    public var localeIdentifier: String = "en_US"
    /// Audio re-transcribed on each pass. Longer gives more context.
    public var windowSeconds: Double = 2.5
    /// Interval between passes. Shorter flags words sooner but costs more CPU.
    public var hopSeconds: Double = 0.3
    /// Words this close to the start of a window lack left context, so they're
    /// left to earlier windows.
    public var leftGuardSeconds: Double = 0.3
    /// Words within this distance of the window start have looser timestamps
    /// (±0.2 s observed) and get `lowContextPadSeconds` of extra padding.
    public var lowContextSeconds: Double = 0.9
    public var lowContextPadSeconds: Double = 0.12
    /// Words ending this close to the end of a window may be cut off and are
    /// left to the next window.
    public var rightGuardSeconds: Double = 0.12
    /// Extra audio censored before and after each word.
    public var padBeforeSeconds: Double = 0.06
    public var padAfterSeconds: Double = 0.08
    /// Windows quieter than this peak level are skipped (≈ −54 dBFS).
    public var silencePeak: Float = 0.002
    /// Captions are committed once a word has this much audio after it.
    public var captionSettleSeconds: Double = 0.7

    public init() {}

    public var locale: Locale { Locale(identifier: localeIdentifier) }
}
