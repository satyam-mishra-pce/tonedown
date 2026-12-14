import AppKit
import Observation
import ToneDownKit
import Sparkle

/// Automatic updates with Sparkle.
///
/// Runs only when the build has an update feed (SUFeedURL) and a public key
/// (SUPublicEDKey) in its Info.plist. Release builds get the feed from
/// release.conf through scripts/release.sh. Without one, ToneDown hides its
/// update controls and never starts Sparkle.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()
    private static let log = Log("updates")

    /// The update feed in this build's Info.plist, if it has one.
    nonisolated static let feedURL: URL? = {
        guard let text = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              !text.trimmingCharacters(in: .whitespaces).isEmpty,
              let url = URL(string: text), url.scheme == "https" || url.scheme == "http"
        else { return nil }
        return url
    }()

    static var isConfigured: Bool {
        let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        return feedURL != nil && !key.isEmpty
    }

    /// The installed version, e.g. "1.0 (1)".
    static var versionText: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    /// The version for display, or nil when this build has none (a bare
    /// `swift build`).
    static var shortVersion: String? {
        if let previewVersion { return previewVersion }
        guard Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") is String else { return nil }
        return versionText
    }

    /// A version to show in design snapshots.
    static var previewVersion: String?

    /// True once Sparkle is running. The menu and Settings show update controls only then.
    private(set) var isRunning = false
    /// False while a check or an update is already under way.
    private(set) var canCheck = false
    private(set) var checksAutomatically = false

    private var controller: SPUStandardUpdaterController?
    private let delegate = UpdaterDelegate()
    private var observation: NSKeyValueObservation?

    func start() {
        guard controller == nil else { return }
        guard Self.isConfigured else {
            Self.log.notice("No update feed in this build; update checks are off.")
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate,
                                                      userDriverDelegate: delegate)
        controller.startUpdater()
        self.controller = controller
        let updater = controller.updater
        isRunning = true
        checksAutomatically = updater.automaticallyChecksForUpdates
        canCheck = updater.canCheckForUpdates
        observation = updater.observe(\.canCheckForUpdates, options: [.new]) { [weak self] updater, _ in
            let value = updater.canCheckForUpdates
            Task { @MainActor in self?.canCheck = value }
        }
        Self.log.notice("ToneDown \(Self.versionText, privacy: .public) checks \(Self.feedURL?.absoluteString ?? "", privacy: .public) for updates")
        if UpdateTest.reportPath != nil { UpdateTest.start(updater) }
    }

    /// Shows the update controls in design snapshots.
    func previewRunning() {
        isRunning = true
        canCheck = true
        checksAutomatically = true
    }

    func checkForUpdates() {
        guard let controller else { return }
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    func setChecksAutomatically(_ value: Bool) {
        guard let updater = controller?.updater else { return }
        updater.automaticallyChecksForUpdates = value
        checksAutomatically = updater.automaticallyChecksForUpdates
    }
}

/// Sparkle's delegate callbacks. Kept apart from `Updater` because Sparkle
/// calls them from Objective-C on the main thread.
@MainActor
private final class UpdaterDelegate: NSObject, @preconcurrency SPUUpdaterDelegate,
    @preconcurrency SPUStandardUserDriverDelegate {

    private static let log = Log("updates")

    /// Logs a step of an update, and writes it to the update test's report.
    private func note(_ line: String) {
        Self.log.notice("\(line, privacy: .public)")
        UpdateTest.note(line)
    }

    // ToneDown lives in the menu bar, so an update found by a scheduled check
    // would open behind other windows. Bring it forward when Sparkle shows it.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        if handleShowingUpdate, !state.userInitiated {
            NSApp.activate()
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        note("found \(item.displayVersionString) (\(item.versionString)) at \(item.fileURL?.absoluteString ?? "?")")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        note("no update: \(error.localizedDescription)")
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        note("downloaded \(item.versionString)")
    }

    func updater(_ updater: SPUUpdater, didExtractUpdate item: SUAppcastItem) {
        note("extracted \(item.versionString)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        note("installing \(item.versionString)")
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        // Normally the update waits until ToneDown quits. The local update test
        // installs it right away so it can watch the relaunch.
        guard UpdateTest.reportPath != nil else { return false }
        note("ready to install \(item.versionString); installing now and relaunching")
        immediateInstallHandler()
        return true
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        note("relaunching")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        note("aborted: \(error.localizedDescription)")
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        if let error {
            let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            note("cycle finished with error: \(error.localizedDescription)"
                            + (underlying.map { " (\($0.localizedDescription))" } ?? ""))
        } else {
            note("cycle finished")
        }
    }
}

/// Hidden check for scripts/test-update.sh: `--update-test <report file>`
/// starts a background check at launch, installs what it finds right away and
/// writes each step to the report. It works only when the feed is on this Mac
/// (127.0.0.1 or localhost), which release.sh never allows, so a release
/// build ignores it.
enum UpdateTest {
    static let reportPath: String? = {
        let arguments = CommandLine.arguments
        guard let index = arguments.firstIndex(of: "--update-test"), index + 1 < arguments.count,
              let host = Updater.feedURL?.host, host == "127.0.0.1" || host == "localhost"
        else { return nil }
        return arguments[index + 1]
    }()

    @MainActor
    static func start(_ updater: SPUUpdater) {
        note("ToneDown \(Updater.versionText) started from \(Bundle.main.bundlePath), feed \(updater.feedURL?.absoluteString ?? "?")")
        updater.automaticallyChecksForUpdates = true
        updater.automaticallyDownloadsUpdates = true
        updater.checkForUpdatesInBackground()
    }

    static func note(_ line: String) {
        guard let path = reportPath else { return }
        let stamp = Date().formatted(.iso8601.time(includingFractionalSeconds: true))
        let data = Data("\(stamp) \(line)\n".utf8)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: data)
        }
    }
}
