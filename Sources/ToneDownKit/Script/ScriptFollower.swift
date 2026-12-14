import Foundation

/// Follows text known ahead of time (captions, lyrics) against what the live
/// recognizer hears, and says where the next swear will fall.
///
/// Listening alone has to recognize a swear in the fraction of a second before
/// it plays, and the recognizer is slowest on exactly those words. With the
/// text in hand, ToneDown only has to know where it is in it. The word before
/// a swear is enough: once that word is heard, the bleep starts at its end.
/// Where the text carries a time for every word, the bleep can be placed from
/// the clock alone, before the word before it is even said.
///
/// Times are seconds on the live detector's timeline. This type holds the
/// decisions only; the caller turns them into delay-line frames.
public struct ScriptFollower: Sendable {
    public struct Tuning: Sendable, Equatable {
        /// Script words searched behind and ahead of the last known place.
        public var lookBehind = 15
        public var lookAhead = 70
        /// Matched weight needed to move the place nearby, and to find it from nothing.
        public var nearbyWeight = 5.0
        public var anywhereWeight = 10.0
        /// A place found from nothing must beat the next best by this much.
        public var anywhereLead = 3.0
        /// The place is trusted for this long after the last match.
        public var holdSeconds = 6.0
        /// Timed prediction needs this many recent matches agreeing within `maxSpread`.
        public var minOffsets = 4
        public var maxSpread = 0.18
        /// Extra bleeped on each side of a word placed by the clock alone, at least.
        public var clockGuard = 0.15
        /// A swear is expected within this long of the word before it, or the place is wrong.
        public var maxWait = 1.5

        public init() {}
    }

    /// Where the live sound is in the script.
    public struct Place: Sendable, Equatable {
        /// Index of the last script word heard.
        public var index: Int
        /// Live time at which that word started.
        public var time: Double
        /// Live time minus script time, when the script times every word and
        /// recent matches agree. Nil otherwise.
        public var offset: Double?
    }

    /// A swear the script says is here.
    public struct Mark: Sendable, Equatable {
        /// Index into the script's swears.
        public var swear: Int
        public var range: Range<Double>
    }

    public struct Decision: Sendable {
        /// The stretch this pass decides: script marks inside it are replaced by `marks`.
        public var zone: Range<Double>
        public var marks: [Mark]
    }

    public var tuning = Tuning()
    public let script: Script
    public private(set) var swears: [ScriptSwear]
    public private(set) var place: Place?
    private var filter: ProfanityFilter
    /// Recent (live time, live start minus script start) of matched words.
    private var offsets: [(time: Double, value: Double)] = []
    /// Bleeps that have started to play, by swear: where each began, and
    /// where it ended once playback passed its end.
    private var playing: [Int: (start: Double, finished: Double?)] = [:]
    /// What the last pass asked for, by swear.
    private var lastAsked: [Int: Range<Double>] = [:]
    private let weights: [Double]
    /// For each script word, the index of the swear it belongs to.
    private var swearOfWord: [Int: Int] = [:]

    public init(script: Script, filter: ProfanityFilter) {
        self.script = script
        self.filter = filter
        swears = script.swears(filter: filter)
        // Long words say more about where we are than "the" does.
        weights = script.words.map { 1 + Double(min($0.key.count, 8)) / 2 }
        index()
    }

    public mutating func update(filter: ProfanityFilter) {
        self.filter = filter
        swears = script.swears(filter: filter)
        index()
    }

    private mutating func index() {
        swearOfWord.removeAll()
        for (number, swear) in swears.enumerated() {
            for word in swear.words { swearOfWord[word] = number }
        }
    }

    /// Whether the place is known as of live time `now`.
    public func isFollowing(at now: Double) -> Bool {
        guard let place else { return false }
        return now - place.time <= tuning.holdSeconds
    }

    // MARK: Following

