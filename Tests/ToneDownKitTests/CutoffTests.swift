import Foundation
import Testing
@testable import ToneDownKit

@Suite struct FrameRangesTests {
    @Test func insertMergesAndRemoveSplits() {
        var set = FrameRanges([10..<20, 30..<40])
        set.insert(18..<32)
        #expect(set.ranges == [10..<40])
        set.remove(15..<25)
        #expect(set.ranges == [10..<15, 25..<40])
        #expect(set.clipped(to: 12..<30) == [12..<15, 25..<30])
        set.prune(before: 27)
        #expect(set.ranges == [27..<40])
    }
}

@Suite struct MarkBoardTests {
    /// Renders the whole delay line and returns which input frames came out silenced.
    private static func play(_ core: CensorCore, frames: Int) -> [Bool] {
        var out = [Float](repeating: 0, count: 2 * 512)
        var silenced: [Bool] = []
        var written = 0
        while written < frames {
            let chunk = [Float](repeating: 0.5, count: 2 * 512)
            chunk.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress!, frames: 512, channels: 2) }
            out.withUnsafeMutableBufferPointer { core.renderInterleaved($0.baseAddress!, frames: 512, channels: 2) }
            for i in 0..<512 { silenced.append(out[2 * i] == 0) }
            written += 512
        }
        return silenced
    }

    private func makeCore() -> CensorCore {
        let core = CensorCore(sampleRate: 48_000, capacitySeconds: 4)
        core.delaySeconds = 0.25
        core.setMode(.silence)
        return core
    }

    /// Output index at which input frame `i` is heard (see CensorCoreTests).
    private func heard(_ i: Int) -> Int { i + 12_000 - 512 }

    @Test func aFrameStaysCensoredWhileAnySourceWantsIt() {
        let core = makeCore()
        let board = MarkBoard(core: core)
        _ = Self.play(core, frames: 24_000)   // let it start
        board.mark(40_000..<44_000, source: .live)
        board.mark(42_000..<46_000, source: .readAhead)
        board.unmark(40_000..<44_000, source: .live)   // the live detector changes its mind
        let silenced = Self.play(core, frames: 48_000)
        func isSilent(_ frame: Int) -> Bool { silenced[heard(frame) - 24_000] }
        #expect(!isSilent(41_000), "only the live source wanted this, and it let go")
        #expect(isSilent(43_000), "read-ahead still wants this")
        #expect(isSilent(45_000))
        #expect(!isSilent(47_000))
    }

    @Test func replaceOnlyTouchesItsZone() {
        let core = makeCore()
        let board = MarkBoard(core: core)
        board.mark(1_000..<2_000, source: .live)
        board.mark(5_000..<6_000, source: .live)
        board.replace([5_500..<7_000], in: 4_000..<8_000, source: .live)
        #expect(board.ranges(of: .live) == [1_000..<2_000, 5_500..<7_000])
        board.replace([], in: 4_000..<8_000, source: .live)
        #expect(board.ranges(of: .live) == [1_000..<2_000])
        #expect(board.isMarked(1_500))
        #expect(!board.isMarked(5_700))
    }

    @Test func clearDropsWhatASourceWantsFromAFrameOn() {
        let core = makeCore()
        let board = MarkBoard(core: core)
        board.mark(1_000..<2_000, source: .readAhead)
        board.mark(9_000..<9_500, source: .readAhead)
        board.mark(9_200..<9_800, source: .script)
        board.clear(source: .readAhead, from: 1_500)
        #expect(board.ranges(of: .readAhead) == [1_000..<1_500])
        #expect(board.isMarked(9_300), "the script source still wants it")
        #expect(!board.isMarked(9_100))
    }
}

@Suite struct CutoffTrackerTests {
    private let filter = ProfanityFilter(categories: Set(ProfanityCategory.builtIn))

    private func window(cut: Double, _ words: [(String, Double, Double)]) -> CutoffTracker.Window {
        CutoffTracker.Window(start: max(0, cut - 2.0), cut: cut, atStreamStart: cut <= 2.0,
                             words: words.map { TimedWord(text: $0.0, start: $0.1, end: $0.2) })
    }

    private func ingest(_ tracker: inout CutoffTracker, _ window: CutoffTracker.Window, played: Double) -> CutoffTracker.Decision {
        tracker.ingest(window, filter: filter, padBefore: 0.06, padAfter: 0.08, played: played)
    }

    @Test func aWordStillBeingSaidIsMarkedPastTheCut() {
        var tracker = CutoffTracker()
        let decision = ingest(&tracker, window(cut: 5.30, [("what", 4.6, 4.8), ("the", 4.8, 4.95), ("fuck", 5.05, 5.30)]), played: 5.05)
        #expect(decision.ranges.count == 1)
        let range = decision.ranges[0]
        #expect(abs(range.lowerBound - 4.99) < 1e-9)
        // Held open one hop plus the extra hold, plus the pad.
        #expect(abs(range.upperBound - (5.30 + tracker.tuning.hold + 0.08)) < 1e-9)
        #expect(abs(tracker.tuning.hold - 0.20) < 1e-9)
        #expect(decision.confirmed.isEmpty, "not reported until it has been heard in full")
        #expect(tracker.hasOpenTail)
        #expect(abs(decision.zone.lowerBound - (5.30 - 1.1)) < 1e-9)
    }

