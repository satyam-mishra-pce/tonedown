import AppKit
import Observation
import ServiceManagement
import ToneDownKit

/// Family setup in the running app: whether this account is locked, the
/// administrator unlock, the heartbeat, and the notes for the parent.
///
/// Unlocking and saving both go through macOS's own administrator prompt.
/// ToneDown never sees or keeps an administrator's password: unlocking asks
/// Authorization Services, and saving runs the root script through
/// `PrivilegedShell`, which asks again.
///
/// The lock is a deterrent, not a security boundary (see FamilyPolicy and
/// README.md, "Family setup"). What it protects against is a child changing
/// ToneDown from their own standard account with the means that account has:
/// ToneDown's own controls, `defaults write`, files in their home folder,
/// quitting or killing it.
@MainActor
@Observable
final class FamilyModel {
    static let shared = FamilyModel()
    private static let log = Log("family")

    let account = NSUserName()
    let uid = getuid()
    /// True when launchd started this copy through the family launch agent.
    let isAgentInstance = CommandLine.arguments.contains(FamilyPaths.agentArgument)

    // MARK: State

    private(set) var loaded: FamilyPolicy.Loaded = .none
    var policy: FamilyPolicy? { loaded.policy }
    /// This account is locked by a policy. (With a damaged policy file,
    /// every standard account counts as locked, with default settings.)
    private(set) var isLockedAccount = false
    /// An administrator approved macOS's prompt, and ToneDown hasn't
    /// locked again yet. Only the approval is kept, never a password.
    private(set) var isUnlocked = false
    /// The administrator who unlocked, when macOS says who it was.
    private(set) var unlockedBy: String?
    /// Locked and not unlocked: nothing may change.
    var isEnforcing: Bool { isLockedAccount && !isUnlocked }

    /// The settings a locked account runs with.
    var lockedSettings: ToneDownSettings { policy?.settings ?? ToneDownSettings() }

    /// Accounts chosen in the Family tab, before they are saved.
    var chosenAccounts: Set<String> = []
    /// Settings to save for the locked accounts on the next lock, when a
    /// parent changed them while unlocked.
    private var pendingSettings: ToneDownSettings?
    /// The parent asked to mark the notes as read with the next save.
    private(set) var markNotesRead = false
    /// Set when ToneDown locked itself and threw away changes nobody saved.
    /// Shown until the next unlock.
    private(set) var discardNotice: String?
    static let discardMessage = "Unsaved changes were thrown away when ToneDown locked."

    private(set) var macAccounts: [MacAccount] = []
    private(set) var records: [String: FamilyRecord.Parsed] = [:]
    private(set) var heartbeats: [String: Heartbeat] = [:]
    private(set) var loggedIn: [String: Date] = [:]
    private(set) var working = false
    private(set) var error: String?
    /// Shown briefly in the menu after a blocked attempt.
    private(set) var notice: String?
    /// Set when the record can't be written.
    private(set) var recordProblem: String?

    // MARK: Bookkeeping

    private var noted: [String: Date] = [:]
    /// The record's latest word on the heartbeat file is that it can't be used.
    private var heartbeatFailing = false
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var observers: [NSObjectProtocol] = []
    private var preferenceWatcher: PreferenceWatcher?
    private var policyDate: Date?
    private var started = false
    private var ticks = 0
    private var permissionMissingSince: Date?
    private var previousBeat: Heartbeat?
    private var noticeTask: Task<Void, Never>?
    private var autoLock: Task<Void, Never>?
    /// The unlock ran out or Settings closed while a save was running: lock
    /// once it's done, throwing away what it didn't save.
    private var lockWhenDone = false
    /// Set at logout, restart or shutdown.
    var sessionEnding = false
    /// A parent chose Quit while unlocked.
    private var parentQuit = false
    /// The launch agent's copy asked this copy to make way.
    private var handingOver = false
    static let handoverNotification = Notification.Name("dev.tonedown.family.handover")
    /// The copy on disk changed version (an update); restart into it.
    private var restarting = false

    private init() {
        reload()
    }

    // MARK: Loading