    /// Takes one pass of the recognizer (the words in the audio from `start`
    /// to `cut`) and returns where the script's swears fall around the cut.
    public mutating func ingest(_ live: [TimedWord], start: Double, cut: Double, played: Double,
                                padBefore: Double, padAfter: Double, hold: Double) -> Decision {
        let zone = (cut - 1.5)..<(cut + 2.5)
        let keys = live.map { ProfanityFilter.normalize($0.text) }
        // The last word may still be being said: its text and its end aren't settled.
        let tail = live.indices.last.flatMap { cut - live[$0].end < 0.07 ? $0 : nil }

        // 1. Where are we?
        if let known = place, cut - known.time > tuning.holdSeconds { place = nil }
        var pairs: [(live: Int, script: Int)] = []
        if !live.isEmpty {
            if let known = place {
                let lo = max(0, known.index - tuning.lookBehind), hi = min(script.words.count, known.index + tuning.lookAhead)
                if let found = align(keys, live: live, in: lo..<hi), found.weight >= tuning.nearbyWeight {
                    pairs = found.pairs
                }
            }
            if pairs.isEmpty, let found = align(keys, live: live, in: 0..<script.words.count, needUnique: true),
               found.weight >= tuning.anywhereWeight, found.pairs.count >= 3 {
                pairs = found.pairs
                offsets.removeAll()
            }
        }
        if let last = pairs.last {
            // Offsets from words that are finished, where the script times its words.
            for pair in pairs where pair.live != tail && script.words[pair.script].exactTime {
                let value = live[pair.live].start - script.words[pair.script].start
                if !offsets.contains(where: { abs($0.time - live[pair.live].start) < 0.02 }) {
                    offsets.append((live[pair.live].start, value))
                }
            }
            offsets.removeAll { cut - $0.time > 12 }
            if offsets.count > 16 { offsets.removeFirst(offsets.count - 16) }
            place = Place(index: last.script, time: live[last.live].start, offset: stableOffset()?.offset)
        }
        guard let place, !swears.isEmpty else { return Decision(zone: zone, marks: []) }

        // 2. Where do the swears near here fall? Each source of knowledge
        //    narrows the stretch: the clock gives a wide guess ahead of time,
        //    the words heard around the swear trim it, and the swear itself,
        //    once heard in full, pins it down.
        var marks: [Mark] = []
        let timing = stableOffset()
        for (number, swear) in swears.enumerated() {
            let first = swear.words.lowerBound, last = swear.words.upperBound
            guard last >= place.index - 6, first <= place.index + 16 else { continue }

            // Heard in full: the recognizer's own timing for it.
            let heard = pairs.filter { swear.words.contains($0.script) && $0.live != tail }
            if let from = heard.first, let to = heard.last, heard.count == swear.words.count, from.live <= to.live {
                let text = live[from.live...to.live].map(\.text).joined(separator: " ")
                let end = max(live[from.live].start + 0.1,
                              min(live[to.live].end, live[from.live].start + SpeechWindowDetector.plausibleDuration(of: text)))
                marks.append(Mark(swear: number, range: (live[from.live].start - padBefore)..<(end + padAfter)))
                continue
            }

            // By the clock: the script times its words and recent matches agree
            // on the offset. Two recognizers place the same word up to a quarter
            // of a second apart, so this is a wide guess: a safety net for when
            // the words just before the swear aren't heard in time.
            var guess: Range<Double>?
            if let timing, script.words[first].exactTime {
                let margin = max(tuning.clockGuard, 1.5 * timing.spread)
                let from = script.words[first].start + timing.offset - margin
                let to = script.words[last].end + timing.offset + margin
                if to > played - 0.3, from < cut + 2.5 { guess = from..<to }
            }

            // By its neighbours, in the live recognizer's own timing.
            let before = pairs.last { $0.script < first }
            let after = pairs.first { $0.script > last }
            let nothingAfter = after == nil
            /// When a heard word ended. One still being said is stretched to the cut: use its likely length.
            func end(of pair: (live: Int, script: Int)) -> Double {
                let word = live[pair.live]
                return pair.live == tail ? min(cut, word.start + Self.likelyDuration(of: word.text)) : word.end
            }
            var begins: Double?
            if let before, before.script == first - 1 {
                // The word before it: the swear starts where that word ends. If
                // several words have gone by since and none was placed, the place is wrong.
                let ended = end(of: before)
                let unplaced = live.count - 1 - before.live
                if cut - ended < tuning.maxWait, !nothingAfter || unplaced <= (last - first + 1) + 2 { begins = ended - 0.02 }
            } else if let before, before.script == first - 2, nothingAfter, before.live >= live.count - 2 {
                // Two words before it, and the word between hasn't been placed:
                // allow for that word, by the script's timing or by its length.
                let between = script.words[first - 1]
                var allow = Self.likelyDuration(of: between.text) + 0.1
                if between.exactTime, script.words[first].exactTime {
                    allow = min(allow, max(0.06, script.words[first].start - between.start))
                }
                let ended = end(of: before)
                if cut - ended < tuning.maxWait { begins = ended + allow - 0.05 }
            }
            var resumed: Double?
            if let after, after.script == last + 1 { resumed = live[after.live].start }

            let longest = 0.45 * Double(last - first + 1) + 0.35
            var from: Double?, to: Double?
            if let begins {
                from = begins
                if let resumed, resumed > begins, resumed - begins < tuning.maxWait {
                    to = resumed + 0.02   // heard on both sides: the swear is what lies between
                } else if let guess {
                    to = min(max(guess.upperBound, begins + 0.3), begins + longest + 0.3)
                } else {
                    to = min(cut + hold, begins + longest)   // open until the next pass, no longer than a swear lasts
                }
            } else if let guess {
                // Only the clock so far. If the word after it has been heard, stop there.
                from = guess.lowerBound
                to = resumed.map { min(guess.upperBound, $0 + 0.02) } ?? guess.upperBound
            }
            // A stretch that hasn't begun yet by this reckoning (or ended before it began) is no mark.
            if let from, let to, to > from, to > zone.lowerBound, from < zone.upperBound {
                marks.append(Mark(swear: number, range: from..<to))
            }
        }
        return Decision(zone: zone, marks: settle(marks, played: played, zone: zone))
    }

