import Foundation

/// Works out what is playing and fetches text for it: captions for a YouTube
/// video open in a browser, lyrics for the song in Music or Spotify.
///
/// It reads the address of video tabs from the browser that is making sound
/// (macOS asks the user once per browser) and asks Music or Spotify for the
/// current track. Nothing here listens to audio.
public actor WhatsPlaying {
    public struct Result: Sendable, Equatable {
        public var scripts: [Script] = []
        /// Apps the user hasn't let ToneDown ask (by bundle ID).
        public var notAllowed: [String] = []
    }

    private static let log = Log("lookup")
    static let musicApps = ["com.apple.Music", "com.spotify.client"]
    /// Most video tabs looked up at once.
    static let maxTabs = 3

    private let lookup: CaptionLookup
    private var tabs: [String: (at: ContinuousClock.Instant, tabs: [BrowserTab])] = [:]
    private var tracks: [String: (at: ContinuousClock.Instant, track: Track?)] = [:]
    private var blocked: [String: ContinuousClock.Instant] = [:]
    private var denied = Set<String>()
    /// Addresses to treat as playing, for tests.
    private var forced: [String] = []

    public init(lookup: CaptionLookup = CaptionLookup()) {
        self.lookup = lookup
    }

    public func force(addresses: [String]) { forced = addresses }

    /// Lyrics for a song named some other way (by Shazam).
    public func lyrics(title: String, artist: String) async -> Script? {
        await lookup.lyrics(title: title, artist: artist)
    }

    public struct Track: Sendable, Equatable, Codable {
        public var title: String
        public var artist: String
        public var album: String
        public var duration: Double
    }

    /// Text for whatever the apps with these audio processes are playing.
    public func scripts(playingBundleIDs: [String]) async -> Result {
        var result = Result()
        var pages: [BrowserTab] = forced.map { BrowserTab(url: $0, title: "", active: true) }
        let browsers = Set(playingBundleIDs.compactMap(BrowserTabs.browser(ofAudioProcess:)))
        for browser in browsers.sorted() {
            pages.append(contentsOf: await videoTabs(of: browser))
        }
        // The tab in front is the likeliest; a few others are cheap to follow as well.
        pages.sort { $0.active && !$1.active }
        var seen = Set<String>()
        for page in pages {
            guard seen.count < Self.maxTabs, let id = BrowserTabs.youTubeID(from: page.url), seen.insert(id).inserted,
                  let video = await lookup.youTubeVideo(id: id) else { continue }
            if let script = video.script { result.scripts.append(script) }
            if video.isMusic {
                let song = CaptionLookup.songName(fromVideoTitle: video.title, author: video.author)
                if let lyrics = await lookup.lyrics(title: song.title, artist: song.artist) { result.scripts.append(lyrics) }
            }
        }
        for app in Self.musicApps where playingBundleIDs.contains(where: { $0 == app || $0.hasPrefix(app + ".") }) {
            if let track = await currentTrack(of: app),
               let lyrics = await lookup.lyrics(title: track.title, artist: track.artist, album: track.album, duration: track.duration) {
                result.scripts.append(lyrics)
            }
        }
        result.notAllowed = denied.sorted()
        return result
    }

    private func mayAsk(_ app: String) -> Bool {
        guard let until = blocked[app] else { return true }
        return ContinuousClock.now >= until
    }

    private func note(_ error: any Error, for app: String) {
        if error as? AppleEvents.Failure == .notAllowed {
            // Don't nag: ask again in a minute, in case it was allowed in System Settings.
            denied.insert(app)
            blocked[app] = .now + .seconds(60)
        } else {
            blocked[app] = .now + .seconds(15)
        }
        Self.log.info("Couldn't ask \(app, privacy: .public): \(String(describing: error), privacy: .public)")
    }

    private func videoTabs(of browser: String) async -> [BrowserTab] {
        if let cached = tabs[browser], ContinuousClock.now - cached.at < .seconds(2) { return cached.tabs }
        guard mayAsk(browser) else { return tabs[browser]?.tabs ?? [] }
        do {
            let found = try await BrowserTabs.videoTabs(of: browser)
            denied.remove(browser)
            tabs[browser] = (.now, found)
            return found
        } catch {
            note(error, for: browser)
            return []
        }
    }

    private func currentTrack(of app: String) async -> Track? {
        if let cached = tracks[app], ContinuousClock.now - cached.at < .seconds(3) { return cached.track }
        guard mayAsk(app) else { return tracks[app]?.track }
        do {
            let track = try await Self.track(of: app)
            denied.remove(app)
            tracks[app] = (.now, track)
            return track
        } catch {
            note(error, for: app)
            return nil
        }
    }

    /// The track Music or Spotify is playing, or nil if it isn't playing.
    /// Throws `AppleEvents.Failure.notAllowed` if the user hasn't let
    /// ToneDown ask this app. `timeout` covers the time the user takes to
    /// answer macOS's prompt the first time.
    public static func track(of app: String, timeout: Double = 5) async throws -> Track? {
        let script = """
        (() => {
          const app = Application("\(app)");
          if (!app.running() || app.playerState() !== "playing") return "null";
          const get = (read) => { try { return read(); } catch (e) { return null; } };
          const t = app.currentTrack;
          let title = get(() => t.name()), artist = get(() => t.artist()) || "";
          const album = get(() => t.album()) || "", duration = Number(get(() => t.duration()) || 0) / \(app == "com.spotify.client" ? "1000" : "1");
          if (!title) {
            // Radio and some streams have no current track, only "Artist - Title".
            const stream = get(() => app.currentStreamTitle()) || "";
            const dash = stream.indexOf(" - ");
            if (dash > 0) { artist = stream.slice(0, dash); title = stream.slice(dash + 3); } else { title = stream; }
          }
          if (!title) return "null";
          return JSON.stringify({title: title, artist: artist, album: album, duration: duration});
        })()
        """
        let output = try await AppleEvents.run(javaScript: script, timeout: timeout)
        return output.data(using: .utf8).flatMap { try? JSONDecoder().decode(Track?.self, from: $0) } ?? nil
    }
}
