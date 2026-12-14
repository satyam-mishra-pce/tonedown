import Foundation
import Testing
@testable import ToneDownKit

@Suite struct ProfanityFilterTests {
    let filter = ProfanityFilter(categories: Set(ProfanityCategory.builtIn))

    @Test(arguments: ["fuck", "Fucking", "MOTHERFUCKER!", "clusterfuck", "shit,", "bullshit.", "shitty",
                      "asshole", "Bitches", "bastard", "goddamn", "dickhead", "cunts", "f***", "****"])
    func catchesProfanity(_ word: String) {
        #expect(filter.match(word: word) != nil, "\(word) should be censored")
    }

    @Test(arguments: ["Scunthorpe", "class", "assume", "assessment", "passionate", "bass", "cocktail",
                      "peacock", "Dickens", "hello", "shell", "assistant", "Massachusetts", "shiitake",
                      "Shitake", "cockpit", "Hitchcock", "therapist", "grass", "hellish", "button",
                      "who're", "Who\u{2019}re", "he'll", "He'll,", "she'll", "we'll"])
    func ignoresInnocentWords(_ word: String) {
        #expect(filter.match(word: word) == nil, "\(word) should not be censored")
    }

    @Test func respectsCategories() {
        let defaults = ProfanityFilter()
        #expect(defaults.match(word: "fuck")?.category == .strong)
        #expect(defaults.match(word: "damn") == nil, "mild language is off by default")
        #expect(defaults.match(word: "jesus") == nil, "religious exclamations are off by default")
        let mild = ProfanityFilter(categories: [.mild])
        #expect(mild.match(word: "damn")?.category == .mild)
        #expect(mild.match(word: "fuck") == nil)
    }

    @Test func matchesPhrases() {
        let religious = ProfanityFilter(categories: [.religious])
        let words = ["Oh", "my", "God,", "that", "was", "close"]
        let matches = religious.matches(in: words)
        #expect(matches.contains { $0.words == 0...2 })
        #expect(!matches.contains { $0.words.contains(3) })

        let moderate = ProfanityFilter(categories: [.moderate])
        #expect(moderate.matches(in: ["god", "damn", "it"]).contains { $0.words == 0...1 })
    }

    @Test func customAndAllowedWords() {
        let custom = ProfanityFilter(categories: [.strong], customWords: ["frick*", "heck"], allowedWords: ["shit"])
        #expect(custom.match(word: "fricking")?.category == .custom)
        #expect(custom.match(word: "heck") != nil)
        #expect(custom.match(word: "shit") == nil, "allowed words win")
        #expect(custom.match(word: "fuck") != nil)
    }

    @Test func contractionsKeepTheirSwears() {
        #expect(filter.match(word: "shit's") != nil)
        #expect(filter.match(word: "Fuckin'") != nil)
        #expect(filter.match(word: "hell's")?.category == .mild)
        #expect(ProfanityFilter.normalize("who're") == "who")
        #expect(ProfanityFilter.normalize("he'll") == "he")
    }

    @Test func nestedPhrasesCountOnce() {
        let religious = ProfanityFilter(categories: [.religious])
        let matches = religious.matches(in: ["Oh,", "my", "God,", "really"])
        #expect(matches.count == 1)
        #expect(matches.first?.words == 0...2)
    }

    @Test func normalizesAndMasks() {
        #expect(ProfanityFilter.normalize("Mother-F’ckér!") == "motherfcker")
        #expect(ProfanityFilter.masked("fucking") == "f******")
        #expect(ProfanityFilter.masked("Holy shit!") == "H*** s***!")
    }
}

/// Masking in the live captions. From "Superman": "Bitch you make me hurl"
/// showed "b**** y**" because the bleep's padding covered most of "you".
@Suite struct CaptionMaskTests {
    let rate = 48_000.0
    func frames(_ seconds: Double) -> Int64 { Int64(seconds * rate) }
    func word(_ text: String, _ start: Double, _ end: Double) -> CaptionWord {
        CaptionWord(text: text, range: frames(start)..<frames(end))
    }
    func bleep(_ text: String, _ start: Double, _ end: Double, pad: Double = 0.08) -> CensorEvent {
        CensorEvent(id: UUID(), text: text, category: .moderate, range: frames(start - pad)..<frames(end + pad),
                    leadSeconds: 0.2, missedSeconds: 0, detectionLatency: 0, detectedAt: Date())
    }

    @Test func noWordListEntryCatchesYou() {
        let filter = ProfanityFilter(categories: Set(ProfanityCategory.builtIn))
        for innocent in ["you", "You", "you're", "you'll", "your", "yo", "yeah", "ya", "y'all", "yall"] {
            #expect(filter.match(word: innocent) == nil, "\(innocent)")
        }
    }

    @Test func aShortWordInsideABleepsPaddingStaysUnmasked() {
        let filter = ProfanityFilter()
        // Rapped fast: "you" is 0.12 s long and starts as "bitch" ends.
        let bitch = word("Bitch", 0.0, 0.30), you = word("you", 0.30, 0.42), make = word("make", 0.42, 0.60)
        let events = [bleep("bitch", 0.0, 0.30, pad: 0.08 + 0.12)]
        #expect(you.isCensored(by: events.map(\.range)), "the padding does cover most of it")
        #expect(bitch.isBleeped(by: events, filter: filter))
        #expect(!you.isBleeped(by: events, filter: filter))
        #expect(!make.isBleeped(by: events, filter: filter))
    }

    @Test func wordsKnownAheadAreStillMasked() {
        let filter = ProfanityFilter()
        // Lyrics and read-ahead report the word masked.
        let events = [bleep("b****", 0.0, 0.30)]
        #expect(word("bitch", 0.0, 0.30).isBleeped(by: events, filter: filter))
        #expect(!word("you", 0.30, 0.42).isBleeped(by: events, filter: filter))
    }

    @Test func aBleepedPhraseIsMaskedWordByWord() {
        // "oh my god" is bleeped as one phrase; no single word is on a list.
        let filter = ProfanityFilter(categories: [.religious])
        let heard = [bleep("oh my god", 0.0, 0.6)]
        let ahead = [bleep("o* m* g**", 0.0, 0.6)]
        for events in [heard, ahead] {
            #expect(word("oh", 0.0, 0.15).isBleeped(by: events, filter: filter))
            #expect(word("god", 0.35, 0.6).isBleeped(by: events, filter: filter))
        }
    }

    @Test func aSwearOutsideAnyBleepIsNotMaskedAsBleeped() {
        // The captions show what was bleeped; a missed word isn't hidden as if it were.
        #expect(!word("shit", 2.0, 2.3).isBleeped(by: [bleep("bitch", 0.0, 0.3)], filter: ProfanityFilter()))
    }
}
