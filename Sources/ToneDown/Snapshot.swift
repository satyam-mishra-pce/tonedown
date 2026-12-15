import AppKit
import SwiftUI
import ToneDownKit

/// Hidden design-review mode: renders every screen with sample data to PNGs.
///
///     .build/debug/ToneDown --snapshot /tmp/shots
@MainActor
enum Snapshot {
    static var directory: String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--snapshot"), args.count > index + 1 else { return nil }
        return args[index + 1]
    }

    private static var directoryPath = ""

    static func run(model: AppModel, into directory: String) {
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        directoryPath = directory
        // Snapshots always start from the default settings, in a licensed
        // copy. renderLicence shows the other two kinds.
        model.settings = ToneDownSettings()
        LicenceModel.shared.preview(.licensed(StoredLicence(key: "4F2A-9C1E-77B0-YZIb", instanceID: "lki_preview",
                                                            activated: Date())))
        model.loadPreviewData()
        Updater.previewVersion = "1.0 (1)"
        let sample = (captions: model.captions, events: model.events)

        // Menu: running, and each way of knowing the words.
        model.previewSync(.active)
        shot("menu-running") { MenuContentView(model: model) }
        var reading = ReadAhead.Status()
        reading.phase = .following
        reading.title = "Road Trip.mp4"
        reading.scanned = 1
        reading.covered = true
        model.previewMethod(.readingAhead(title: "Road Trip.mp4"), delay: 0.2, readAhead: reading)
        shot("menu-reading-ahead") { MenuContentView(model: model) }
        var scanning = ReadAhead.Status()
        scanning.phase = .reading
        scanning.title = "Road Trip.mp4"
        scanning.scanned = 0.4
        model.previewMethod(.listening, delay: 0.2, readAhead: scanning)
        shot("menu-reading-file") { MenuContentView(model: model) }
        model.previewMethod(.following(title: "Monday Morning Podcast"), delay: 0.2)
        shot("menu-following") { MenuContentView(model: model) }
        model.previewMethod(.listening, delay: 0.2)

        // Menu: nothing heard yet, then video sync problems.
        model.previewWords(captions: [], events: [])
        shot("menu-quiet") { MenuContentView(model: model) }
        model.previewWords(captions: sample.captions, events: sample.events)
        model.previewSync(.unavailable, driverInstalled: false)
        shot("menu-sync-no-driver") { MenuContentView(model: model) }
        model.previewSync(.failed("The driver didn't answer."))
        shot("menu-sync-failed") { MenuContentView(model: model) }
        model.previewSync(.pausedForCall)
        shot("menu-sync-call") { MenuContentView(model: model) }
        model.previewSync(.active)

        // Menu: every state that isn't running.
        model.previewPhase(.off)
        model.previewSync(.off)
        shot("menu-off") { MenuContentView(model: model) }
        model.previewPhase(.needsPermission)
        shot("menu-permission") { MenuContentView(model: model) }
        model.previewPhase(.needsPermission, permission: .denied)
        shot("menu-permission-denied") { MenuContentView(model: model) }
        model.previewPhase(.downloadingModel(0.42))
        shot("menu-download") { MenuContentView(model: model) }
        model.previewPhase(.starting)
        shot("menu-starting") { MenuContentView(model: model) }
        model.previewPhase(.failed("The audio tap couldn't be created (error -10875)."))
        shot("menu-failed") { MenuContentView(model: model) }
        model.previewPhase(.running)
        model.previewSync(.active)

        // Settings, in the window and each tab at full length.
        shot("settings-window") { SettingsView(model: model) }
        shot("settings-general") { SettingsTabPreview(model: model, tab: .general) }
        Updater.shared.previewRunning()
        shot("settings-general-updates") { SettingsTabPreview(model: model, tab: .general, height: 760) }
        shot("settings-detection") { SettingsTabPreview(model: model, tab: .detection) }
        model.previewSync(.off, driverInstalled: false)
        shot("settings-general-no-driver") { SettingsTabPreview(model: model, tab: .general) }
        model.previewSync(.active)
        model.settings.mode = .silence
        shot("settings-general-silence") { SettingsTabPreview(model: model, tab: .general) }
        model.settings.mode = .beep
        shot("settings-words") { SettingsTabPreview(model: model, tab: .words) }
        shot("settings-apps") { SettingsTabPreview(model: model, tab: .apps) }
        shot("settings-advanced") { SettingsTabPreview(model: model, tab: .advanced) }
        model.settings.keepLog = true
        model.settings.timing = .manual
        model.settings.delaySeconds = 1.5
        model.settings.lookUpOnline = true
        shot("settings-advanced-log-on") { SettingsTabPreview(model: model, tab: .advanced) }
        shot("settings-detection-manual") { SettingsTabPreview(model: model, tab: .detection, height: 700) }
        shot("settings-advanced-details") { SettingsTabPreview(model: model, tab: .advancedDetails, height: 900) }
        model.settings = ToneDownSettings()

        // Welcome: first launch, then everything done.
        model.previewPhase(.off)
        model.previewSync(.off, driverInstalled: false)
        shot("welcome") { WelcomeView(model: model) }
        model.previewPhase(.running)
        model.previewSync(.active)
        model.settings.lookUpOnline = true
        shot("welcome-done") { WelcomeView(model: model) }
        model.settings = ToneDownSettings()

        renderFamily(model: model)
        NSApp.terminate(nil)
    }

    /// Family setup: the parent setting up, the child's locked Settings and
    /// menu, the notes after unlocking, unsaved changes, and the lock after
    /// changes were thrown away. (The unlock prompt itself is macOS's.)
    private static func renderFamily(model: AppModel) {
        let family = FamilyModel.shared
        let accounts = [
            MacAccount(name: "sam", fullName: "Sam Rivera", uid: 501, isAdmin: true),
            MacAccount(name: "alex", fullName: "Alex Rivera", uid: 502, isAdmin: false),
            MacAccount(name: "jo", fullName: "Jo Rivera", uid: 503, isAdmin: true),
        ]
        family.preview(policy: nil, locked: false, unlockedBy: nil, accounts: accounts, chosen: ["alex", "jo"])
        shot("family-setup") { SettingsTabPreview(model: model, tab: .family, height: 1000) }

        let policy = FamilyPolicy(accounts: ["alex"], settings: model.settings, expectsDriver: true, changedBy: "sam")
        family.preview(policy: policy, locked: false, unlockedBy: nil, accounts: accounts)
        shot("family-parent-locked") { SettingsTabPreview(model: model, tab: .family, height: 420) }

        family.preview(policy: policy, locked: true, unlockedBy: nil, accounts: accounts)
        shot("settings-locked") { SettingsView(model: model, initialTab: .general) }
        shot("family-locked") { SettingsView(model: model, initialTab: .family) }
        shot("settings-advanced-locked") { SettingsTabPreview(model: model, tab: .advancedLocked) }
        family.preview(policy: policy, locked: true, unlockedBy: nil, accounts: accounts, discarded: true)
        shot("family-discarded") { SettingsView(model: model, initialTab: .family) }

        let now = Date()
        let records: [FamilyRecord] = [
            FamilyRecord(time: now.addingTimeInterval(-86_400 * 2), kind: .unlocked, detail: "sam"),
            FamilyRecord(time: now.addingTimeInterval(-7_200), kind: .blocked, detail: "turn filtering off"),
            FamilyRecord(time: now.addingTimeInterval(-7_100), kind: .preferencesEdited, detail: "filtering on or off"),
            FamilyRecord(time: now.addingTimeInterval(-7_000), kind: .unlockFailed, detail: "alex"),
            FamilyRecord(time: now.addingTimeInterval(-6_900), kind: .quit, detail: "it was killed, force quit or crashed"),
            FamilyRecord(time: now.addingTimeInterval(-3_000), kind: .notRunning, from: now.addingTimeInterval(-5_400),
                         to: now.addingTimeInterval(-3_000), seconds: 2_280),
        ]
        family.preview(policy: policy, locked: true, unlockedBy: "sam", accounts: accounts,
                       records: ["alex": records], seen: 1)
        shot("family-unlocked") { SettingsTabPreview(model: model, tab: .family, height: 1100) }

        var changed = model.settings
        changed.beepVolume = changed.beepVolume == 0.5 ? 0.25 : 0.5
        family.preview(policy: policy, locked: false, unlockedBy: "sam", accounts: accounts, pending: changed)
        shot("family-unsaved") { SettingsTabPreview(model: model, tab: .family, height: 700) }

        family.preview(policy: policy, locked: true, unlockedBy: nil, accounts: accounts,
                       notice: "ToneDown is locked by a parent. A parent can unlock it in Settings.")
        shot("menu-locked") { MenuContentView(model: model) }
        model.previewPhase(.needsPermission)
        family.preview(policy: policy, locked: true, unlockedBy: nil, accounts: accounts)
        shot("menu-ask-parent") { MenuContentView(model: model) }
        family.preview(policy: nil, locked: false, unlockedBy: nil, accounts: accounts)
        model.previewPhase(.running)

        renderLicence(model: model, accounts: accounts, policy: policy, changed: changed)
    }

    /// The three kinds of copy: the official download before and after its
    /// key, and a build from source.
    private static func renderLicence(model: AppModel, accounts: [MacAccount], policy: FamilyPolicy,
                                      changed: ToneDownSettings) {
        let family = FamilyModel.shared
        let licensing = LicenceModel.shared
        let licence = StoredLicence(key: "4F2A-9C1E-77B0-YZIb", instanceID: "lki_preview", activated: Date())
        family.preview(policy: nil, locked: false, unlockedBy: nil, accounts: accounts, chosen: ["alex"])

        // Locked: the official download, no key yet.
        licensing.preview(.locked)
        model.previewPhase(.needsLicence)
        shot("menu-needs-licence") { MenuContentView(model: model) }
        model.previewPhase(.off)
        model.previewSync(.off, driverInstalled: false)
        shot("welcome-needs-licence") { WelcomeView(model: model) }
        model.previewSync(.active)
        model.previewPhase(.running)
        shot("settings-general-needs-licence") { SettingsTabPreview(model: model, tab: .general, height: 820) }
        shot("family-setup-needs-licence") { SettingsTabPreview(model: model, tab: .family, height: 1000) }
        shot("licence-window") { LicenceView(licensing: licensing, key: "") }
        licensing.preview(.locked, error: LicenceAPI.Failure.notFound.message)
        shot("licence-window-error") { LicenceView(licensing: licensing, key: "4F2A-9C1E-77B0-YZIB") }
        licensing.preview(.locked, activating: true)
        shot("licence-window-checking") { LicenceView(licensing: licensing, key: "4F2A-9C1E-77B0-YZIb") }

        // Licensed.
        licensing.preview(.licensed(licence))
        shot("settings-general-licensed") { SettingsTabPreview(model: model, tab: .general, height: 820) }

        // A build from source.
        licensing.preview(.developer)
        shot("settings-general-developer") { SettingsTabPreview(model: model, tab: .general, height: 820) }
        shot("family-setup-developer") { SettingsTabPreview(model: model, tab: .family, height: 1000) }
        family.preview(policy: policy, locked: false, unlockedBy: "sam", accounts: accounts, pending: changed)
        shot("family-unsaved-developer") { SettingsTabPreview(model: model, tab: .family, height: 760) }

        licensing.preview(.licensed(licence))
        family.preview(policy: nil, locked: false, unlockedBy: nil, accounts: accounts)
    }

    /// Renders one screen in light and in dark.
    private static func shot<V: View>(_ name: String, _ make: () -> V) {
        render(make(), size: nil, appearance: .aqua, to: "\(directoryPath)/\(name)-light.png")
        render(make(), size: nil, appearance: .darkAqua, to: "\(directoryPath)/\(name)-dark.png")
    }

    private static func render<V: View>(_ view: V, size: CGSize?, appearance: NSAppearance.Name, to path: String) {
        let host = NSHostingView(rootView: view
            .background(Color(nsColor: .windowBackgroundColor))
            // Drawn as in a key window, the way the popover looks when open.
            .environment(\.controlActiveState, .key))
        host.appearance = NSAppearance(named: appearance)
        let fitting = size ?? host.fittingSize
        let window = KeyLookingWindow(contentRect: CGRect(origin: .zero, size: fitting),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.backgroundColor = .windowBackgroundColor
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: fitting)
        host.layoutSubtreeIfNeeded()
        // Liquid Glass is drawn by the window server, so the window has to
        // be on screen to be captured. It sits behind every other window.
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))
        window.setFrameOrigin(NSScreen.main.map { CGPoint(x: $0.frame.minX, y: $0.frame.minY) } ?? .zero)
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        defer { window.orderOut(nil) }
        if let image = windowImage(window) {
            let rep = NSBitmapImageRep(cgImage: image)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            return
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// The window as the window server draws it. A process may capture its
    /// own windows without the screen recording permission. The function is
    /// deprecated, so it's looked up at run time.
    private static func windowImage(_ window: NSWindow) -> CGImage? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        let optionIncludingWindow: UInt32 = 1 << 3
        let boundsIgnoreFraming: UInt32 = 1 << 0
        let bestResolution: UInt32 = 1 << 3
        return capture(.null, optionIncludingWindow, UInt32(window.windowNumber),
                       boundsIgnoreFraming | bestResolution)?.takeRetainedValue()
    }
}

