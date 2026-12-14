import Foundation

/// Installs ToneDown's audio driver (the sync device) into the system's
/// Core Audio plug-in folder. Needs an administrator password once.
public enum SyncDriverInstaller {
    private static let log = Log("sync")

    public static let installedURL = URL(fileURLWithPath: "/Library/Audio/Plug-Ins/HAL/ToneDown.driver")

    /// The driver shipped inside the app bundle, in Contents/PlugIns.
    public static var bundledURL: URL? {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("ToneDown.driver"),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    public static var bundledVersion: String? { bundledURL.flatMap(version(at:)) }
    public static var installedVersion: String? { version(at: installedURL) }

    /// True when the app carries a newer driver than the one installed.
    public static var updateAvailable: Bool {
        guard let bundled = bundledVersion.flatMap(Int.init), let installed = installedVersion.flatMap(Int.init) else {
            return false
        }
        return bundled > installed
    }

    private static func version(at url: URL) -> String? {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return info["CFBundleVersion"] as? String
    }

    public struct InstallError: LocalizedError {
        public let message: String
        public var cancelled = false
        public var errorDescription: String? { message }
    }

    /// Copies the bundled driver into place and restarts Core Audio (sound
    /// stops for a moment). Shows the macOS administrator prompt.
    public static func install() async throws {
        guard let source = bundledURL else {
            throw InstallError(message: "This copy of ToneDown doesn't include its audio driver.")
        }
        // The privileged shell can't read from protected folders such as
        // Desktop, so stage a copy somewhere neutral first.
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("ToneDown-driver-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let staged = staging.appendingPathComponent("ToneDown.driver")
        try FileManager.default.copyItem(at: source, to: staged)

        let destination = installedURL.path
        let command = [
            "rm -rf \(quoted(destination))",
            "cp -R \(quoted(staged.path)) \(quoted(installedURL.deletingLastPathComponent().path))/",
            "chown -R root:wheel \(quoted(destination))",
            "killall coreaudiod",
        ].joined(separator: " && ")
        try await runPrivileged(command, prompt: "ToneDown wants to install its audio driver so video stays in sync.",
                                action: "Installation")

        // coreaudiod restarts on its own; wait for it to load the driver.
        for _ in 0..<100 {
            if SyncOutput.isInstalled { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        throw InstallError(message: "The driver was copied, but Core Audio didn't load it. Restart the Mac and try again.")
    }

    /// Removes the driver and restarts Core Audio.
    public static func uninstall() async throws {
        try await runPrivileged(uninstallCommand, prompt: "ToneDown wants to remove its audio driver.", action: "Removal")
    }

    /// The shell command `uninstall` runs as root, for callers that combine it
    /// with other privileged steps behind one password prompt.
    public static var uninstallCommand: String {
        "rm -rf \(quoted(installedURL.path)) && killall coreaudiod"
    }

    private static func quoted(_ path: String) -> String { PrivilegedShell.quoted(path) }

    /// Whether an error from `install` or `uninstall` means the user cancelled the password prompt.
    public static func isCancellation(_ error: Error) -> Bool {
        (error as? InstallError)?.cancelled == true || PrivilegedShell.isCancellation(error)
    }

    private static func runPrivileged(_ command: String, prompt: String, action: String) async throws {
        try await PrivilegedShell.run(command, prompt: prompt, action: action)
        log.info("Privileged command finished: \(command, privacy: .public)")
    }
}