    @Test func aFinishedWordIsConfirmedOnceWithItsLeak() {
        var tracker = CutoffTracker()
        // First heard as the tail, with 20 ms of the padded start already played.
        _ = ingest(&tracker, window(cut: 5.30, [("the", 4.8, 4.95), ("fuck", 5.05, 5.30)]), played: 5.01)
        let second = ingest(&tracker, window(cut: 5.42, [("the", 4.8, 4.95), ("fuck", 5.05, 5.33), ("is", 5.36, 5.42)]), played: 5.13)
        #expect(second.confirmed.count == 1)
        let hit = second.confirmed[0]
        #expect(hit.text == "fuck")
        #expect(abs(hit.missed - 0.02) < 1e-9)
        #expect(abs(hit.lead - (4.99 - 5.01)) < 1e-9)
        #expect(abs(hit.range.upperBound - (5.33 + 0.08)) < 1e-9, "the end follows the newest pass")
        #expect(!tracker.hasOpenTail)
        let third = ingest(&tracker, window(cut: 5.50, [("the", 4.8, 4.95), ("fuck", 5.05, 5.33), ("is", 5.36, 5.48)]), played: 5.2)
        #expect(third.confirmed.isEmpty, "one event per word")
        #expect(third.ranges.count == 1)
    }

    @Test func aMarkIsTakenBackWhenTheWordTurnsOutInnocent() {
        var tracker = CutoffTracker()
        let first = ingest(&tracker, window(cut: 3.20, [("we", 2.5, 2.6), ("read", 2.6, 2.9), ("Dick", 3.0, 3.20)]), played: 2.95)
        #expect(first.ranges.count == 1)
        let second = ingest(&tracker, window(cut: 3.32, [("we", 2.5, 2.6), ("read", 2.6, 2.9), ("Dickens", 3.0, 3.32)]), played: 3.07)
        #expect(second.ranges.isEmpty)
        #expect(second.confirmed.isEmpty)
        #expect(second.zone.contains(3.1), "the stretch is re-decided, so the board releases the old mark")
        #expect(!tracker.hasOpenTail)
    }

    @Test func atTheShortestDelaysPassesRunBackToBack() {
        let short = CutoffTracker.Tuning.suited(to: 0.2)
        #expect(short.hop < 0.045, "the next pass starts when the last one ends")
        #expect(short.window == 1.5)
        #expect(short.goodLeft < short.window - 0.3, "a pass still decides the newest stretch")
        #expect(CutoffTracker.Tuning.suited(to: 0.5) == CutoffTracker.Tuning())
    }

    @Test func aWordTakenBackAndHeardAgainIsReportedOnce() {
        var tracker = CutoffTracker()
        let said: [(String, Double, Double)] = [("your", 15.3, 15.6), ("ass", 15.7, 16.0), ("back", 16.1, 16.4)]
        let first = ingest(&tracker, window(cut: 16.5, said), played: 16.1)
        #expect(first.confirmed.count == 1)
        // The next pass mishears it, the one after hears it again.
        let second = ingest(&tracker, window(cut: 16.6, [("your", 15.3, 15.6), ("as", 15.7, 16.0), ("back", 16.1, 16.4)]), played: 16.2)
        #expect(second.ranges.isEmpty)
        let third = ingest(&tracker, window(cut: 16.7, said), played: 16.3)
        #expect(third.ranges.count == 1, "it is marked again")
        #expect(third.confirmed.isEmpty, "but not counted again")
    }

    @Test func aLaterPassCannotMoveTheStartLater() {
        var tracker = CutoffTracker()
        _ = ingest(&tracker, window(cut: 5.30, [("the", 4.8, 4.95), ("fuck", 5.05, 5.30)]), played: 4.9)
        let second = ingest(&tracker, window(cut: 5.42, [("the", 4.8, 5.0), ("fuck", 5.12, 5.33), ("is", 5.36, 5.42)]), played: 5.0)
        #expect(abs(second.ranges[0].lowerBound - (5.12 - 0.06)) < 1e-9, "this pass alone would start it here")
        #expect(abs(second.confirmed[0].range.lowerBound - (5.05 - 0.06)) < 1e-9, "but the earliest start wins")
    }

    @Test func wordsWithoutLeftContextAreIgnoredExceptAtTheStreamStart() {
        var tracker = CutoffTracker()
        let early = CutoffTracker.Window(start: 10.0, cut: 12.0, atStreamStart: false,
                                         words: [TimedWord(text: "shit", start: 10.1, end: 10.4),
                                                 TimedWord(text: "happens", start: 10.5, end: 11.0)])
        #expect(ingest(&tracker, early, played: 11.7).ranges.isEmpty)
        var fresh = CutoffTracker()
        let atStart = CutoffTracker.Window(start: 0, cut: 0.6, atStreamStart: true,
                                           words: [TimedWord(text: "shit", start: 0.1, end: 0.4)])
        let decision = ingest(&fresh, atStart, played: 0.3)
        #expect(decision.ranges.count == 1)
        #expect(decision.zone.lowerBound == 0)
    }

    @Test func aPhraseAndTheWordInsideItAreOneBleep() {
        var tracker = CutoffTracker()
        let decision = ingest(&tracker, window(cut: 8.0, [("that", 6.1, 6.4), ("son", 6.5, 6.7), ("of", 6.7, 6.8), ("a", 6.8, 6.85), ("bitch", 6.9, 7.2), ("lied", 7.3, 7.7)]), played: 7.7)
        #expect(decision.ranges.count == 1)
        #expect(decision.confirmed.count == 1)
    }

    @Test func policyFollowsTheDelay() {
        #expect(SpeechWindowDetector.Policy.suited(to: 0.25) == .cutoff)
        #expect(SpeechWindowDetector.Policy.suited(to: 0.75) == .cutoff)
        #expect(SpeechWindowDetector.Policy.suited(to: 2.0) == .settled)
    }
}