    /// A bleep that has started to play can't be un-played, so from then on
    /// its start stays put, and once playback has passed its end it is over.
    /// Without this, a guess that shifts between passes would be heard as a
    /// stutter of short bleeps around the word.
    private mutating func settle(_ marks: [Mark], played: Double, zone: Range<Double>) -> [Mark] {
        // Playback may have entered a stretch the last pass asked for.
        for (swear, range) in lastAsked where playing[swear] == nil && played >= range.lowerBound {
            playing[swear] = (range.lowerBound, played >= range.upperBound ? range.upperBound : nil)
        }
        var settled: [Mark] = []
        var seen = Set<Int>()
        for var mark in marks {
            seen.insert(mark.swear)
            if let state = playing[mark.swear] {
                if let finished = state.finished {
                    // Over. A new stretch counts only if it lies clear of the old one (the same words said again).
                    if mark.range.lowerBound < finished + 1.0 {
                        mark.range = state.start..<max(finished, state.start)
                    } else {
                        playing[mark.swear] = nil
                    }
                } else {
                    mark.range = state.start..<max(mark.range.upperBound, state.start + 0.05)
                    if played >= mark.range.upperBound { playing[mark.swear] = (state.start, mark.range.upperBound) }
                }
            } else if played >= mark.range.lowerBound {
                // It has begun: whatever played of it is part of the bleep.
                playing[mark.swear] = (mark.range.lowerBound, played >= mark.range.upperBound ? mark.range.upperBound : nil)
            }
            settled.append(mark)
        }
        // A bleep under way whose mark vanished this pass ends where playback is.
        for (swear, state) in playing where !seen.contains(swear) {
            let end = state.finished ?? max(played, state.start + 0.05)
            if state.finished == nil { playing[swear] = (state.start, end) }
            if end > zone.lowerBound { settled.append(Mark(swear: swear, range: state.start..<end)) }
        }
        playing = playing.filter { $0.value.start > zone.lowerBound - 30 }
        lastAsked.removeAll()
        for mark in settled { lastAsked[mark.swear] = mark.range }
        return settled
    }

