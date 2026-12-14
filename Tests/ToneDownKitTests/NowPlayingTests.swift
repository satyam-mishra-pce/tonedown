import Foundation
import Testing
@testable import ToneDownKit

@Suite struct BrowserTabsTests {
    @Test func readsTheVideoIDOutOfYouTubeAddresses() {
        #expect(BrowserTabs.youTubeID(from: "https://www.youtube.com/watch?v=TJ_A-JsUMbw&t=42s") == "TJ_A-JsUMbw")
        #expect(BrowserTabs.youTubeID(from: "https://youtu.be/TJ_A-JsUMbw?si=abc") == "TJ_A-JsUMbw")
        #expect(BrowserTabs.youTubeID(from: "https://music.youtube.com/watch?v=pc0mxOXbWIU&list=RD") == "pc0mxOXbWIU")
        #expect(BrowserTabs.youTubeID(from: "https://www.youtube.com/shorts/abcdefghijk") == "abcdefghijk")
        #expect(BrowserTabs.youTubeID(from: "https://www.youtube.com/feed/subscriptions") == nil)
        #expect(BrowserTabs.youTubeID(from: "https://example.com/watch?v=TJ_A-JsUMbw") == nil)
        #expect(BrowserTabs.youTubeID(from: "https://www.youtube.com/watch?v=short") == nil)
    }

    @Test func mapsABrowsersAudioHelperBackToTheBrowser() {
        #expect(BrowserTabs.browser(ofAudioProcess: "com.brave.Browser.helper") == "com.brave.Browser")
        #expect(BrowserTabs.browser(ofAudioProcess: "com.google.Chrome.helper") == "com.google.Chrome")
        #expect(BrowserTabs.browser(ofAudioProcess: "com.google.Chrome.canary.helper") == "com.google.Chrome.canary")
        #expect(BrowserTabs.browser(ofAudioProcess: "com.apple.WebKit.GPU") == "com.apple.Safari")
        #expect(BrowserTabs.browser(ofAudioProcess: "com.apple.Safari") == "com.apple.Safari")
        #expect(BrowserTabs.browser(ofAudioProcess: "org.mozilla.firefox") == nil, "Firefox doesn't answer Apple Events about tabs")
        #expect(BrowserTabs.browser(ofAudioProcess: "com.apple.QuickTimePlayerX") == nil)
    }

    @Test func theScriptOnlyHandsOverVideoPages() {
        // The filter runs inside the browser: other addresses never reach ToneDown.
        let script = BrowserTabs.script(for: "com.apple.Safari", family: .safari)
        #expect(script.contains("wanted.test"))
        #expect(script.contains("currentTab"))
        #expect(BrowserTabs.script(for: "com.brave.Browser", family: .chromium).contains("activeTab"))
        let pattern = try! NSRegularExpression(pattern: BrowserTabs.pattern)
        func matches(_ text: String) -> Bool { pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
        #expect(matches("https://www.youtube.com/watch?v=abc"))
        #expect(matches("https://youtu.be/abc"))
        #expect(!matches("https://mail.example.com/inbox"))
        #expect(!matches("https://www.youtube.com/feed/history"))
    }
}

@Suite struct CaptionLookupTests {
    @Test func splitsAMusicVideosTitleIntoArtistAndSong() {
        var song = CaptionLookup.songName(fromVideoTitle: "CeeLo Green - FUCK YOU (Official Video)", author: "CeeLo Green")
        #expect(song.artist == "CeeLo Green")
        #expect(song.title == "FUCK YOU")
        song = CaptionLookup.songName(fromVideoTitle: "Olivia Rodrigo - drivers license [Official Lyric Video] | 4K", author: "OliviaRodrigoVEVO")
        #expect(song.artist == "Olivia Rodrigo")
        #expect(song.title == "drivers license")
        song = CaptionLookup.songName(fromVideoTitle: "drivers license", author: "Olivia Rodrigo - Topic")
        #expect(song.artist == "Olivia Rodrigo")
        #expect(song.title == "drivers license")
    }

    @Test func tellsSongsFromOtherVideos() {
        #expect(CaptionLookup.looksLikeSong(title: "CeeLo Green - FUCK YOU (Official Video)", author: "CeeLo Green", keywords: [], seconds: 234))
        #expect(CaptionLookup.looksLikeSong(title: "drivers license", author: "Olivia Rodrigo - Topic", keywords: [], seconds: 242))
        #expect(!CaptionLookup.looksLikeSong(title: "Bill Burr vs. The NY Post | Monday Morning Podcast", author: "Bill Burr Clips",
                                             keywords: ["comedy"], seconds: 247))
        #expect(!CaptionLookup.looksLikeSong(title: "Artist - Two Hour Concert (Official Video)", author: "Artist", keywords: [], seconds: 7200),
                "too long to be one song")
    }

    @Test func picksTheTrackThatTimesEveryWordAndAsksForJSON() throws {
        let tracks: [[String: Any]] = [
            ["languageCode": "en", "baseUrl": "https://example.com/t?lang=en&fmt=srv3"],
            ["languageCode": "en", "kind": "asr", "baseUrl": "https://example.com/t?lang=en&kind=asr&fmt=srv3"],
            ["languageCode": "de", "kind": "asr", "baseUrl": "https://example.com/t?lang=de"],
        ]
        let picked = try #require(CaptionLookup.pick(tracks, language: "en"))
        #expect(picked["kind"] as? String == "asr")
        let url = try #require(CaptionLookup.captionURL(picked["baseUrl"] as! String))
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(items.filter { $0.name == "fmt" }.map(\.value) == ["json3"], "the format is replaced, not added twice")
        #expect(CaptionLookup.pick(tracks, language: "fr") == nil)
    }

    @Test func aSearchResultMustBeTheSameSong() {
        let entry: [String: Any] = ["trackName": "Fuck You", "duration": 223.0]
        #expect(CaptionLookup.sameSong(entry, title: "FUCK YOU", duration: nil))
        #expect(CaptionLookup.sameSong(entry, title: "Fuck You", duration: 225))
        #expect(!CaptionLookup.sameSong(entry, title: "Fuck You", duration: 300))
        #expect(!CaptionLookup.sameSong(entry, title: "Forget You", duration: nil))
    }
}
