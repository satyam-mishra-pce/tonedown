import Foundation
import ToneDownKit

// tonedown-cli lookup <YouTube address or ID> [--out captions.json]
//     Fetches what ToneDown would fetch for a video: its captions, and lyrics if it is a song.
// tonedown-cli tabs <browser bundle ID>
//     Lists the video tabs a browser reports (macOS asks for permission the first time).

@MainActor
func lookupCommand(_ options: Options) async {
    guard let target = options.positional.first else { fail("usage: tonedown-cli lookup <YouTube address or ID>") }
    let id = BrowserTabs.youTubeID(from: target) ?? target
    let lookup = CaptionLookup()
    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    let filter = settings.filter
    guard let video = await lookup.youTubeVideo(id: id) else { fail("Nothing came back for \(id)") }
    print("\(video.title) by \(video.author)\(video.isMusic ? " (music)" : "")")
    if let script = video.script {
        let swears = script.swears(filter: filter)
        let masked = swears.filter { $0.masked == "****" }.count
        print(String(format: "  captions: %d words, %@, %d swears (%d hidden as [ __ ]), first at %.1f s",
                     script.words.count, script.hasWordTimes ? "timed per word" : "timed per line", swears.count, masked,
                     swears.first.map { script.words[$0.words.lowerBound].start } ?? -1))
    } else {
        print("  no captions")
    }
    if video.isMusic {
        let song = CaptionLookup.songName(fromVideoTitle: video.title, author: video.author)
        if let lyrics = await lookup.lyrics(title: song.title, artist: song.artist) {
            print(String(format: "  lyrics for \"%@\" by %@: %d words, %@, %d swears", song.title, song.artist, lyrics.words.count,
                         lyrics.hasWordTimes ? "timed per word" : "timed per line", lyrics.swears(filter: filter).count))
        } else {
            print("  no lyrics found for \"\(song.title)\" by \(song.artist)")
        }
    }
}

@MainActor
func tabsCommand(_ options: Options) async {
    guard let browser = options.positional.first else { fail("usage: tonedown-cli tabs <browser bundle ID>") }
    do {
        let tabs = try await BrowserTabs.videoTabs(of: browser)
        if tabs.isEmpty { print("No video tabs.") }
        for tab in tabs { print("\(tab.active ? "*" : " ") \(tab.url)  \(tab.title)") }
    } catch {
        fail("Couldn't ask \(browser): \(error)")
    }
}
