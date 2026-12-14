import Foundation

/// Fetches text for what is playing: a YouTube video's captions, a song's lyrics.
///
/// These are the only requests ToneDown makes about what you play, and only
/// when "Look up captions and lyrics" is on. A lookup sends the video's ID
/// to YouTube, or the song's title, artist, album and length to LRCLIB. No
/// audio is sent.
public actor CaptionLookup {
    public struct Video: Sendable {
        public var script: Script?
        public var title: String
        public var author: String
        /// Whether YouTube files the video under Music.
        public var isMusic: Bool
    }

    private static let log = Log("lookup")
    private let session: URLSession
    private var videos: [String: Video] = [:]
    private var lyrics: [String: Script?] = [:]
    private var failures: [String: ContinuousClock.Instant] = [:]

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration)
    }

    // MARK: YouTube

    // YouTube has no public API for another video's captions. Its own apps
    // fetch them from this endpoint; ToneDown asks the way the iOS app does.
    // This is unofficial and can stop working when YouTube changes it.
    private static let playerURL = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!
    private static let clientVersion = "20.10.4"
    private static let userAgent = "com.google.ios.youtube/\(clientVersion) (iPhone16,2; U; CPU iOS 18_3 like Mac OS X)"

    /// Captions and details for a YouTube video. Cached for the session.
    public func youTubeVideo(id: String, language: String = "en") async -> Video? {
        if let known = videos[id] { return known }
        if let failed = failures[id], ContinuousClock.now - failed < .seconds(300) { return nil }
        do {
            var request = URLRequest(url: Self.playerURL)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            let body: [String: Any] = ["videoId": id, "context": ["client": [
                "clientName": "IOS", "clientVersion": Self.clientVersion, "deviceModel": "iPhone16,2", "hl": language,
            ]]]
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, _) = try await session.data(for: request)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.cannotParseResponse) }
            let details = root["videoDetails"] as? [String: Any]
            let title = details?["title"] as? String ?? ""
            let author = details?["author"] as? String ?? ""
            let isMusic = Self.looksLikeSong(title: title, author: author, keywords: details?["keywords"] as? [String] ?? [],
                                             seconds: Double(details?["lengthSeconds"] as? String ?? "") ?? 0)
            let tracks = ((root["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any])?["captionTracks"]
                as? [[String: Any]] ?? []
            var script: Script?
            if let track = Self.pick(tracks, language: language), let base = track["baseUrl"] as? String,
               let url = Self.captionURL(base) {
                var captions = URLRequest(url: url)
                captions.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
                let (payload, _) = try await session.data(for: captions)
                script = Script.youTube(json3: payload, title: title)
            }
            let video = Video(script: script, title: title, author: author, isMusic: isMusic)
            videos[id] = video
            Self.log.info("YouTube \(id, privacy: .title): \(script.map { "\($0.words.count) caption words" } ?? "no captions", privacy: .public)")
            return video
        } catch {
            Self.log.info("YouTube lookup failed for \(id, privacy: .title): \(error.localizedDescription, privacy: .public)")
            failures[id] = .now
            return nil
        }
    }

    /// Whether a video is probably one song: worth asking the lyrics database about.
    /// YouTube's answer doesn't say, so this goes by how music is usually titled.
    static func looksLikeSong(title: String, author: String, keywords: [String], seconds: Double) -> Bool {
        guard seconds > 60, seconds < 600 else { return false }
        let lowered = title.lowercased(), channel = author.lowercased()
        if channel.hasSuffix("vevo") || channel.hasSuffix("- topic") { return true }
        let marked = ["official video", "official music video", "official audio", "lyric video", "lyrics", "(audio)", "visualizer"]
            .contains { lowered.contains($0) }
        let dashed = [" - ", " \u{2013} ", " \u{2014} "].contains { title.contains($0) }
        if dashed, marked { return true }
        // "Artist - Song" on the artist's own channel.
        if dashed, let artist = title.components(separatedBy: " - ").first?.lowercased(), !artist.isEmpty,
           channel.contains(artist) || artist.contains(channel) { return true }
        return marked && keywords.contains { $0.lowercased() == "music" }
    }

    /// The caption track to use: auto-generated ones time every word, so they come first.
    static func pick(_ tracks: [[String: Any]], language: String) -> [String: Any]? {
        let matching = tracks.filter { ($0["languageCode"] as? String ?? "").hasPrefix(language) }
        return matching.first { $0["kind"] as? String == "asr" } ?? matching.first
    }

    /// The track's address with the format set to json3.
    static func captionURL(_ base: String) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        var items = (components.queryItems ?? []).filter { $0.name != "fmt" }
        items.append(URLQueryItem(name: "fmt", value: "json3"))
        components.queryItems = items
        return components.url
    }

    // MARK: Lyrics

    private static let lyricsBase = "https://lrclib.net/api"
    private static let lyricsAgent = "ToneDown/1.0 (macOS; https://github.com/tonedown)"

    /// Timed lyrics for a song from LRCLIB, if it has them. Cached for the session.
    public func lyrics(title: String, artist: String, album: String? = nil, duration: Double? = nil) async -> Script? {
        let key = "\(artist.lowercased())|\(title.lowercased())"
        if let known = lyrics[key] { return known }
        if let failed = failures[key], ContinuousClock.now - failed < .seconds(300) { return nil }
        let name = artist.isEmpty ? title : "\(artist) - \(title)"
        do {
            var found: [String: Any]?
            if !artist.isEmpty {
                var components = URLComponents(string: Self.lyricsBase + "/get")!
                components.queryItems = [URLQueryItem(name: "artist_name", value: artist), URLQueryItem(name: "track_name", value: title)]
                if let album, !album.isEmpty { components.queryItems?.append(URLQueryItem(name: "album_name", value: album)) }
                if let duration, duration > 0 { components.queryItems?.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
                found = try await json(components.url!) as? [String: Any]
            }
            if found == nil || (found?["syncedLyrics"] as? String ?? "").isEmpty {
                // Not under that exact name: search, and take the first entry with timed lyrics.
                var components = URLComponents(string: Self.lyricsBase + "/search")!
                components.queryItems = [URLQueryItem(name: "q", value: "\(artist) \(title)".trimmingCharacters(in: .whitespaces))]
                let results = try await json(components.url!) as? [[String: Any]] ?? []
                found = results.first { !(($0["syncedLyrics"] as? String) ?? "").isEmpty && Self.sameSong($0, title: title, duration: duration) }
            }
            var script: Script?
            if let found {
                if let file = found["lyricsfile"] as? String, found["hasWordSync"] as? Bool == true {
                    script = Script.lyricsFile(file, title: name)
                }
                if script == nil, let synced = found["syncedLyrics"] as? String { script = Script.lrc(synced, title: name) }
            }
            lyrics[key] = .some(script)
            Self.log.info("Lyrics for \(name, privacy: .title): \(script.map { "\($0.words.count) words" } ?? "none", privacy: .public)")
            return script
        } catch {
            Self.log.info("Lyrics lookup failed for \(name, privacy: .title): \(error.localizedDescription, privacy: .public)")
            failures[key] = .now
            return nil
        }
    }

    /// Whether a search result is plausibly the song asked for.
    static func sameSong(_ entry: [String: Any], title: String, duration: Double?) -> Bool {
        let wanted = ProfanityFilter.normalize(title), got = ProfanityFilter.normalize(entry["trackName"] as? String ?? "")
        guard !wanted.isEmpty, got.contains(wanted) || wanted.contains(got), !got.isEmpty else { return false }
        if let duration, duration > 0, let theirs = entry["duration"] as? Double, abs(theirs - duration) > 6 { return false }
        return true
    }

    private func json(_ url: URL) async throws -> Any? {
        var request = URLRequest(url: url)
        request.setValue(Self.lyricsAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        return try JSONSerialization.jsonObject(with: data)
    }

    /// Splits a music video's title into artist and song: "Artist - Song (Official Video)".
    public static func songName(fromVideoTitle title: String, author: String) -> (title: String, artist: String) {
        var text = title
        // Drop "(Official Video)", "[Lyrics]", "| 4K" and the like.
        text = text.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*(official|video|audio|lyric|visuali[sz]er|remaster|explicit|hd|4k|mv)[^\)\]]*[\)\]]"#,
                                         with: "", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"\s*\|.*$"#, with: "", options: .regularExpression)
        for separator in [" - ", " \u{2013} ", " \u{2014} "] {
            if let range = text.range(of: separator) {
                let artist = text[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let song = text[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " \"'\u{201C}\u{201D}"))
                if !artist.isEmpty, !song.isEmpty { return (song, artist) }
            }
        }
        let channel = author.replacingOccurrences(of: #"(VEVO| - Topic|Official)$"#, with: "", options: [.regularExpression, .caseInsensitive])
        return (text.trimmingCharacters(in: .whitespaces), channel.trimmingCharacters(in: .whitespaces))
    }
}
