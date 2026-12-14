import Foundation

/// Registers ToneDown's native messaging host with Chromium-based browsers, so
/// the ToneDown extension can reach the app. Each browser reads host manifests
/// from its own `NativeMessagingHosts` folder.
public enum BrowserHostInstaller {
    public static let hostName = "dev.tonedown.bridge"
    /// The extension's ID, fixed by the public key in its manifest.
    public static let extensionID = "abcdacdkaplfnmmmibmoedljgpklcipd"

    public struct Browser: Sendable, Identifiable, Equatable {
        public var name: String
        /// The browser's support folder (holds `NativeMessagingHosts`).
        public var folder: URL
        public var isRegistered: Bool
        public var id: String { folder.path }
    }

    static let known: [(name: String, path: String)] = [
        ("Google Chrome", "Google/Chrome"),
        ("Chrome Beta", "Google/Chrome Beta"),
        ("Chrome Canary", "Google/Chrome Canary"),
        ("Chromium", "Chromium"),
        ("Brave", "BraveSoftware/Brave-Browser"),
        ("Microsoft Edge", "Microsoft Edge"),
        ("Arc", "Arc/User Data"),
        ("Vivaldi", "Vivaldi"),
    ]

    static var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// Browsers that have a profile folder on this Mac.
    public static func browsers() -> [Browser] {
        known.compactMap { entry in
            let folder = support.appendingPathComponent(entry.path, isDirectory: true)
            guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
            return Browser(name: entry.name, folder: folder, isRegistered: FileManager.default.fileExists(
                atPath: manifestURL(in: folder).path))
        }
    }

    static func manifestURL(in folder: URL) -> URL {
        folder.appendingPathComponent("NativeMessagingHosts", isDirectory: true).appendingPathComponent("\(hostName).json")
    }

    /// The host executable next to the running app's binary.
    public static var bundledHost: URL? {
        guard let executable = Bundle.main.executableURL else { return nil }
        let host = executable.deletingLastPathComponent().appendingPathComponent("tonedown-bridge")
        return FileManager.default.isExecutableFile(atPath: host.path) ? host : nil
    }

    /// Writes the host manifest for every browser found. Returns the browsers registered.
    @discardableResult
    public static func registerAll(host: URL) throws -> [Browser] {
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "ToneDown bleeps swearing in web video before it plays",
            "path": host.path,
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(extensionID)/"],
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        var registered: [Browser] = []
        for var browser in browsers() {
            let url = manifestURL(in: browser.folder)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            browser.isRegistered = true
            registered.append(browser)
        }
        return registered
    }

    /// Host manifests ToneDown has written, in every browser found.
    public static func registeredManifests() -> [URL] {
        browsers().filter(\.isRegistered).map { manifestURL(in: $0.folder) }
    }

    /// Deletes ToneDown's host manifest from every browser. Returns the ones it
    /// couldn't delete.
    @discardableResult
    public static func unregisterAll() -> [URL] {
        registeredManifests().filter { (try? FileManager.default.removeItem(at: $0)) == nil }
    }
}
