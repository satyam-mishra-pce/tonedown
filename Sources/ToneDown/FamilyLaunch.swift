import AppKit
import ToneDownKit

/// Decides, before anything else starts, whether this copy of ToneDown
/// should run, so there is only ever one ToneDown per login session.
///
/// - The launch agent starts ToneDown (with `--family-agent`) at every
///   login, in every account. In an account that isn't locked it exits at
///   once with status 0, which launchd's KeepAlive leaves alone.
/// - In a locked account the agent's copy is the one that runs. Any other
///   copy (the login item, `open`, a double-click) asks launchd to start the
///   agent's copy and exits, unless the agent is off, in which case it notes
///   that, tries to turn the agent back on, and runs itself if it can't.
/// - The agent's copy quits any other copy already running in the session,
///   for example one that was running before the parent locked ToneDown.
@MainActor
enum FamilyLaunch {
    private static let log = Log("family")

    static func run() {
        guard Snapshot.directory == nil, !SelfTest.isRunning, !LookupTest.isRunning,
              SelfTest.syncReport == nil else { return }
        let family = FamilyModel.shared
        if family.isAgentInstance {
            guard family.isLockedAccount else {
                log.notice("Launch agent: \(family.account, privacy: .public) isn't locked; exiting")
                exit(0)
            }
            quitOtherCopies()
            return
        }
        guard family.isLockedAccount else { return }
        var status = LaunchAgentStatus.current(uid: family.uid)
        // Just after login the login item can start before launchd has
        // loaded the agent. Give it a few seconds before calling it off.
        if status == .notLoaded,
           let login = LoginSessions.consoleLogin(for: family.account), Date().timeIntervalSince(login) < 90 {
            for _ in 0..<10 where status == .notLoaded {
                usleep(500_000)
                status = LaunchAgentStatus.current(uid: family.uid)
            }
        }
        switch status {
        case .loaded:
            log.notice("Locked account: leaving it to the launch agent's copy")
            LaunchAgentStatus.kickstart(uid: family.uid)
            exit(0)
        case .missing:
            // Nothing else will keep ToneDown running; this copy does.
            family.noteOnce("agent-missing", FamilyRecord(kind: .agentMissing))
        case .disabled, .notLoaded:
            let restored = LaunchAgentStatus.restore(uid: family.uid)
            family.noteOnce("agent-off", FamilyRecord(kind: .agentOff, detail: restored
                ? "ToneDown turned it back on." : "ToneDown couldn't turn it back on."))
            if restored {
                LaunchAgentStatus.kickstart(uid: family.uid)
                exit(0)
            }
        }
    }

    /// Quits other ToneDown copies in this session and waits up to three
    /// seconds for them, then force quits what's left.
    private static func quitOtherCopies() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != getpid() }
        guard !others.isEmpty else { return }
        log.notice("Launch agent: quitting \(others.count, privacy: .public) other ToneDown copy or copies")
        // Tell them it's a handover, so they don't note it as a quit.
        DistributedNotificationCenter.default().postNotificationName(
            FamilyModel.handoverNotification, object: nil, userInfo: nil, deliverImmediately: true)
        usleep(300_000)
        for app in others { app.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, others.contains(where: { kill($0.processIdentifier, 0) == 0 }) {
            usleep(100_000)
        }
        for app in others where kill(app.processIdentifier, 0) == 0 { app.forceTerminate() }
    }
}