/// Draws its controls as a key window does, the way the popover and
/// Settings look in use, without taking focus from whatever is in front.
private final class KeyLookingWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isMainWindow: Bool { true }
    override var canBecomeKey: Bool { true }
}

extension AppModel {
    /// Fills the model with a plausible running session for design review.
    func loadPreviewData() {
        let rate = 48_000.0
        func frames(_ s: Double) -> Int64 { Int64(s * rate) }
        let words: [(String, Double, Double)] = [
            ("Honestly,", 0.0, 0.4), ("I", 0.45, 0.5), ("don't", 0.55, 0.75), ("give", 0.8, 0.95), ("a", 1.0, 1.05),
            ("shit", 1.1, 1.35), ("what", 1.4, 1.55), ("he", 1.6, 1.7), ("thinks", 1.75, 2.0), ("about", 2.05, 2.25),
            ("the", 2.3, 2.38), ("budget.", 2.4, 2.8), ("That", 3.2, 3.35), ("bastard", 3.4, 3.8), ("took", 3.85, 4.0),
            ("the", 4.05, 4.12), ("last", 4.15, 4.35), ("biscuit", 4.4, 4.75), ("again.", 4.8, 5.2),
        ]
        previewState(
            phase: .running,
            captions: words.map { CaptionWord(text: $0.0, range: frames($0.1)..<frames($0.2)) },
            events: [
                CensorEvent(id: UUID(), text: "bastard", category: .moderate, range: frames(3.34)..<frames(3.88),
                            leadSeconds: 0.9, missedSeconds: 0, detectionLatency: 0.42,
                            // Found just before it plays: shows "now", not "in 0s".
                            detectedAt: Date().addingTimeInterval(0.3)),
                CensorEvent(id: UUID(), text: "shit", category: .strong, range: frames(1.04)..<frames(1.43),
                            leadSeconds: 1.1, missedSeconds: 0, detectionLatency: 0.38,
                            detectedAt: Date().addingTimeInterval(-7)),
                CensorEvent(id: UUID(), text: "fucking", category: .strong, range: 0..<1,
                            leadSeconds: -0.2, missedSeconds: 0.2, detectionLatency: 1.9,
                            detectedAt: Date().addingTimeInterval(-95)),
            ],
            playhead: frames(5.3))
        previewMethod(.listening, delay: 0.2)
    }
}
