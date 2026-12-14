import Foundation

/// A web page that may be what is playing.
public struct BrowserTab: Sendable, Equatable, Codable {
    public var url: String
    public var title: String
    /// The selected tab of its window, in the frontmost window.
    public var active: Bool

    public init(url: String, title: String, active: Bool) {
        self.url = url
        self.title = title
        self.active = active
    }
}

/// Reads which video pages a browser has open, so ToneDown can fetch their
/// captions. Only addresses of supported video sites are read out of the
/// browser; every other tab stays unseen.
public enum BrowserTabs {
    public enum Family: Sendable { case safari, chromium }

    /// Browsers that answer Apple Events about their tabs. Firefox doesn't.
    public static let families: [String: Family] = [
        "com.apple.Safari": .safari,
        "com.apple.SafariTechnologyPreview": .safari,
        "com.google.Chrome": .chromium,
        "com.google.Chrome.beta": .chromium,
        "com.google.Chrome.canary": .chromium,
        "com.google.chrome.for.testing": .chromium,
        "org.chromium.Chromium": .chromium,
        "com.brave.Browser": .chromium,
        "com.microsoft.edgemac": .chromium,
        "company.thebrowser.Browser": .chromium,
        "com.vivaldi.Vivaldi": .chromium,
        "com.operasoftware.Opera": .chromium,
    ]

    /// The browser an audio process belongs to: its helpers carry the
    /// browser's bundle ID as a prefix ("com.brave.Browser.helper").
    public static func browser(ofAudioProcess bundleID: String) -> String? {
        if families[bundleID] != nil { return bundleID }
        // Safari plays through WebKit's GPU process.
        if bundleID.hasPrefix("com.apple.WebKit") { return "com.apple.Safari" }
        return families.keys.filter { bundleID.hasPrefix($0 + ".") }.max { $0.count < $1.count }
    }

    /// Hosts whose pages ToneDown can fetch captions for.
    static let pattern = #"^https?://((www|m|music)\.)?(youtube\.com/(watch|shorts|live)|youtu\.be/)"#

    static func script(for bundleID: String, family: Family) -> String {
        let titles = family == .safari ? "name" : "title"
        let current = family == .safari ? "currentTab" : "activeTab"
        return """
        (() => {
          const app = Application("\(bundleID)");
          if (!app.running()) return "[]";
          const wanted = new RegExp("\(pattern.replacingOccurrences(of: "\\", with: "\\\\"))");
          const out = [];
          const windows = app.windows();
          for (let i = 0; i < windows.length; i++) {
            let urls = [], titles = [], selected = null;
            try { urls = windows[i].tabs.url(); titles = windows[i].tabs.\(titles)(); } catch (e) { continue; }
            try { selected = windows[i].\(current)().url(); } catch (e) {}
            for (let j = 0; j < urls.length; j++) {
              if (urls[j] && wanted.test(urls[j])) out.push({url: urls[j], title: titles[j] || "", active: i === 0 && urls[j] === selected});
            }
          }
          return JSON.stringify(out);
        })()
        """
    }

    /// Video pages open in a browser. Throws `AppleEvents.Failure.notAllowed`
    /// if the user hasn't let ToneDown ask this browser. `timeout` covers the
    /// time the user takes to answer macOS's prompt the first time.
    public static func videoTabs(of bundleID: String, timeout: Double = 5) async throws -> [BrowserTab] {
        guard let family = families[bundleID] else { return [] }
        let output = try await AppleEvents.run(javaScript: script(for: bundleID, family: family), timeout: timeout)
        guard let data = output.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([BrowserTab].self, from: data)) ?? []
    }

    /// The video ID in a YouTube address.
    public static func youTubeID(from address: String) -> String? {
        guard let components = URLComponents(string: address), let host = components.host?.lowercased() else { return nil }
        var id: String?
        if host == "youtu.be" {
            id = components.path.split(separator: "/").first.map(String.init)
        } else if host.hasSuffix("youtube.com") {
            if components.path == "/watch" {
                id = components.queryItems?.first { $0.name == "v" }?.value
            } else {
                let parts = components.path.split(separator: "/").map(String.init)
                if parts.count >= 2, ["shorts", "live", "embed"].contains(parts[0]) { id = parts[1] }
            }
        }
        guard let id, id.count == 11, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
        return id
    }
}
