import AppKit
import CoreAudio
import Observation
import ServiceManagement
import ToneDownKit

/// App-wide state: settings, setup flow, engine lifecycle, and session stats.
@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable {
        case off
        /// The official download without a licence key yet.
        case needsLicence
        case needsPermission
        case downloadingModel(Double)
        case starting
        case running
        case failed(String)

        /// For the log. Download progress isn't logged.
        var logText: String {
            switch self {
            case .off: "off"
            case .needsLicence: "needs a licence key"
            case .needsPermission: "needs System Audio Recording permission"
            case .downloadingModel: "downloading the speech model"
            case .starting: "starting"
            case .running: "running"
            case .failed(let message): "couldn't start: \(message)"
            }
        }
    }

    static let shared = AppModel()
    private static let log = Log("app")

    // MARK: Persisted state

    var settings: ToneDownSettings {
        didSet {
            guard settings != oldValue else { return }
            let family = FamilyModel.shared
            if family.isLockedAccount {
                // Locked values win. The controls are disabled while locked;
                // anything that still gets here is put back.
                if family.isEnforcing, settings != family.lockedSettings {
                    family.blocked("change ToneDown's settings")
                    let locked = family.lockedSettings
                    Task { @MainActor in self.settings = locked }
                    return
                }
                // Unlocked: the change is saved for the locked accounts when
                // the parent clicks Lock, or thrown away if ToneDown locks
                // itself first. The account's own preferences are left alone.
            } else {
                save()
            }
            engine.apply(settings)
            applyBrowserSettings(old: oldValue)
            applyLogSettings(old: oldValue)
        }
    }

    /// Whether the user wants filtering on (restored at launch). Always on
    /// in a locked account, and never written to that account's preferences.
    private(set) var wantsFiltering: Bool {
        didSet {
            if !FamilyModel.shared.isLockedAccount {
                UserDefaults.standard.set(wantsFiltering, forKey: Keys.enabled)
            }
            bridge.update(settings: Self.pageSettings(settings, enabled: wantsFiltering))
        }
    }

    var hasCompletedOnboarding: Bool {
        didSet { UserDefaults.standard.set(hasCompletedOnboarding, forKey: Keys.onboarded) }
    }

    // MARK: Live state

    private(set) var phase: Phase = .off {
        didSet {
            if phase.logText != oldValue.logText { Self.log.notice("Filtering: \(phase.logText, privacy: .public)") }
        }
    }
    private(set) var permission: AudioCapturePermission = AudioCapturePermission.current {
        didSet {
            if permission != oldValue { Self.log.notice("System Audio Recording: \(String(describing: permission), privacy: .public)") }
        }
    }
    private(set) var modelStatus: SpeechAssets.Status?
    private(set) var deviceInfo: TapPlaybackSession.Info?
    private(set) var detectorReady = false
    private(set) var lastError: String?
    /// Whether players are holding the picture back to match the delay.
    private(set) var syncState: CensorEngine.SyncState = .off
    /// Whether ToneDown's audio driver (the sync device) is loaded.
    private(set) var driverInstalled = SyncOutput.isInstalled
    private(set) var driverUpdateAvailable = SyncDriverInstaller.updateAvailable
        || (SyncOutput.isInstalled && !SyncOutput.isCompatible)
    private(set) var installingDriver = false
    private(set) var driverError: String? {
        didSet { if let driverError { Self.log.error("Audio driver: \(driverError, privacy: .public)") } }
    }

    private(set) var captions: [CaptionWord] = []
    private(set) var events: [CensorEvent] = []
    private(set) var censoredCount = 0
    private(set) var caughtInTimeCount = 0
    private(set) var averageProcessing: Double = 0
    private(set) var analysisLag: Double = 0
    private(set) var worstLatency: Double = 0
    /// Fixed playhead used by design snapshots (nil = follow the engine).
    private(set) var previewPlayhead: Int64?

    // MARK: What's playing

    /// How ToneDown is finding the words right now.
    private(set) var method: CensorEngine.Method = .listening {
        didSet {
            guard method != oldValue else { return }
            switch method {
            case .listening: Self.log.info("Method: listening live")
            case .readingAhead(let title): Self.log.info("Method: read ahead, \(title, privacy: .title)")
            case .following(let title): Self.log.info("Method: following the words, \(title, privacy: .title)")
            }
        }
    }
    /// What read-ahead is doing with local files.
    private(set) var readAhead = ReadAhead.Status()
    /// The delay in force, in seconds.
    private(set) var currentDelay: Double = ToneDownSettings.automaticDelay
    /// Apps that refused to tell ToneDown what they're playing (bundle IDs).
    private(set) var lookupNotAllowed: [String] = []
    /// Why Shazam can't be used, if it refused.
    private(set) var musicProblem: String?

    // MARK: Browser

    /// Listens to web video before it plays, for ToneDown's browser extension.
    let lookahead: LookaheadService
    let bridge: BrowserBridge
    private var lookaheadTask: Task<Void, Never>?
    private(set) var browserConnections = 0
    private(set) var browserVideos: [BrowserBridge.Video] = []
    /// Whether a browser's sound is skipping the delay right now.
    private(set) var browserBypassed = false
    private var browserCoverage: [Int: BrowserCoverage] = [:]
    private var bypassCheck: Task<Void, Never>?
    private(set) var browserError: String?
    private(set) var browsers: [BrowserHostInstaller.Browser] = BrowserHostInstaller.browsers()

    let engine: CensorEngine
    private var wakeObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    private var terminationObserver: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private var sessionObservers: [NSObjectProtocol] = []
    /// Filtering is on but stopped while another account has the screen.
    private(set) var pausedForOtherSession = false

    private enum Keys {
        static let settings = "settings.v1"
        static let enabled = "filteringEnabled"
        static let onboarded = "hasCompletedOnboarding"
    }

    /// This account's own settings, from its preferences.
    private static func userSettings() -> ToneDownSettings {
        if let data = UserDefaults.standard.data(forKey: Keys.settings),
           let decoded = try? JSONDecoder().decode(ToneDownSettings.self, from: data) {
            return decoded
        }
        return ToneDownSettings()
    }

    /// The account's own settings, or the locked ones (see SettingsPrecedence).
    private static func effectiveSettings() -> EffectiveSettings {
        let family = FamilyModel.shared
        let own = userSettings()
        let ownFiltering = UserDefaults.standard.bool(forKey: Keys.enabled)
        if family.isLockedAccount, family.policy == nil {
            // A damaged policy file: locked, with the defaults.
            return EffectiveSettings(settings: ToneDownSettings(), filtering: true, locked: true)
        }
        return SettingsPrecedence.resolve(policy: family.policy, account: family.account,
                                          user: own, userFiltering: ownFiltering)
    }

    private init() {
        let defaults = UserDefaults.standard
        let effective = Self.effectiveSettings()
        let loaded = effective.settings
        if Snapshot.directory == nil {
            LogBook.shared.configure(keep: loaded.keepLog, includeWords: loaded.logWordsAndTitles)
        }
        Self.log.notice("ToneDown \(Updater.versionText, privacy: .public) started on macOS \(ProcessInfo.processInfo.operatingSystemVersionString, privacy: .public)")
        settings = loaded
        wantsFiltering = effective.filtering
        hasCompletedOnboarding = defaults.bool(forKey: Keys.onboarded)
        lookahead = LookaheadService(filter: loaded.filter, configuration: loaded.detector)
        engine = CensorEngine(settings: loaded, lookahead: lookahead)
        bridge = BrowserBridge(service: lookahead,
                               settings: Self.pageSettings(loaded, enabled: effective.filtering))
        currentDelay = loaded.effectiveDelay

        engine.onStatusChange = { [weak self] in self?.engineStatusChanged($0) }
        engine.onSyncStateChange = { [weak self] in self?.syncState = $0 }
        engine.onEvent = { [weak self] in self?.handle($0) }
        engine.onMethodChange = { [weak self] in self?.method = $0 }
        engine.onReadAheadChange = { [weak self] in self?.readAhead = $0 }
        engine.onDelayChange = { [weak self] in self?.currentDelay = $0 }
        engine.onLookupChange = { [weak self] in self?.lookupNotAllowed = $0 }
        engine.onMusicIdentificationChange = { [weak self] in self?.musicProblem = $0 }
        // A file open in the frontmost player gets read before it starts playing.
        engine.frontmostProcess = { NSWorkspace.shared.frontmostApplication?.processIdentifier }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.engine.restart() }
        }
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermission()
                self?.refreshDriverStatus()
            }
        }
        // While picture sync is on, the default output is ToneDown's sync
        // device, which is silent without ToneDown. Hand it back to the
        // speakers before quitting instead of waiting for the driver's timeout.
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.engine.stop()
                self?.bridge.stop()
                // In a locked account this may exit with a failure status so
                // launchd starts ToneDown again.
                FamilyModel.shared.willTerminate()
            }
        }
        // Another account taking over the screen (fast user switching): this
        // session can't be heard, so stop tapping everyone's sound until it
        // comes back.
        let workspace = NSWorkspace.shared.notificationCenter
        sessionObservers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pauseForOtherSession() }
        })
        sessionObservers.append(workspace.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.resumeAfterOtherSession() }
        })
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            signalSources.append(source)
        }
        // A crash can leave the sync device published (until the driver's own
        // timeout) while ToneDown isn't filtering.
        // The lookup checks run beside a ToneDown that may be filtering: leave
        // its sync device, look-ahead service and bridge alone.
        if (!wantsFiltering || SelfTest.isRunning) && !LookupTest.isRunning { SyncOutput.withdrawLeftover() }

        if wantsFiltering && (hasCompletedOnboarding || effective.locked) && !SelfTest.isRunning && !LookupTest.isRunning && Snapshot.directory == nil {
            Task { await enable() }
        }
        if Snapshot.directory == nil && !LookupTest.isRunning {
            // The look-ahead service listens to local files ahead of their players
            // (and to web video, for the experimental extension).
            let service = lookahead
            lookaheadTask = Task.detached(priority: .userInitiated) { await service.run() }
            if (settings.browserExtension && !SelfTest.isRunning) || SelfTest.wantsBridge { startBrowserBridge() }
        }
        Task { modelStatus = await SpeechAssets.status(localeIdentifier: settings.detector.localeIdentifier) }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Keys.settings)
        }
    }

    // MARK: Filtering on/off

    var isOn: Bool {
        get { wantsFiltering }
        set {
            if !newValue && FamilyModel.shared.isEnforcing {
                FamilyModel.shared.blocked("turn filtering off")
                return
            }
            Task { newValue ? await enable() : disable() }
        }
    }

    private func pauseForOtherSession() {
        guard wantsFiltering, !pausedForOtherSession else { return }
        Self.log.notice("Another account has the screen; pausing")
        pausedForOtherSession = true
        engine.stop()
        phase = .off
    }

    private func resumeAfterOtherSession() {
        guard pausedForOtherSession else { return }
        pausedForOtherSession = false
        Self.log.notice("This account has the screen again; resuming")
        if wantsFiltering { Task { await enable() } }
    }

    /// The family policy changed, or ToneDown locked again: switch between
    /// the locked settings and this account's own.
    func applyFamily(wasLocked: Bool) {
        let family = FamilyModel.shared
        if family.isLockedAccount {
            if settings != family.lockedSettings { settings = family.lockedSettings }
            if !wantsFiltering { Task { await enable() } }
        } else if wasLocked {
            settings = Self.userSettings()
            let own = UserDefaults.standard.bool(forKey: Keys.enabled)
            if own != wantsFiltering { Task { own ? await enable() : disable() } }
        }
    }

    func enable() async {
        wantsFiltering = true
        lastError = nil

        // The official download filters once its licence is entered.
        // LicenceModel.activate calls this again then.
        guard LicenceModel.shared.allowsFiltering else {
            engine.stop()
            phase = .needsLicence
            return
        }
        guard await ensurePermission() else { return }
        guard await ensureModel() else { return }
        guard wantsFiltering else { return }

        detectorReady = false
        phase = .starting
        await engine.start()
    }

    func disable() {
        wantsFiltering = false
        engine.stop()
        phase = .off
    }

    /// Stops filtering and the browser bridge before ToneDown removes itself.
    /// Returns whether filtering was on, so a cancelled removal can restore it.
    func stopForRemoval() -> Bool {
        let wasOn = wantsFiltering
        disable()
        if bridgeRunning {
            bridge.stop()
            bridgeRunning = false
        }
        return wasOn
    }

    /// Undoes `stopForRemoval` when the removal is cancelled.
    func resumeAfterCancelledRemoval(filtering: Bool) async {
        if settings.browserExtension, !bridgeRunning { startBrowserBridge() }
        if filtering { await enable() }
    }

    func retry() {
        Task {
            engine.stop()
            await enable()
        }
    }

    // MARK: Setup steps

    func refreshPermission() {
        let previous = permission
        permission = AudioCapturePermission.current
        if previous != .authorized, permission == .authorized, wantsFiltering, phase == .needsPermission {
            Task { await enable() }
        }
        // Turned off in System Settings while filtering: the tap would only
        // hear silence, so say so instead of looking as if it works.
        if previous == .authorized, permission == .denied, wantsFiltering, phase != .needsPermission {
            Self.log.notice("System Audio Recording was turned off; stopping")
            engine.stop()
            phase = .needsPermission
        }
    }

    /// Returns true once System Audio Recording is allowed (prompting if needed).
    @discardableResult
    func ensurePermission() async -> Bool {
        permission = AudioCapturePermission.current
        if permission == .notDetermined {
            phase = .needsPermission
            permission = await AudioCapturePermission.request()
        }
        // `.unknown` means the check itself isn't available; let the tap try.
        guard permission == .authorized || permission == .unknown else {
            phase = .needsPermission
            return false
        }
        return true
    }

    /// Returns true once the on-device speech model is installed (downloading it if needed).
    @discardableResult
    func ensureModel() async -> Bool {
        let locale = settings.detector.localeIdentifier
        var status = await SpeechAssets.status(localeIdentifier: locale)
        modelStatus = status
        switch status {
        case .installed:
            return true
        case .unavailable:
            phase = .failed("This Mac doesn't support on-device speech recognition.")
            return false
        case .unsupportedLocale:
            phase = .failed("Speech recognition isn't available for \(Locale.current.localizedString(forIdentifier: locale) ?? locale).")
            return false
        case .notInstalled, .downloading:
            phase = .downloadingModel(0)
            do {
                try await SpeechAssets.install(localeIdentifier: locale) { fraction in
                    Task { @MainActor in
                        if case .downloadingModel = AppModel.shared.phase {
                            AppModel.shared.phase = .downloadingModel(fraction)
                        }
                    }
                }
                status = await SpeechAssets.status(localeIdentifier: locale)
                modelStatus = status
                return status == .installed
            } catch {
                phase = .failed("Couldn't download the speech model: \(error.localizedDescription)")
                return false
            }
        }
    }

    func openPermissionSettings() {
        NSWorkspace.shared.open(AudioCapturePermission.settingsURL)
    }

    // MARK: Picture sync

    func refreshDriverStatus() {
        driverInstalled = SyncOutput.isInstalled
        driverUpdateAvailable = SyncDriverInstaller.updateAvailable || (driverInstalled && !SyncOutput.isCompatible)
    }

    /// Installs (or updates) the sync driver. Shows the administrator prompt;
    /// Core Audio restarts, and the engine rebuilds itself when it does.
    func installSyncDriver() async {
        guard !installingDriver else { return }
        installingDriver = true
        driverError = nil
        defer { installingDriver = false }
        do {
            try await SyncDriverInstaller.install()
            refreshDriverStatus()
            if !settings.syncPicture { settings.syncPicture = true }
            if wantsFiltering { engine.restart() }
        } catch {
            driverError = error.localizedDescription
            refreshDriverStatus()
        }
    }

    func uninstallSyncDriver() async {
        guard !installingDriver else { return }
        installingDriver = true
        driverError = nil
        defer { installingDriver = false }
        do {
            try await SyncDriverInstaller.uninstall()
        } catch {
            driverError = error.localizedDescription
        }
        try? await Task.sleep(for: .seconds(1))
        refreshDriverStatus()
    }

    /// The device ToneDown plays on, for sounds that must be heard right away.
    var realOutputDevice: AudioObjectID? { engine.outputDevice }

    /// Whether video is (or will be, once filtering starts) held back to match.
    var pictureSyncOn: Bool { settings.syncPicture && driverInstalled }

    var syncStatusText: String {
        switch syncState {
        case .active: "Keeping video in sync"
        case .pausedForCall: "Paused during a call"
        case .unavailable: "Not loaded"
        case .failed: "Couldn't start"
        case .off: settings.syncPicture ? (isOn ? "Starting…" : "Ready") : "Off"
        }
    }

    // MARK: Engine events

    private func engineStatusChanged(_ status: CensorEngine.Status) {
        defer { updateBypass() }
        switch status {
        case .stopped:
            deviceInfo = nil
            if wantsFiltering, phase == .running { phase = .starting }
        case .starting:
            phase = .starting
        case .running(let info):
            deviceInfo = info
            phase = .running
        case .failed(let message):
            lastError = message
            phase = .failed(message)
        }
    }

    private func handle(_ event: DetectorEvent) {
        switch event {
        case .ready:
            detectorReady = true
        case .censored(let censored):
            Self.log.notice("Bleeped \(censored.text, privacy: .words) (\(censored.category.rawValue, privacy: .public)) lead \(censored.leadSeconds, format: .fixed(precision: 2))s latency \(censored.detectionLatency, format: .fixed(precision: 2))s")
            events.insert(censored, at: 0)
            if events.count > 200 { events.removeLast(events.count - 200) }
            censoredCount += 1
            if censored.wasCaughtInTime { caughtInTimeCount += 1 }
            worstLatency = max(worstLatency, censored.detectionLatency)
        case .captions(let words):
            // Only with words and titles included; masked, a caption says nothing useful.
            if LogBook.shared.includesWords {
                Self.log.debug("Heard \(words.map(\.text).joined(separator: " "), privacy: .words)")
            }
            captions.append(contentsOf: words)
            if captions.count > 400 { captions.removeFirst(captions.count - 400) }
        case .metrics(let metrics):
            analysisLag = metrics.lagSeconds
            if !metrics.skippedSilence {
                averageProcessing = averageProcessing == 0
                    ? metrics.processingSeconds
                    : averageProcessing * 0.9 + metrics.processingSeconds * 0.1
            }
            logTimingIfDue()
        case .error(let message):
            lastError = message
            Self.log.error("Detector: \(message, privacy: .public)")
        }
    }

    private var lastTimingLog = Date.distantPast

    /// A line about recognition timing, once a minute while it runs.
    private func logTimingIfDue() {
        let now = Date()
        guard now.timeIntervalSince(lastTimingLog) >= 60 else { return }
        lastTimingLog = now
        Self.log.info("Timing: recognition \(averageProcessing * 1000, format: .fixed(precision: 0)) ms per pass, analysis lag \(analysisLag, format: .fixed(precision: 2)) s, slowest detection \(worstLatency, format: .fixed(precision: 2)) s, \(censoredCount) bleeped, \(caughtInTimeCount) in time, delay \(currentDelay, format: .fixed(precision: 2)) s")
    }

    // MARK: Logs

    private func applyLogSettings(old: ToneDownSettings) {
        guard settings.keepLog != old.keepLog || settings.logWordsAndTitles != old.logWordsAndTitles,
              Snapshot.directory == nil else { return }
        if old.keepLog, !settings.keepLog { Self.log.notice("Stopped keeping a log") }
        LogBook.shared.configure(keep: settings.keepLog, includeWords: settings.logWordsAndTitles)
        if settings.keepLog {
            Self.log.notice("Keeping a log: ToneDown \(Updater.versionText, privacy: .public), words and titles \(settings.logWordsAndTitles ? "included" : "hidden", privacy: .public)")
        }
    }

    // MARK: Browser extension

    static func pageSettings(_ settings: ToneDownSettings, enabled: Bool) -> BrowserBridge.PageSettings {
        BrowserBridge.PageSettings(enabled: enabled, mode: settings.mode, beepFrequency: settings.beepFrequency,
                                   beepVolume: settings.beepVolume)
    }

    /// Serves the extension whether or not filtering is on, so it can tell
    /// "ToneDown is off" from "ToneDown isn't running".
    private func startBrowserBridge() {
        bridge.onEvent = { [weak self] event in
            Task { @MainActor in self?.handleBrowser(event) }
        }
        do {
            try bridge.start()
        } catch {
            browserError = error.localizedDescription
            Self.log.error("Browser bridge: \(error.localizedDescription, privacy: .public)")
            return
        }
        bridgeRunning = true
    }
    private var bridgeRunning = false

    private func applyBrowserSettings(old: ToneDownSettings) {
        let service = lookahead
        if old.filter != settings.filter {
            let filter = settings.filter
            Task { await service.update(filter: filter) }
        }
        if old.detector != settings.detector {
            let configuration = settings.detector
            Task { await service.update(configuration: configuration) }
        }
        bridge.update(settings: Self.pageSettings(settings, enabled: wantsFiltering))
        if settings.browserExtension != old.browserExtension {
            if settings.browserExtension, !bridgeRunning {
                startBrowserBridge()
            } else if !settings.browserExtension, bridgeRunning {
                bridge.stop()
                bridgeRunning = false
                browserConnections = 0
                browserVideos = []
                browserCoverage = [:]
                updateBypass()
            }
        }
    }

    private func handleBrowser(_ event: BrowserBridge.Event) {
        switch event {
        case .connected(let id, let browser):
            browserConnections = bridge.connectionCount
            browserCoverage[id] = BrowserCoverage(browser: browser)
            updateBypass()
        case .disconnected(let id):
            browserConnections = bridge.connectionCount
            browserCoverage[id] = nil
            updateBypass()
        case .coverage(let id, let browser, let covered, let ready, let uncovered, let playing):
            var coverage = browserCoverage[id] ?? BrowserCoverage(browser: browser)
            coverage.covered = covered
            coverage.ready = ready
            coverage.uncovered = uncovered
            coverage.playing = playing
            if covered > 0 { coverage.lastCovered = Date() }
            browserCoverage[id] = coverage
            updateBypass()
        case .videosChanged(let videos):
            browserVideos = videos.sorted { $0.media < $1.media }
        case .bleeped(let mark, _, let late):
            Self.log.notice("Bleeped in the browser: \(mark.masked, privacy: .public) (\(mark.category.rawValue, privacy: .public))\(late ? " late" : "", privacy: .public)")
            let event = CensorEvent(id: UUID(), text: mark.masked, category: mark.category, range: 0..<0,
                                    leadSeconds: late ? -0.1 : 1, missedSeconds: late ? 0.1 : 0,
                                    detectionLatency: 0, detectedAt: Date())
            events.insert(event, at: 0)
            if events.count > 200 { events.removeLast(events.count - 200) }
            censoredCount += 1
            if !late { caughtInTimeCount += 1 }
        }
    }

    /// Takes browsers off the delayed path while ToneDown already hears all of
    /// their sound ahead (see `BypassPolicy`), and tells their pages whether
    /// they may route video through the in-page gate.
    func updateBypass() {
        bypassCheck?.cancel()
        let delaying = engine.isDelaying
        bridge.setRoutingAllowedByDefault(!delaying)
        let decision = BypassPolicy.decide(browserCoverage, delaying: delaying, now: Date(),
                                           previous: engine.bypassRoots)
        for (id, routing) in decision.routing { bridge.setRouting(id, routing) }
        engine.setBypass(decision.roots)
        if decision.flush { engine.flushDelayed() }
        browserBypassed = !decision.roots.isEmpty
        if let recheck = decision.recheckAfter {
            bypassCheck = Task { [weak self] in
                try? await Task.sleep(for: .seconds(recheck + 0.1))
                guard !Task.isCancelled else { return }
                self?.updateBypass()
            }
        }
    }

    /// Lets Chrome, Brave, Edge and Arc start ToneDown's native messaging host.
    func setUpBrowsers() {
        guard let host = BrowserHostInstaller.bundledHost else {
            browserError = "This build of ToneDown doesn't include the browser helper."
            return
        }
        do {
            try BrowserHostInstaller.registerAll(host: host)
            browserError = nil
        } catch {
            browserError = "Couldn't set up the browsers: \(error.localizedDescription)"
        }
        browsers = BrowserHostInstaller.browsers()
    }

    func refreshBrowsers() { browsers = BrowserHostInstaller.browsers() }

    func resetSession() {
        events.removeAll()
        captions.removeAll()
        censoredCount = 0
        caughtInTimeCount = 0
        worstLatency = 0
    }

    // MARK: Previews

    func previewState(phase: Phase, captions: [CaptionWord], events: [CensorEvent], playhead: Int64) {
        self.phase = phase
        self.captions = captions
        self.events = events
        censoredCount = 14
        caughtInTimeCount = 13
        previewPlayhead = playhead
        syncState = phase == .running ? .active : .off
        driverInstalled = true
        driverUpdateAvailable = false
        permission = .notDetermined
        modelStatus = .installed
        deviceInfo = TapPlaybackSession.Info(outputDeviceName: "MacBook Pro Speakers", outputDeviceUID: "",
                                             sampleRate: 48_000, tapFormat: "", outputChannels: 2,
                                             inputStreams: 1, tapBufferIndex: 0, excludedProcessCount: 3)
        wantsFiltering = phase != .off
    }

    /// Sample browser state for design snapshots.
    func previewBrowser(videos: [BrowserBridge.Video], connections: Int) {
        browserVideos = videos
        browserConnections = connections
    }

    /// Sample method state for design snapshots.
    func previewMethod(_ method: CensorEngine.Method, delay: Double, readAhead: ReadAhead.Status = ReadAhead.Status()) {
        self.method = method
        self.currentDelay = delay
        self.readAhead = readAhead
    }

    func previewPhase(_ phase: Phase, permission: AudioCapturePermission? = nil) {
        self.phase = phase
        wantsFiltering = phase != .off
        self.permission = permission ?? (phase == .needsPermission ? .notDetermined : .authorized)
    }

    /// Sample video sync and driver state for design snapshots.
    func previewSync(_ state: CensorEngine.SyncState, driverInstalled: Bool = true, updateAvailable: Bool = false) {
        syncState = state
        self.driverInstalled = driverInstalled
        driverUpdateAvailable = updateAvailable
    }

    /// Sample captions and bleeps, or none, for design snapshots.
    func previewWords(captions: [CaptionWord], events: [CensorEvent]) {
        self.captions = captions
        self.events = events
    }

    var playhead: Int64 { previewPlayhead ?? engine.playPosition }

    // MARK: Derived

    @ObservationIgnored private var filterCache: ProfanityFilter?

    /// The word filter for the current settings, built once per change.
    var filter: ProfanityFilter {
        if let cached = filterCache, cached.enabledCategories == settings.categories,
           cached.customWords == settings.customWords, cached.allowedWords == settings.allowedWords {
            return cached
        }
        let filter = settings.filter
        filterCache = filter
        return filter
    }

    var statusLine: String {
        if pausedForOtherSession { return "Paused while another account uses the Mac" }
        return switch phase {
        case .off: "Off · audio plays normally"
        case .needsLicence: "Needs a licence key"
        case .needsPermission: "Needs permission"
        case .downloadingModel(let p): "Downloading model… \(Int(p * 100))%"
        case .starting: "Starting…"
        case .running:
            if let name = deviceInfo?.outputDeviceName {
                "Filtering · \(name)"
            } else {
                "Filtering"
            }
        case .failed: "Couldn't start"
        }
    }

    // MARK: Launch at login

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                lastError = "Couldn't change the login item: \(error.localizedDescription)"
            }
        }
    }
}
