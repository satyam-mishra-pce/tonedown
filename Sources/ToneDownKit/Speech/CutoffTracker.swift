import Foundation

/// The live detector's fast policy: act on the word that is still being said.
///
/// With a delay of a quarter of a second there is no time to wait for a word
/// to finish. Every pass re-transcribes the last couple of seconds up to the
/// capture head, and a filtered word counts even when it is the last thing
/// heard. Its mark is held open past the cut until the next pass. The newest
/// pass decides the most recent stretch of audio, so a mark can be taken back
/// before it plays ("Dick" becomes "Dickens"). A later pass that still hears
/// the swear may not move the mark's start later, only earlier.
///
/// This type holds the decisions only. Times are seconds on the detector's
/// analysis timeline; the detector turns them into delay-line frames.
public struct CutoffTracker: Sendable {
    public struct Tuning: Sendable, Equatable {
        /// Audio re-transcribed on each pass.
        public var window = 2.0
        /// Least new audio between passes. At 0.1 s the detector catches as much
        /// as at 0.06 s for delays of 0.3 s and up, with 40% less work.
        public var hop = 0.10
        /// A word this close to the start of a window lacks context and is ignored.
        public var leftGuard = 0.3
        /// A pass decides audio at least this far from its own start.
        public var goodLeft = 0.9
        /// A word ending this close to the cut is still being said.
        public var tailSlack = 0.07
        /// A tail mark stays open this long past the cut, on top of one hop.
        public var holdExtra = 0.10
        /// Live captions are committed once a word has this much audio after it.
        public var captionSettle = 0.4

        public init() {}

        public var hold: Double { hop + holdExtra }

        /// The tuning for a delay. Below 0.3 s every millisecond counts: a pass
        /// starts as soon as the one before it has finished, and hears 1.5 s,
        /// which takes about 48 ms on an M4 against 55 ms for 2 s. At 0.2 s,
        /// on eight recordings with 133 swears, that bleeped some of 96
        /// against 87 for 2 s every 0.1 s, and left 14 recognizable against
        /// 41. From 0.3 s up, 2 s every 0.1 s catches as much with less work.
        public static func suited(to delay: Double) -> Tuning {
            var tuning = Tuning()
            if delay < 0.3 {
                tuning.hop = 0.03
                tuning.window = 1.5
            }
            return tuning
        }
    }

    /// One pass of the recognizer.
    public struct Window: Sendable {
        /// Where the transcribed audio starts and ends (the capture head).
        public var start: Double
        public var cut: Double
        /// The audio starts where the stream starts, so its first words have all the context there is.
        public var atStreamStart: Bool
        public var words: [TimedWord]

        public init(start: Double, cut: Double, atStreamStart: Bool, words: [TimedWord]) {
            self.start = start
            self.cut = cut
            self.atStreamStart = atStreamStart
            self.words = words
        }
    }

    /// A swear this pass heard in full for the first time.
    public struct Confirmed: Sendable, Equatable {
        public var id: Int
        public var text: String
        public var category: ProfanityCategory
        /// Censored stretch, padding included.
        public var range: Range<Double>
        public var wordStart: Double
        public var wordEnd: Double
        /// How far ahead of playback the mark was when first placed. Negative means late.
        public var lead: Double
        /// Seconds of the marked stretch that had already played when it was marked.
        public var missed: Double
        /// From the word's start to the cut of the pass that first heard it.
        public var noticedAfter: Double
    }

    public struct Decision: Sendable {
        /// The stretch this pass decides: marks inside it are replaced by `ranges`.
        public var zone: Range<Double>
        public var ranges: [Range<Double>]
        public var confirmed: [Confirmed]
    }

    struct Hit: Sendable {
        var id: Int
        var text: String
        var category: ProfanityCategory
        var wordStart: Double
        var wordEnd: Double
        var range: Range<Double>
        var isTail: Bool
        var lead: Double
        var missed: Double
        var noticedAfter: Double
        var reported: Bool
    }

    public var tuning: Tuning
    private(set) var active: [Hit] = []
    private var nextID = 1
    /// Stretches already reported, so a word that is taken back and then
    /// heard again counts once.
    private var reportedRanges: [Range<Double>] = []

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    /// Forgets every open decision (the timeline restarted).
    public mutating func reset() {
        active.removeAll()
        reportedRanges.removeAll()
    }

    /// Whether a mark is being held open for a word that hadn't ended at the last pass.
    public var hasOpenTail: Bool { active.contains { $0.isTail } }