    /// Reads the policy file and works out whether this account is locked.
    func reload() {
        loaded = FamilyPolicy.load()
        policyDate = Self.modificationDate(FamilyPaths.policy)
        switch loaded {
        case .none:
            isLockedAccount = false
        case .policy(let policy):
            isLockedAccount = policy.locks(account)
        case .unreadable(let reason):
            // Fail closed for standard accounts: only an administrator could
            // have damaged the file, and only an administrator can fix it.
            Self.log.error("Family policy unreadable: \(reason, privacy: .public)")
            isLockedAccount = !MacAccounts.isAdmin(account)
        }
        if !isUnlocked, let policy { chosenAccounts = Set(policy.accounts) }
    }

    private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    // MARK: Start

    /// Called once the app model exists. Checks what happened since the
    /// last run and starts the heartbeat.
    func start() {
        guard !started, Snapshot.directory == nil, !SelfTest.isRunning, !LookupTest.isRunning else { return }
        started = true
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil,
                                            queue: .main) { _ in
            MainActor.assumeIsolated { FamilyModel.shared.sessionWillEnd() }
        })
        if !isAgentInstance {
            // Only copies the agent didn't start make way; the agent's own
            // copy ignores this.
            observers.append(DistributedNotificationCenter.default().addObserver(
                forName: Self.handoverNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { FamilyModel.shared.handingOver = true }
            })
        }
        // Closing Settings locks ToneDown again. (SettingsView's onDisappear
        // does the same; this catches the window closing either way.)
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil,
                                                                queue: .main) { note in
            let identifier = (note.object as? NSWindow)?.identifier?.rawValue ?? ""
            guard identifier.localizedCaseInsensitiveContains("settings") else { return }
            MainActor.assumeIsolated { FamilyModel.shared.settingsClosed() }
        })
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated { FamilyModel.shared.tick() }
        }
        timer?.tolerance = 5
        if isLockedAccount { startLocked() }
    }

    /// Logout, restart or shutdown: write a clean ending now, before macOS
    /// starts quitting apps.
    private func sessionWillEnd() {
        sessionEnding = true
        beat(ending: .logout)
        // If the logout is cancelled (another app refused to quit), ToneDown
        // carries on; a quit after that is a quit again.
        Task {
            try? await Task.sleep(for: .seconds(120))
            sessionEnding = false
            beat()
        }
    }

    private static func fourCC(_ text: String) -> UInt32 {
        text.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }

    private func startLocked() {
        // Timers must keep firing while the menu bar app sits in the
        // background, or the heartbeat would show gaps that weren't there.
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep],
                                                             reason: "Family setup keeps track of whether ToneDown runs")
        }
        let file = FamilyPaths.heartbeat(for: account)
        let history = FamilyRecordFile(account: account).read().entries.map(\.record)
        let lastStart = history.last { $0.kind == .started }?.time
        let read = Heartbeat.read(file)
        if let beat = read.heartbeat {
            previousBeat = beat
            let found = GapCheck.check(previous: beat, clock: .current,
                                       loginTime: LoginSessions.consoleLogin(for: account))
            for record in found { append(record) }
        }
        let notes = HeartbeatCheck.atStart(read: read, writeProblem: Heartbeat.writeProblem(file), history: history)
        for record in notes { append(record) }
        heartbeatFailing = HeartbeatCheck.failing(in: history + notes)
        if lastStart.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
            append(FamilyRecord(kind: .started))
        }
        preferenceWatcher = PreferenceWatcher()
        // A login item as well as the launch agent: if the agent is switched
        // off, the login item still opens ToneDown, which notes it and turns
        // the agent back on.
        if SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        beat()
        checkSystem()
    }

    /// Every 30 seconds.
    private func tick() {
        ticks += 1
        if Self.modificationDate(FamilyPaths.policy) != policyDate {
            let wasLocked = isLockedAccount
            reload()
            Self.log.notice("Family policy changed; locked: \(self.isLockedAccount, privacy: .public)")
            AppModel.shared.applyFamily(wasLocked: wasLocked)
            if isLockedAccount && !wasLocked {
                startLocked()
                // The agent's copy should be the one running; it asks this
                // copy to make way.
                if !isAgentInstance { LaunchAgentStatus.kickstart(uid: uid) }
            }
        }
        guard isLockedAccount else { return }
        beat()
        checkPermission()
        for key in preferenceWatcher?.changes() ?? [] { preferencesChangedOutside(key) }
        if ticks % 10 == 0 { checkSystem() }
        checkForNewerCopy()
    }

    // MARK: Heartbeat

    /// Writes the heartbeat, with why ToneDown is stopping if it is.
    func beat(ending: Heartbeat.Ending? = nil) {
        guard isLockedAccount, started else { return }
        let clock = ClockReading.current
        let app = AppModel.shared
        let beat = Heartbeat(time: clock.now, boot: clock.boot, awake: clock.awake, pid: getpid(),
                             version: Self.runningVersion ?? "?", ending: ending, status: app.statusLine,
                             permission: app.permission == .authorized || app.permission == .unknown)
        do {
            try Heartbeat.write(beat, to: FamilyPaths.heartbeat(for: account))
            if heartbeatFailing {
                heartbeatFailing = false
                append(FamilyRecord(kind: .heartbeatRecovered))
            }
        } catch {
            // Noted once, here or at start, until a write works again.
            if !heartbeatFailing {
                heartbeatFailing = true
                Self.log.error("Heartbeat: \(error.localizedDescription, privacy: .public)")
                append(FamilyRecord(kind: .heartbeatFailed, detail: "ToneDown couldn't write its heartbeat file (\(error.localizedDescription)), so it can't keep track of whether it's running."))
            }
        }
    }

    private func checkPermission() {
        let app = AppModel.shared
        app.refreshPermission()
        let missing = app.permission == .denied || app.permission == .notDetermined
        guard missing else {
            permissionMissingSince = nil
            return
        }
        // Give a parent sitting with the child a minute to answer the prompt.
        let since = permissionMissingSince ?? Date()
        permissionMissingSince = since
        guard Date().timeIntervalSince(since) >= 55 else { return }
        if previousBeat?.permission == true {
            noteOnce("permission", FamilyRecord(kind: .permissionRevoked))
        } else {
            noteOnce("permission", FamilyRecord(kind: .permissionMissing))
        }
    }

    /// The launch agent and the audio driver.
    func checkSystem() {
        guard isLockedAccount else { return }
        switch LaunchAgentStatus.current(uid: uid) {
        case .loaded:
            break
        case .missing:
            noteOnce("agent-missing", FamilyRecord(kind: .agentMissing))
        case .disabled, .notLoaded:
            let restored = LaunchAgentStatus.restore(uid: uid)
            noteOnce("agent-off", FamilyRecord(kind: .agentOff, detail: restored
                ? "ToneDown turned it back on." : "ToneDown couldn't turn it back on."))
        }
        if policy?.expectsDriver == true, !SyncOutput.isInstalled,
           !FileManager.default.fileExists(atPath: SyncDriverInstaller.installedURL.path) {
            noteOnce("driver", FamilyRecord(kind: .driverMissing))
        }
    }

    /// After an update replaces /Applications/ToneDown.app, the agent's copy
    /// restarts into the new one. launchd starts it again straight away.
    private func checkForNewerCopy() {
        guard isAgentInstance, !restarting, let running = Self.runningVersion,
              let info = NSDictionary(contentsOf: FamilyPaths.app.appendingPathComponent("Contents/Info.plist")),
              let onDisk = info["CFBundleVersion"] as? String, onDisk != running else { return }
        Self.log.notice("ToneDown \(onDisk, privacy: .public) replaced \(running, privacy: .public); restarting into it")
        restarting = true
        NSApp.terminate(nil)
    }

    private static var runningVersion: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }

    // MARK: Quitting

    /// Called from the app's termination handler, after the engine stopped.
    /// A locked ToneDown that is quit exits with a failure status so
    /// launchd's KeepAlive starts it again. It exits normally only when
    /// loginwindow quits it (logout, restart, shutdown) or a parent quit it,
    /// and then stays off until the next login.
    func willTerminate() {
        guard isLockedAccount, started else { return }
        if restarting {
            beat(ending: .restart)
            exit(75)
        }
        if parentQuit {
            beat(ending: .parentQuit)
            return
        }
        if handingOver {
            // The launch agent's copy is taking over this session.
            beat(ending: .restart)
            return
        }
        if Self.quitByLoginWindow {
            beat(ending: .logout)
            return
        }
        if sessionEnding {
            // A logout started, but the quit didn't come from loginwindow
            // (launchd stopping the session, or a cancelled logout). Exit
            // non-zero: launchd doesn't start anything in a session that's
            // going away, and if the logout was cancelled ToneDown comes back.
            beat(ending: .logout)
            exit(75)
        }
        append(FamilyRecord(kind: .quit, detail: "it was asked to quit"))
        beat(ending: .quitWhileLocked)
        exit(75)
    }

    /// Whether the quit Apple event being handled came from loginwindow,
    /// which sends it at logout, restart and shutdown. The sender's process
    /// ID is filled in by macOS, so another app can't pretend to be it.
    private static var quitByLoginWindow: Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              let pid = event.attributeDescriptor(forKeyword: fourCC("spid"))?.int32Value, pid > 0 else { return false }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return false }
        return String(cString: buffer) == "/System/Library/CoreServices/loginwindow.app/Contents/MacOS/loginwindow"
    }

    /// The menu's Quit button. Unlocked, it saves first like the Lock button.
    func quit() {
        if isEnforcing {
            blocked("quit ToneDown")
            return
        }
        Task {
            if isUnlocked {
                await lock()
                // The save was cancelled or failed: stay, so the parent sees why.
                if isUnlocked {
                    show(notice: error ?? "ToneDown couldn't save. Open Settings to see why.")
                    return
                }
                parentQuit = true
            }
            NSApp.terminate(nil)
        }
    }

    // MARK: Records

    /// Adds a line to this account's record.
    func append(_ record: FamilyRecord) {
        guard isLockedAccount else { return }
        do {
            try FamilyRecordFile(account: account).append(record)
            recordProblem = nil
        } catch {
            recordProblem = "ToneDown couldn't add to its record: \(error.localizedDescription)"
            Self.log.error("Record: \(error.localizedDescription, privacy: .public)")
        }
        Self.log.notice("Family note: \(record.summary(), privacy: .public)")
    }

    /// Adds a record once per run of ToneDown.
    func noteOnce(_ key: String, _ record: FamilyRecord) {
        guard noted[key] == nil else { return }
        noted[key] = Date()
        append(record)
    }

    /// Something was refused because ToneDown is locked. Notes it (at most
    /// once a minute for the same thing) and tells whoever tried.
    func blocked(_ what: String) {
        let key = "blocked-\(what)"
        if noted[key].map({ Date().timeIntervalSince($0) > 60 }) ?? true {
            noted[key] = Date()
            append(FamilyRecord(kind: .blocked, detail: what))
        }
        show(notice: "ToneDown is locked by a parent. A parent can unlock it in Settings.")
    }

    private func preferencesChangedOutside(_ key: String) {
        guard isLockedAccount else { return }
        let keyName = key == "filteringEnabled" ? "filtering on or off" : "settings"
        let note = "blocked-defaults-\(key)"
        if noted[note].map({ Date().timeIntervalSince($0) > 60 }) ?? true {
            noted[note] = Date()
            append(FamilyRecord(kind: .preferencesEdited, detail: keyName))
        }
    }

    private func show(notice text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task {
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            notice = nil
        }
    }

    // MARK: Unlocking

    /// How long an unlock lasts. `TONEDOWN_UNLOCK_SECONDS` can shorten it
    /// for testing (never below 10 seconds); it can't make it longer.
    static var unlockDuration: Duration {
        let limit = 15 * 60
        guard let text = ProcessInfo.processInfo.environment["TONEDOWN_UNLOCK_SECONDS"],
              let seconds = Int(text), seconds < limit else { return .seconds(limit) }
        return .seconds(max(seconds, 10))
    }

    /// Shows macOS's administrator prompt. When an administrator approves,
    /// ToneDown stays unlocked until `lock()` (the Lock button), or until
    /// `lockDiscarding()` (Settings closed, or the time ran out).
    func unlock() async {
        guard !isUnlocked, !working else { return }
        working = true
        let outcome = await Task.detached {
            AdminAuthorization.request(prompt: "ToneDown wants to unlock the family settings.")
        }.value
        working = false
        switch outcome {
        case .approved(let name):
            Self.log.notice("Unlocked by \(name ?? "an administrator", privacy: .public)")
            isUnlocked = true
            unlockedBy = name
            error = nil
            discardNotice = nil
            append(FamilyRecord(kind: .unlocked, detail: name))
            refresh()
            chosenAccounts = Set(policy?.accounts ?? [])
            autoLock?.cancel()
            autoLock = Task {
                try? await Task.sleep(for: Self.unlockDuration)
                guard !Task.isCancelled else { return }
                lockDiscarding()
            }
        case .cancelled, .refused:
            Self.log.notice("Unlock not approved")
            if isLockedAccount { append(FamilyRecord(kind: .unlockFailed)) }
        case .failed(let status):
            Self.log.error("Unlock prompt failed: \(status, privacy: .public)")
            error = "macOS couldn't show its administrator prompt (error \(status))."
        }
    }

    /// The policy a save would write now, or nil when nothing changed.
    private var policyToSave: FamilyPolicy? {
        guard isUnlocked, let policy else { return nil }
        let settings = pendingSettings ?? (isLockedAccount ? AppModel.shared.settings : nil)
        return policy.edited(accounts: Array(chosenAccounts), settings: settings,
                             recordLengths: records.mapValues(\.length), markRead: markNotesRead,
                             licence: LicenceModel.shared.licenceForPolicy)
    }

    /// Something changed while unlocked that the Lock button would save.
    var hasUnsavedChanges: Bool { policyToSave != nil }

    /// The unsaved changes alter the lock, and this copy has no licence
    /// (a build from source, say), so they can't be saved. The parent can
    /// still lock without saving, read and mark notes, and turn family
    /// setup off.
    var changesNeedLicence: Bool {
        guard let policy, let next = policyToSave else { return false }
        return policy.changesLock(next) && !LicenceModel.shared.access.canUseFamily
    }

    static let needsLicenceMessage = "Changes to the lock need a licensed copy of ToneDown, so they can't be saved here."

    /// A licence was just entered in an account that isn't locked while
    /// family setup is on: save it into the policy now, so the locked
    /// accounts run as licensed and the parent can make changes from the
    /// child's account too. Unlocked, the next save takes it along instead.
    func saveLicence() async {
        guard !isUnlocked, !isLockedAccount, !working, var next = policy,
              let licence = LicenceModel.shared.licenceForPolicy else { return }
        next.licence = licence
        next.changed = Date()
        next.changedBy = account
        if await save(next, prompt: "ToneDown wants to save your Family licence for every account on this Mac.",
                      action: "Saving the licence") {
            reload()
        }
    }

    /// Notes the parent hasn't seen, in any locked account.
    var hasNewNotes: Bool {
        (policy?.accounts ?? []).contains { !notes(for: $0).new.isEmpty }
    }

    /// Mark the notes as read with the next save.
    func markNotesAsRead() {
        markNotesRead = true
    }

    /// The Lock button: saves what changed, behind macOS's administrator
    /// prompt, then locks. With nothing changed it locks without asking.
    /// If the prompt is cancelled or the save fails, ToneDown stays unlocked
    /// so the parent can try again.
    func lock() async {
        guard isUnlocked, !working else { return }
        if var next = policyToSave {
            if changesNeedLicence {
                error = Self.needsLicenceMessage
                return
            }
            if next.accounts.isEmpty {
                error = "Choose at least one account to lock, or use Turn Off Family Setup."
                return
            }
            if let problem = AccountCheck.problems(chosen: next.accounts, accounts: macAccounts).first {
                error = AccountCheck.explanation(problem)
                return
            }
            next.changed = Date()
            next.changedBy = unlockedBy ?? account
            guard await save(next, prompt: "ToneDown wants to save the family settings.",
                                   action: "Saving the family settings") else { return }
        }
        relock(discarded: false)
    }

    /// Locks without saving, because Settings closed or the unlock ran out.
    /// Whatever wasn't saved is thrown away, and ToneDown says so.
    func lockDiscarding() {
        guard isUnlocked else { return }
        if working {
            lockWhenDone = true
            return
        }
        relock(discarded: hasUnsavedChanges)
    }

    private func relock(discarded: Bool) {
        autoLock?.cancel()
        isUnlocked = false
        unlockedBy = nil
        pendingSettings = nil
        markNotesRead = false
        let wasLocked = isLockedAccount
        // Back to the saved policy: its accounts, and its settings in a
        // locked account.
        reload()
        AppModel.shared.applyFamily(wasLocked: wasLocked)
        if discarded {
            discardNotice = Self.discardMessage
            show(notice: Self.discardMessage)
            Self.log.notice("Locked again; unsaved changes thrown away")
        } else {
            Self.log.notice("Locked again")
        }
    }

    /// Settings closed: lock again if unlocked.
    func settingsClosed() {
        lockDiscarding()
    }

    // MARK: Changes

    /// Locks the chosen accounts for the first time, with the settings this
    /// account has now. macOS shows its own administrator prompt.
    func setUp() async {
        refresh()
        let chosen = chosenAccounts.sorted()
        guard AccountCheck.problems(chosen: chosen, accounts: macAccounts).isEmpty, appIsInApplications else { return }
        let licensing = LicenceModel.shared
        guard licensing.access.canUseFamily else {
            error = "Family setup needs a licensed copy of ToneDown."
            return
        }
        let policy = FamilyPolicy(accounts: chosen, settings: AppModel.shared.settings,
                                  expectsDriver: SyncOutput.isInstalled, changedBy: account,
                                  licence: licensing.licence)
        await save(policy, prompt: "ToneDown wants to lock its settings for the accounts you chose.",
                   action: "Locking ToneDown")
        let wasLocked = isLockedAccount
        reload()
        AppModel.shared.applyFamily(wasLocked: wasLocked)
        refresh()
    }

    /// Unlocked in an account that isn't locked: give the locked accounts
    /// this account's current settings on the next lock.
    func useMySettingsForLockedAccounts() {
        pendingSettings = AppModel.shared.settings
        show(notice: "The locked accounts get your settings when you lock again.")
    }

    var hasPendingSettings: Bool { pendingSettings != nil }

    /// Removes the policy, records, heartbeats and launch agent.
    func turnOff() async {
        guard !working else { return }
        working = true
        defer { working = false }
        error = nil
        do {
            try await PrivilegedShell.run(FamilyScripts.remove(stopIn: otherLockedUIDs),
                                          prompt: "ToneDown wants to turn off family setup.",
                                          action: "Turning off family setup")
            Self.log.notice("Family setup turned off")
        } catch {
            self.error = error.localizedDescription
            return
        }
        autoLock?.cancel()
        isUnlocked = false
        unlockedBy = nil
        pendingSettings = nil
        markNotesRead = false
        let wasLocked = isLockedAccount
        reload()
        chosenAccounts = []
        AppModel.shared.applyFamily(wasLocked: wasLocked)
        refresh()
    }

    /// Writes the policy as root, after macOS's administrator prompt with
    /// `prompt` in it.
    @discardableResult
    private func save(_ policy: FamilyPolicy, prompt: String, action: String) async -> Bool {
        working = true
        defer {
            working = false
            if lockWhenDone {
                lockWhenDone = false
                Task { lockDiscarding() }
            }
        }
        error = nil
        if macAccounts.isEmpty { macAccounts = MacAccounts.current() }
        let accounts = policy.accounts.compactMap { name in
            macAccounts.first { $0.name == name }.map { (name: $0.name, uid: $0.uid) }
        }
        do {
            let script = FamilyScripts.lock(policy: try policy.encoded(), accounts: accounts)
            try await PrivilegedShell.run(script, prompt: prompt, action: action)
            Self.log.notice("Saved the family policy for \(policy.accounts.joined(separator: ", "), privacy: .public)")
            return true
        } catch {
            self.error = error.localizedDescription
            Self.log.error("Saving the family policy: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    // MARK: For the Family tab

    /// Re-reads accounts, records, heartbeats and logins.
    func refresh() {
        guard Snapshot.directory == nil else { return }
        macAccounts = MacAccounts.current()
        var records: [String: FamilyRecord.Parsed] = [:]
        var beats: [String: Heartbeat] = [:]
        var logins: [String: Date] = [:]
        for name in policy?.accounts ?? [] {
            records[name] = FamilyRecordFile(account: name).read()
            beats[name] = Heartbeat.read(FamilyPaths.heartbeat(for: name)).heartbeat
            logins[name] = LoginSessions.consoleLogin(for: name)
        }
        self.records = records
        heartbeats = beats
        loggedIn = logins
        crossCheck()
    }

    /// From an account that isn't locked (normally the parent's): if a
    /// locked account is logged in and ToneDown hasn't checked in there,
    /// say so in that account's record.
    private func crossCheck() {
        guard !isLockedAccount, let policy else { return }
        for name in policy.accounts where GapCheck.looksOff(beat: heartbeats[name], loggedInSince: loggedIn[name], now: Date()) {
            let key = "seen-off-\(name)"
            guard noted[key].map({ Date().timeIntervalSince($0) > 600 }) ?? true else { continue }
            noted[key] = Date()
            let record = FamilyRecord(kind: .notRunningSeenByParent, from: heartbeats[name]?.time ?? loggedIn[name])
            try? FamilyRecordFile(account: name).append(record)
            records[name] = FamilyRecordFile(account: name).read()
        }
    }

    /// User IDs of the other locked accounts, whose launch agent a removal
    /// should stop. This account's is left running so ToneDown isn't killed
    /// halfway; with the files gone, launchd won't start it again.
    var otherLockedUIDs: [Int] {
        if macAccounts.isEmpty { macAccounts = MacAccounts.current() }
        return (policy?.accounts ?? []).compactMap { name in macAccounts.first { $0.name == name }?.uid }
            .filter { $0 != Int(uid) }
    }

    func fullName(of name: String) -> String {
        macAccounts.first { $0.name == name }.map { $0.fullName.isEmpty ? $0.name : $0.fullName } ?? name
    }

    var problems: [AccountCheck.Problem] {
        AccountCheck.problems(chosen: chosenAccounts.sorted(), accounts: macAccounts)
    }

    var appIsInApplications: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path == FamilyPaths.app.path
    }

    /// Records for `name` the parent hasn't seen, newest first, and the rest.
    func notes(for name: String) -> (new: [FamilyRecord], earlier: [FamilyRecord]) {
        let entries = (records[name]?.entries ?? []).filter(\.record.isShown)
        let seen = policy?.seen[name] ?? 0
        let new = entries.filter { $0.end > seen }.map(\.record).reversed()
        let earlier = entries.filter { $0.end <= seen }.map(\.record).reversed()
        return (Array(new), Array(earlier.prefix(30)))
    }

    /// One line on how ToneDown is doing in `name`'s account.
    func status(of name: String) -> String {
        let beat = heartbeats[name]
        if GapCheck.looksOff(beat: beat, loggedInSince: loggedIn[name], now: Date()) {
            return "Logged in, but ToneDown isn't running"
        }
        guard let beat else { return loggedIn[name] == nil ? "Hasn't run there yet" : "Starting…" }
        if beat.ending == nil || beat.ending == .quitWhileLocked, Date().timeIntervalSince(beat.time) < 90 {
            return beat.permission ? beat.status : "Waiting for System Audio Recording"
        }
        return "Last ran \(beat.time.formatted(.relative(presentation: .named)))"
    }

    // MARK: Previews

    func preview(policy: FamilyPolicy?, locked: Bool, unlockedBy: String?, accounts: [MacAccount],
                 chosen: Set<String>? = nil, records: [String: [FamilyRecord]] = [:], seen: Int = 0,
                 notice: String? = nil, discarded: Bool = false, pending: ToneDownSettings? = nil) {
        self.notice = notice
        loaded = policy.map(FamilyPolicy.Loaded.policy) ?? .none
        isLockedAccount = locked
        isUnlocked = unlockedBy != nil
        self.unlockedBy = unlockedBy
        discardNotice = discarded ? Self.discardMessage : nil
        pendingSettings = pending
        markNotesRead = false
        macAccounts = accounts
        chosenAccounts = chosen ?? Set(policy?.accounts ?? [])
        var parsed: [String: FamilyRecord.Parsed] = [:]
        var withSeen = policy
        for (name, list) in records {
            var data = Data()
            for record in list { data.append(record.line()) }
            let result = FamilyRecord.parse(data)
            parsed[name] = result
            if seen > 0, let end = result.entries.prefix(seen).last?.end { withSeen?.seen[name] = end }
        }
        loaded = withSeen.map(FamilyPolicy.Loaded.policy) ?? .none
        self.records = parsed
        heartbeats = [:]
        loggedIn = [:]
    }
}

/// Notices changes to ToneDown's preferences made from outside ToneDown,
/// such as `defaults write dev.tonedown.ToneDown filteringEnabled -bool false`.
/// In a locked account ToneDown never writes these keys and ignores what is
/// in them, so any change came from outside. This is only for the record.
@MainActor
private final class PreferenceWatcher {
    private static let keys = ["filteringEnabled", "settings.v1"]
    private var last: [String: Data] = [:]

    init() { last = Self.snapshot() }

    /// The keys that changed since the last call.
    func changes() -> [String] {
        CFPreferencesAppSynchronize(kCFPreferencesCurrentApplication)
        let now = Self.snapshot()
        defer { last = now }
        return Self.keys.filter { now[$0] != last[$0] }
    }

    private static func snapshot() -> [String: Data] {
        var values: [String: Data] = [:]
        for key in keys {
            if let value = UserDefaults.standard.object(forKey: key) {
                values[key] = (try? PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)) ?? Data()
            }
        }
        return values
    }
}
