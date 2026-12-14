import Foundation
import Testing
@testable import ToneDownKit

@Suite struct ScriptParsingTests {
    @Test func youTubeCaptionsKeepWordTimesAndHiddenSwears() throws {
        let json = """
        {"events":[
          {"tStartMs":1000,"dDurationMs":4000,"segs":[{"utf8":"what"},{"utf8":" the","tOffsetMs":300},{"utf8":" [\\u00a0__\\u00a0]","tOffsetMs":500},{"utf8":" is","tOffsetMs":900}]},
          {"tStartMs":5000,"dDurationMs":100,"aAppend":1,"segs":[{"utf8":"\\n"}]},
          {"tStartMs":5000,"dDurationMs":3000,"segs":[{"utf8":"[Music]"},{"utf8":" going","tOffsetMs":400},{"utf8":" on","tOffsetMs":700}]}
        ]}
        """
        let script = try #require(Script.youTube(json3: Data(json.utf8), title: "Clip"))
        #expect(script.words.map(\.text) == ["what", "the", "", "is", "going", "on"])
        #expect(script.words[2].isMasked)
        #expect(abs(script.words[2].start - 1.5) < 1e-9)
        #expect(abs(script.words[2].end - 1.9) < 1e-9, "a word lasts until the next one starts")
        #expect(script.hasWordTimes)
        let swears = script.swears(filter: ProfanityFilter())
        #expect(swears.count == 1)
        #expect(swears[0].words == 2...2)
        #expect(swears[0].masked == "****")
    }

    @Test func subtitlesShareACuesTimeAcrossItsWords() throws {
        let srt = """
        1
        00:00:01,000 --> 00:00:03,000
        - <i>Holy shit,</i> it works.
        (door slams)

        2
        00:00:04,500 --> 00:00:06,000
        JOHN: Told you.
        """
        let script = try #require(Script.subtitles(srt))
        #expect(script.words.map(\.text) == ["Holy", "shit,", "it", "works.", "Told", "you."])
        #expect(!script.hasWordTimes)
        #expect(script.words[0].start == 1.0)
        #expect(script.words[3].end <= 3.0 + 1e-9)
        #expect(script.words[4].start == 4.5)
        let swears = script.swears(filter: ProfanityFilter())
        #expect(swears.count == 1)
        #expect(swears.first?.words.contains(1) == true, "the second word is the swear")
    }

    @Test func webVTTAndTimestampsParse() throws {
        let vtt = "WEBVTT\n\n00:01.500 --> 00:02.500 align:start\nsome <c.yellow>damn</c> thing\n"
        let script = try #require(Script.subtitles(vtt))
        #expect(script.words.map(\.text) == ["some", "damn", "thing"])
        #expect(Script.timestamp("01:02:03,500") == 3723.5)
        #expect(Script.timestamp("02:03.25") == 123.25)
        #expect(Script.timestamp("nope") == nil)
    }

    @Test func lyricsGetLineTimesFromLRCAndWordTimesFromALyricsFile() throws {
        let lrc = "[00:07.87] I see you driving\n[00:11.42] And I'm like, \"Fuck you\"\n"
        let lines = try #require(Script.lrc(lrc))
        #expect(lines.kind == .lyrics)
        #expect(lines.words.first?.start == 7.87)
        #expect(lines.words.contains { $0.key == "fuck" && $0.start > 11.42 && !$0.exactTime })

        let yaml = """
        version: '1.0'
        metadata:
          title: Song
        lines:
        - text: And I'm like, "Fuck you"
          start_ms: 11230
          end_ms: 14821
          words:
          - text: 'And '
            start_ms: 11230
          - text: 'I''m '
            start_ms: 11390
          - text: 'like, '
            start_ms: 11565
          - text: '"Fuck '
            start_ms: 12100
          - text: you"
            start_ms: 12600
        """
        let words = try #require(Script.lyricsFile(yaml))
        #expect(words.words.map(\.text) == ["And", "I'm", "like,", "\"Fuck", "you\""])
        #expect(words.words[3].key == "fuck")
        #expect(words.hasWordTimes)
        #expect(words.words[3].start == 12.1)
        #expect(abs(words.words[3].end - 12.6) < 1e-9)
    }