    /// Takes one pass's words and returns what should now be censored in the
    /// stretch that pass decides. `played` is the playback position.
    public mutating func ingest(_ window: Window, filter: ProfanityFilter, padBefore: Double, padAfter: Double,
                                played: Double) -> Decision {
        let hold = tuning.hold
        let zoneStart = window.atStreamStart ? window.start
            : max(window.start, window.cut - (tuning.window - tuning.goodLeft))
        let zoneEnd = window.cut + hold + padAfter

        var fresh: [Hit] = []
        let words = window.words
        for match in filter.matches(in: words.map(\.text)) {
            let first = words[match.words.lowerBound], last = words[match.words.upperBound]
            if !window.atStreamStart && first.start - window.start < tuning.leftGuard { continue }
            let text = words[match.words].map(\.text).joined(separator: " ")
            let isTail = window.cut - last.end < tuning.tailSlack
            var end: Double
            if isTail {
                end = window.cut + hold
            } else {
                // Recognizers fold the pause after a word into it.
                end = min(last.end, first.start + SpeechWindowDetector.plausibleDuration(of: text))
                end = max(end, first.start + 0.1)
            }
            let range = (first.start - padBefore) ..< (end + padAfter)
            guard range.upperBound > zoneStart else { continue }
            fresh.append(Hit(id: 0, text: text, category: match.category, wordStart: first.start,
                             wordEnd: isTail ? window.cut : last.end, range: range, isTail: isTail,
                             lead: 0, missed: 0, noticedAfter: max(0, window.cut - first.start), reported: false))
        }
        fresh.sort { $0.range.lowerBound < $1.range.lowerBound }

        // Overlapping matches (a phrase and a word inside it) are one bleep.
        var merged: [Hit] = []
        for hit in fresh {
            if var last = merged.last, hit.range.lowerBound <= last.range.upperBound {
                last.range = last.range.lowerBound ..< max(last.range.upperBound, hit.range.upperBound)
                last.wordEnd = max(last.wordEnd, hit.wordEnd)
                last.isTail = last.isTail || hit.isTail
                if hit.text.count > last.text.count { last.text = hit.text; last.category = hit.category }
                merged[merged.count - 1] = last
            } else {
                merged.append(hit)
            }
        }

        // Carry over what earlier passes decided about the same stretch.
        var decided: [Hit] = active.filter { $0.range.upperBound <= zoneStart }
        let open = active.filter { $0.range.upperBound > zoneStart }
        var confirmed: [Confirmed] = []
        for var hit in merged {
            if let old = open.first(where: { $0.range.overlaps(hit.range) }) {
                hit.id = old.id
                hit.lead = old.lead
                hit.noticedAfter = old.noticedAfter
                hit.reported = old.reported
                hit.missed = old.missed
                if old.range.lowerBound < hit.range.lowerBound {
                    // The earliest start wins.
                    hit.range = old.range.lowerBound ..< hit.range.upperBound
                } else if hit.range.lowerBound < old.range.lowerBound {
                    // The start moved earlier: whatever of the new part already played, leaked.
                    hit.missed += max(0, min(played, old.range.lowerBound) - hit.range.lowerBound)
                }
            } else {
                hit.id = nextID
                nextID += 1
                hit.lead = hit.range.lowerBound - played
                hit.missed = max(0, min(played, hit.range.upperBound) - hit.range.lowerBound)
            }
            if !hit.isTail && !hit.reported {
                hit.reported = true
                let again = reportedRanges.contains { other in
                    let overlap = min(other.upperBound, hit.range.upperBound) - max(other.lowerBound, hit.range.lowerBound)
                    return overlap > 0.3 * min(other.upperBound - other.lowerBound, hit.range.upperBound - hit.range.lowerBound)
                }
                if !again {
                    reportedRanges.append(hit.range)
                    if reportedRanges.count > 32 { reportedRanges.removeFirst() }
                    confirmed.append(Confirmed(id: hit.id, text: hit.text, category: hit.category, range: hit.range,
                                               wordStart: hit.wordStart, wordEnd: hit.wordEnd, lead: hit.lead,
                                               missed: hit.missed, noticedAfter: hit.noticedAfter))
                }
            }
            decided.append(hit)
        }
        if decided.count > 64 { decided.removeFirst(decided.count - 64) }
        active = decided

        return Decision(zone: zoneStart..<zoneEnd, ranges: merged.map(\.range), confirmed: confirmed)
    }
}
