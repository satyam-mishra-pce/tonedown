import Foundation

/// The files ToneDown leaves in the user's Library, for "Remove ToneDown…".
/// The audio driver, browser host manifests, login item and permissions are
/// handled by their own owners (`SyncDriverInstaller`, `BrowserHostInstaller`,
/// ServiceManagement and tccutil).
public enum RemovalPlan {
    /// Folders and files in `library` (normally ~/Library) that belong to the app
    /// with `bundleID`. Some may not exist.
    public static func userFiles(library: URL, bundleID: String) -> [URL] {
        let relative = [
            // The browser bridge's socket folder (BrowserBridge.socketURL).
            "Application Support/ToneDown",
            "Application Support/\(bundleID)",
            // Sparkle's downloads live in here too.
            "Caches/\(bundleID)",
            "HTTPStorages/\(bundleID)",
            "HTTPStorages/\(bundleID).binarycookies",
            "WebKit/\(bundleID)",
            "Saved Application State/\(bundleID).savedState",
            "Preferences/\(bundleID).plist",
            // The kept log (LogBook).
            "Logs/ToneDown",
        ]
        return relative.map { library.appendingPathComponent($0) }
    }

    /// The command "Remove ToneDown…" runs as root for the parts outside
    /// the user's Library: family setup first (it doesn't touch sound), then
    /// the audio driver, which restarts Core Audio. Nil when neither is there.
    public static func systemCommand(driver: Bool, family: Bool, stopAgentIn uids: [Int]) -> String? {
        var parts: [String] = []
        if family { parts.append(FamilyScripts.remove(stopIn: uids)) }
        if driver { parts.append(SyncDriverInstaller.uninstallCommand) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    public static var userLibrary: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
    }
}