    @Test func soundDescriptionsAndMasksAreRecognized() {
        #expect(Script.isMaskToken("[__]"))
        #expect(Script.isMaskToken("****"))
        #expect(!Script.isMaskToken("a"))
        #expect(Script.clean("[Applause] well [ __ ] (laughs) ok").split(separator: " ").map(String.init) == ["well", "[__]", "ok"])
    }
}

@Suite struct ScriptFollowerTests {
    /// A script of words 0.3 s apart starting at `at`, with times for every word.
    private func script(_ text: String, at start: Double = 100, exact: Bool = true) -> Script {
        var words: [ScriptWord] = []
        var time = start
        for token in text.split(separator: " ") {
            let masked = token == "____"
            words.append(ScriptWord(text: masked ? "" : String(token), start: time, end: time + 0.3, exactTime: exact, isMasked: masked))
            time += 0.3
        }
        return Script(kind: .captions, title: "Test", words: words)
    }

    /// Live words 0.3 s apart from `start`, as the recognizer would time them.
    private func heard(_ text: String, from start: Double) -> [TimedWord] {
        var time = start
        return text.split(separator: " ").map { token in
            defer { time += 0.3 }
            return TimedWord(text: String(token), start: time, end: time + 0.28)
        }
    }

    private let filter = ProfanityFilter(categories: Set(ProfanityCategory.builtIn))

