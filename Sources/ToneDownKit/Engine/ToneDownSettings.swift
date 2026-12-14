import Foundation

/// User preferences. Persisted as JSON in UserDefaults by the app.
public struct ToneDownSettings: Codable, Equatable, Sendable {
    /// Who picks the delay.
    public enum Timing: String, Codable, Sendable, CaseIterable {
        /// ToneDown runs a fixed short delay and picks the best way to find
        /// each word: audio it read ahead, text it knows ahead, or live listening.
        case automatic
        /// The delay in `delaySeconds`, set by hand.
        case manual
    }

    public var mode: CensorMode = .beep
    public var timing: Timing = .automatic
    /// The delay when `timing` is manual: how far playback trails the live
    /// audio. More delay = more time to catch words. With `syncPicture` players
    /// hold the picture back by the same amount; without it, sound trails the
    /// picture by this much.
    public var delaySeconds: Double = 2.0
    /// Listen to local video and audio files ahead of the player (on this Mac only).
    public var readAheadFiles: Bool = true
    /// Fetch captions and lyrics for what's playing. Sends the video's address
    /// or the song's title to the service that has them.
    public var lookUpOnline: Bool = false
    /// Recognize songs with Shazam. Sends an audio fingerprint to Apple.
    public var identifyMusic: Bool = false
    /// Serve ToneDown's experimental browser extension, which hears web video
    /// ahead inside the page. Off unless someone has installed the extension by hand.
    public var browserExtension: Bool = false
    /// Report the delay to apps through ToneDown's sync device so video players
    /// delay the picture to match (needs the ToneDown audio driver).
    public var syncPicture: Bool = true
    public var beepFrequency: Double = 1000
    /// Beep loudness, 0...1 (linear peak amplitude).
    public var beepVolume: Double = 0.25
    public var categories: Set<ProfanityCategory> = ProfanityCategory.defaultEnabled
    public var customWords: [String] = []
    public var allowedWords: [String] = []
    /// Apps whose audio bypasses ToneDown (no delay, no filtering).
    public var excludedBundleIDs: [String] = ToneDownSettings.defaultExclusions

    /// Calls and assistive speech should never be delayed.
    public static let defaultExclusions = [
        "us.zoom.xos", "com.apple.FaceTime", "com.apple.avconferenced", "com.microsoft.teams2",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "Cisco-Systems.Spark", "com.apple.VoiceOver",
    ]
    public var detector = DetectorConfiguration()
    public var showCaptions: Bool = true
    /// Keep ToneDown's own log in ~/Library/Logs/ToneDown, for problem reports.
    public var keepLog: Bool = false
    /// Put the words ToneDown heard and the names of what was playing in its
    /// logs. Without this they are masked (`f***`) or left out.
    public var logWordsAndTitles: Bool = false

    public static let delayRange: ClosedRange<Double> = 0.2...6.0
    /// The delay in automatic timing, whatever ToneDown knows about what is
    /// playing. Short enough that play, pause and seek feel immediate and
    /// that sound stays close to the picture even without the audio driver.
    /// The cost: listening live, the start of a fast swear can play before
    /// its bleep (see RESEARCH.md).
    public static let automaticDelay = 0.2

    public init() {}

    /// The delay in force.
    public var effectiveDelay: Double {
        timing == .automatic ? Self.automaticDelay : delaySeconds
    }

    public var filter: ProfanityFilter {
        ProfanityFilter(categories: categories, customWords: customWords, allowedWords: allowedWords)
    }

    // Tolerate settings saved by older/newer builds.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = ToneDownSettings()
        mode = (try? container.decode(CensorMode.self, forKey: .mode)) ?? defaults.mode
        timing = (try? container.decode(Timing.self, forKey: .timing)) ?? defaults.timing
        readAheadFiles = (try? container.decode(Bool.self, forKey: .readAheadFiles)) ?? defaults.readAheadFiles
        lookUpOnline = (try? container.decode(Bool.self, forKey: .lookUpOnline)) ?? defaults.lookUpOnline
        identifyMusic = (try? container.decode(Bool.self, forKey: .identifyMusic)) ?? defaults.identifyMusic
        browserExtension = (try? container.decode(Bool.self, forKey: .browserExtension)) ?? defaults.browserExtension
        delaySeconds = (try? container.decode(Double.self, forKey: .delaySeconds)) ?? defaults.delaySeconds
        syncPicture = (try? container.decode(Bool.self, forKey: .syncPicture)) ?? defaults.syncPicture
        beepFrequency = (try? container.decode(Double.self, forKey: .beepFrequency)) ?? defaults.beepFrequency
        beepVolume = (try? container.decode(Double.self, forKey: .beepVolume)) ?? defaults.beepVolume
        categories = (try? container.decode(Set<ProfanityCategory>.self, forKey: .categories)) ?? defaults.categories
        customWords = (try? container.decode([String].self, forKey: .customWords)) ?? defaults.customWords
        allowedWords = (try? container.decode([String].self, forKey: .allowedWords)) ?? defaults.allowedWords
        excludedBundleIDs = (try? container.decode([String].self, forKey: .excludedBundleIDs)) ?? defaults.excludedBundleIDs
        detector = (try? container.decode(DetectorConfiguration.self, forKey: .detector)) ?? defaults.detector
        showCaptions = (try? container.decode(Bool.self, forKey: .showCaptions)) ?? defaults.showCaptions
        keepLog = (try? container.decode(Bool.self, forKey: .keepLog)) ?? defaults.keepLog
        logWordsAndTitles = (try? container.decode(Bool.self, forKey: .logWordsAndTitles)) ?? defaults.logWordsAndTitles
        delaySeconds = min(max(delaySeconds, Self.delayRange.lowerBound), Self.delayRange.upperBound)
    }
}