    /// How long a word usually takes to say. On the short side: starting a
    /// bleep a little early clips the end of an innocent word, starting late
    /// lets the swear's first sound out.
    static func likelyDuration(of text: String) -> Double {
        let letters = text.filter { $0.isLetter || $0.isNumber }.count
        return max(0.06, 0.03 + 0.04 * Double(letters))
    }

    /// The offset recent matches agree on, and how far they scatter around it.
    private func stableOffset() -> (offset: Double, spread: Double)? {
        guard offsets.count >= tuning.minOffsets else { return nil }
        let values = offsets.suffix(10).map(\.value).sorted()
        let median = values[values.count / 2]
        let deviations = values.map { abs($0 - median) }.sorted()
        let spread = deviations[deviations.count / 2]
        return spread <= tuning.maxSpread ? (median, spread) : nil
    }

    // MARK: Alignment

    /// Lines the heard words up with a stretch of the script (local sequence
    /// alignment) and returns the matched pairs of the best run.
    private func align(_ keys: [String], live: [TimedWord], in region: Range<Int>, needUnique: Bool = false)
        -> (pairs: [(live: Int, script: Int)], weight: Double)? {
        let m = keys.count, n = region.count
        guard m > 0, n > 0 else { return nil }
        let liveIsSwear = live.map { filter.match(word: $0.text) != nil }
        let words = script.words
        // score[i][j]: best run ending with live word i-1 and script word j-1.
        var score = [Double](repeating: 0, count: (m + 1) * (n + 1))
        var from = [UInt8](repeating: 0, count: (m + 1) * (n + 1))   // 1 diagonal, 2 up (skip live), 3 left (skip script)
        var best = 0.0, bestCell = 0
        // The best run ending at each script word, for the uniqueness test.
        var columnBest = [Double](repeating: 0, count: n + 1)
        for i in 1...m {
            for j in 1...n {
                let word = words[region.lowerBound + j - 1]
                let cell = i * (n + 1) + j
                var diagonal = score[cell - (n + 1) - 1]
                if word.isMasked {
                    diagonal += liveIsSwear[i - 1] ? 2 : -1
                } else if !word.key.isEmpty && word.key == keys[i - 1] {
                    diagonal += weights[region.lowerBound + j - 1]
                } else {
                    diagonal -= 2
                }
                let up = score[cell - (n + 1)] - 1
                // The recognizer often drops a swear the script has: skipping one costs nothing.
                let left = score[cell - 1] - (word.isMasked ? 0 : 1)
                var value = 0.0
                var step: UInt8 = 0
                if diagonal > value { value = diagonal; step = 1 }
                if up > value { value = up; step = 2 }
                if left > value { value = left; step = 3 }
                score[cell] = value
                from[cell] = step
                if value > best { best = value; bestCell = cell }
                if value > columnBest[j] { columnBest[j] = value }
            }
        }
        guard best > 0 else { return nil }
        // Walk back from the best cell, collecting the words that matched.
        var pairs: [(live: Int, script: Int)] = []
        var cell = bestCell
        while cell > 0, from[cell] != 0 {
            let i = cell / (n + 1), j = cell % (n + 1)
            switch from[cell] {
            case 1:
                let word = words[region.lowerBound + j - 1]
                // A hidden swear lined up with a swear the recognizer heard counts as that word.
                if word.isMasked ? liveIsSwear[i - 1] : word.key == keys[i - 1] {
                    pairs.append((i - 1, region.lowerBound + j - 1))
                }
                cell -= (n + 1) + 1
            case 2: cell -= n + 1
            default: cell -= 1
            }
        }
        pairs.reverse()
        guard !pairs.isEmpty else { return nil }
        if needUnique {
            // The same words elsewhere in the script (a chorus, a catchphrase) say nothing about where we are.
            let end = bestCell % (n + 1)
            for j in 1...n where abs(j - end) > m + 4 && columnBest[j] > best - tuning.anywhereLead { return nil }
        }
        let weight = pairs.reduce(0.0) { $0 + (words[$1.script].isMasked ? 2 : weights[$1.script]) }
        return (pairs, weight)
    }
}