    @Test func findsItsPlaceAndPredictsAHiddenSwearByTheClock() throws {
        let text = "so the other day my neighbour parked his enormous truck across my driveway and I said what the ____ is this"
        var follower = ScriptFollower(script: script(text), filter: filter)
        #expect(follower.swears.count == 1)
        // "my" is the fifth word: script time 101.2. Heard at 11.2, live time runs 90 s behind
        // the script's own clock. Heard so far: up to "driveway".
        let live = heard("my neighbour parked his enormous truck across my driveway", from: 11.2)
        let cut = live.last!.end + 0.2
        let decision = follower.ingest(live, start: cut - 2.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        let place = try #require(follower.place)
        #expect(follower.script.words[place.index].key == "driveway")
        #expect(abs(try #require(place.offset) - (-90.0)) < 0.05)
        // The swear is the 19th word: script time 105.4, so live 15.4.
        let mark = try #require(decision.marks.first)
        #expect(mark.range.lowerBound < 15.4 && mark.range.lowerBound > 15.1, "starts a little early: \(mark.range)")
        #expect(mark.range.upperBound > 15.7 && mark.range.upperBound < 16.1)
        #expect(follower.isFollowing(at: cut))
    }

    @Test func theWordBeforeASwearStartsTheBleepWhenThereIsNoClock() throws {
        let text = "honestly I told him that the whole plan was complete bullshit from the start"
        var follower = ScriptFollower(script: script(text, exact: false), filter: filter)
        // Heard up to "complete", which is still being said at the cut.
        var live = heard("I told him that the whole plan was complete", from: 20.0)
        let cut = live.last!.start + 0.2
        live[live.count - 1].end = cut
        let decision = follower.ingest(live, start: cut - 2.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        let mark = try #require(decision.marks.first)
        let completeStart = live.last!.start
        #expect(mark.range.lowerBound > completeStart + 0.15, "after the word before it: \(mark.range)")
        #expect(mark.range.lowerBound < completeStart + 0.45)
        #expect(mark.range.upperBound >= cut + 0.2 - 1e-9, "held open past the cut")
    }

    @Test func heardOnBothSidesTheSwearIsWhatLiesBetween() throws {
        let text = "honestly I told him that the whole plan was complete ____ from the start"
        var follower = ScriptFollower(script: script(text, exact: false), filter: filter)
        // The recognizer never names the swear: there is a hole between "complete" and "from".
        var live = heard("I told him that the whole plan was complete", from: 20.0)
        let holeStart = live.last!.end
        live += heard("from the start", from: holeStart + 0.4)
        let cut = live.last!.end + 0.05
        let decision = follower.ingest(live, start: cut - 4.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        let mark = try #require(decision.marks.first)
        #expect(abs(mark.range.lowerBound - (holeStart - 0.02)) < 1e-9)
        #expect(abs(mark.range.upperBound - (holeStart + 0.4 + 0.02)) < 1e-9)
    }

    @Test func aBleepThatHasBegunKeepsItsStart() throws {
        let text = "so the other day my neighbour parked his enormous truck across my driveway and I said what the ____ is this"
        var follower = ScriptFollower(script: script(text), filter: filter)
        let live = heard("my neighbour parked his enormous truck across my driveway", from: 11.2)
        var cut = live.last!.end + 0.2
        let first = follower.ingest(live, start: cut - 2.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        let early = try #require(first.marks.first).range.lowerBound
        // Later the word before the swear is heard a little later than the clock said, but the bleep is already playing.
        let more = heard("and I said what the", from: 14.02)
        cut = more.last!.end + 0.05
        let second = follower.ingest(more, start: cut - 2.0, cut: cut, played: early + 0.05, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        #expect(try #require(second.marks.first).range.lowerBound == early)
    }

    @Test func aSwearExpectedLaterThanTheMarkCouldReachIsNoMark() {
        // Line-timed text, no clock. Two words before the swear is a long word still being said:
        // by its length the swear starts after anything this pass could mark. Nothing to mark yet, and no crash.
        let text = "you would not believe the extraordinarily bad bullshit they told us afterwards"
        var follower = ScriptFollower(script: script(text, exact: false), filter: filter)
        var live = heard("you would not believe the extraordinarily", from: 30.0)
        let cut = live.last!.start + 0.1
        live[live.count - 1].end = cut
        let decision = follower.ingest(live, start: cut - 2.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        for mark in decision.marks { #expect(mark.range.lowerBound < mark.range.upperBound) }
        // Many passes over odd input never produce an inverted stretch.
        var other = ScriptFollower(script: script(text, exact: true), filter: filter)
        for step in 0..<60 {
            let now = 30.0 + Double(step) * 0.1
            let words = heard("you would not believe the extraordinarily bad", from: 30.0).filter { $0.start < now }
            let result = other.ingest(words, start: now - 2, cut: now, played: now - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
            for mark in result.marks { #expect(mark.range.lowerBound < mark.range.upperBound) }
        }
    }

    @Test func unrelatedSpeechIsNotFollowed() {
        let text = "so the other day my neighbour parked his enormous truck across my driveway and I said what the ____ is this"
        var follower = ScriptFollower(script: script(text), filter: filter)
        let live = heard("welcome back to the evening news with our top story tonight", from: 5)
        let cut = live.last!.end + 0.2
        let decision = follower.ingest(live, start: cut - 3.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        #expect(follower.place == nil)
        #expect(decision.marks.isEmpty)
        #expect(!follower.isFollowing(at: cut))
    }

    @Test func aRepeatedPhraseDoesNotSayWhereWeAre() {
        // The same line twice: hearing it once can't tell which one it is.
        let text = "I said what the ____ is this and she said what the ____ is this"
        var follower = ScriptFollower(script: script(text), filter: filter)
        let live = heard("what the", from: 5)
        let cut = live.last!.end + 0.1
        _ = follower.ingest(live, start: cut - 2.0, cut: cut, played: cut - 0.25, padBefore: 0.06, padAfter: 0.08, hold: 0.2)
        #expect(follower.place == nil)
    }
}
