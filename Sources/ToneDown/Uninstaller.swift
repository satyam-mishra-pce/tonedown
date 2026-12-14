import AppKit
import ServiceManagement
import ToneDownKit

/// "Remove ToneDown…" in Settings > Advanced: takes off everything ToneDown
/// put on this Mac, moves the app to the Bin and quits.
///
/// The system-wide parts go first because they are the only step that needs
/// a password: the audio driver, and family setup's launch agent, policy and
/// records. If the user cancels that prompt, or it fails, ToneDown stops
/// there and changes nothing else, so it never half-removes itself.
///
/// In a locked account the button is disabled until a parent unlocks
/// ToneDown. The system-wide step then shows macOS's administrator prompt
/// like everywhere else; ToneDown never has the password.
@MainActor
enum Uninstaller {
    private static let log = Log("uninstall")
    private static var running = false

    static func run(model: AppModel) async {
        guard !running else { return }
        let family = FamilyModel.shared
        if family.isEnforcing {
            family.blocked("remove ToneDown")
            return
        }
        running = true
        defer { running = false }
        let driver = FileManager.default.fileExists(atPath: SyncDriverInstaller.installedURL.path)
        let familySetUp = FileManager.default.fileExists(atPath: FamilyPaths.supportFolder.path)
            || FileManager.default.fileExists(atPath: FamilyPaths.agent.path)
        // Where ToneDown really is: a translocated copy's original, or the
        // mounted disk image, which can't be changed.
        let location = AppLocation.of(Bundle.main.bundleURL)
        log.notice("Running from \(Bundle.main.bundleURL.path, privacy: .public); the app is at \(location.url.path, privacy: .public)")
        guard confirm(familySetUp: familySetUp, location: location) else { return }

        let bundleID = Bundle.main.bundleIdentifier ?? "dev.tonedown.ToneDown"
        var problems: [String] = []
        // What went, for the last alert.
        var removed: [String] = []
        let wasFiltering = model.stopForRemoval()

        // 1. System-wide: family setup's files and the audio driver, behind
        // one administrator prompt. Core Audio restarts if the driver goes.
        if let command = RemovalPlan.systemCommand(driver: driver, family: familySetUp,
                                                   stopAgentIn: family.otherLockedUIDs) {
            do {
                try await PrivilegedShell.run(command, prompt: "ToneDown wants to remove itself from this Mac.",
                                              action: "Removal")
                log.notice("Removed the system-wide files (driver: \(driver, privacy: .public), family setup: \(familySetUp, privacy: .public))")
                if driver { removed.append("The audio driver") }
                if familySetUp { removed.append("Family setup") }
                family.reload()
            } catch {
                log.notice("Stopped: the system-wide files weren't removed: \(error.localizedDescription, privacy: .public)")
                await model.resumeAfterCancelledRemoval(filtering: wasFiltering)
                let alert = NSAlert()
                alert.messageText = "ToneDown wasn't removed"
                alert.informativeText = PrivilegedShell.isCancellation(error)
                    ? "Removing ToneDown needs an administrator's password. Nothing was changed."
                    : "ToneDown's system files couldn't be removed, so nothing else was changed either. \(error.localizedDescription)"
                NSApp.activate()
                alert.runModal()
                return
            }
        }

        // 2. The browser extension's native messaging host.
        let manifests = BrowserHostInstaller.registeredManifests()
        let stuck = BrowserHostInstaller.unregisterAll()
        for manifest in stuck { problems.append("The browser helper file \(manifest.path)") }
        if manifests.count > stuck.count { removed.append("The browser helper") }
        log.notice("Browser helper: removed \(manifests.count - stuck.count, privacy: .public) of \(manifests.count, privacy: .public) manifest(s)")

        // 3. The login item.
        let login = SMAppService.mainApp
        if login.status == .enabled || login.status == .requiresApproval {
            do {
                try await login.unregister()
                log.notice("Login item: turned off")
                removed.append("The login item")
            } catch {
                problems.append("The login item (\(error.localizedDescription))")
            }
        } else {
            log.notice("Login item: wasn't on")
        }

        // 4. Permissions: System Audio Recording, Automation and the rest.
        let (reset, output) = run("/usr/bin/tccutil", ["reset", "All", bundleID])
        log.notice("Permissions: \(output, privacy: .public)")
        if reset {
            removed.append("ToneDown's permissions")
        } else {
            problems.append("The permissions in System Settings > Privacy & Security")
        }

        // 5. Speech languages ToneDown asked macOS to keep.
        let released = await SpeechAssets.releaseReservations()
        log.notice("Speech: released \(released, privacy: .public) reserved language(s)")

        // 6. Settings, caches and support files. Settings go last so nothing
        // writes them again before ToneDown quits. `defaults delete` clears
        // cfprefsd's copy but leaves an empty plist behind, which the loop
        // below deletes. (removePersistentDomain had cfprefsd write that empty
        // plist again after ToneDown quit.)
        // Stop keeping a log first, so the lines below don't write it again.
        LogBook.shared.configure(keep: false, includeWords: false)
        let (deleted, deleteOutput) = run("/usr/bin/defaults", ["delete", bundleID])
        log.notice("Settings: defaults delete \(deleted ? "worked" : "failed", privacy: .public) \(deleteOutput, privacy: .public)")
        let preferences = RemovalPlan.userLibrary.appendingPathComponent("Preferences/\(bundleID).plist")
        for _ in 0..<30 where !FileManager.default.fileExists(atPath: preferences.path) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        for url in RemovalPlan.userFiles(library: RemovalPlan.userLibrary, bundleID: bundleID)
        where FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
                log.notice("Deleted \(url.path, privacy: .public)")
            } catch {
                problems.append(url.path)
            }
        }

        if !problems.contains(preferences.path) { removed.append("Your settings and word lists") }

        // 7. The app itself. Not from the disk image: that can't change, and
        // ejecting it is all that's left.
        var appLeft: String?
        switch location {
        case .folder(let app):
            do {
                try await NSWorkspace.shared.recycle([app])
                log.notice("Moved \(app.path, privacy: .public) to the Bin")
                removed.append("The app (moved to the Bin)")
            } catch {
                log.notice("Couldn't move \(app.path, privacy: .public) to the Bin: \(error.localizedDescription, privacy: .public)")
                appLeft = "Drag ToneDown from \(app.deletingLastPathComponent().path) to the Bin yourself. In a standard account, Finder asks for an administrator's password."
            }
        case .diskImage(_, let volume):
            log.notice("Running from the disk image at \(volume.path, privacy: .public); nothing to move to the Bin")
            appLeft = "ToneDown ran from the disk image, so there's no copy to move to the Bin. Eject the \(volume.lastPathComponent) disk image in Finder. You can delete the downloaded file too."
        case .readOnly(let app):
            log.notice("\(app.path, privacy: .public) is on a read-only disk")
            appLeft = "ToneDown is on a disk that can't be changed, so it couldn't move itself to the Bin. Delete it from \(app.deletingLastPathComponent().path) yourself."
        }

        let done = NSAlert()
        let diskImage = if case .diskImage = location { true } else { false }
        done.messageText = problems.isEmpty && (appLeft == nil || diskImage) ? "ToneDown has been removed" : "ToneDown is mostly removed"
        var lines = ["Removed:\n" + removed.map { "• \($0)" }.joined(separator: "\n")]
        if let appLeft { lines.append(appLeft) }
        if !problems.isEmpty {
            lines.append("These are still on your Mac:\n" + problems.map { "• \($0)" }.joined(separator: "\n"))
        }
        lines.append("ToneDown quits now.")
        done.informativeText = lines.joined(separator: "\n\n")
        NSApp.activate()
        done.runModal()
        log.notice("Done; \(problems.count, privacy: .public) item(s) left behind. Quitting")
        // Quit without the usual termination path, which would save settings again.
        exit(0)
    }

    private static func confirm(familySetUp: Bool, location: AppLocation) -> Bool {
        let last = switch location {
        case .folder: "Then ToneDown moves itself to the Bin and quits."
        case .diskImage: "Then ToneDown quits. It's running from the disk image, so eject that afterwards."
        case .readOnly: "Then ToneDown quits. It's on a disk that can't be changed, so delete it yourself afterwards."
        }
        let alert = NSAlert()
        alert.messageText = "Remove ToneDown from this Mac?"
        alert.informativeText = """
            This removes ToneDown's audio driver, its browser helper, your settings and word lists, \
            the login item and the permissions you gave it. \(last)
            \(familySetUp ? "\nFamily setup is turned off for every account, and its notes are deleted. Other accounts keep their own ToneDown settings until someone deletes them.\n" : "")
            Removing the system files asks for an administrator's password. \
            Sound stops for a moment while Core Audio restarts.
            """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Runs a tool and returns whether it succeeded, with what it printed.
    private static func run(_ tool: String, _ arguments: [String]) -> (Bool, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (process.terminationStatus == 0, text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (false, error.localizedDescription)
        }
    }
}
