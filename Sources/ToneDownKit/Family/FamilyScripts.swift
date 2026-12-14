import Foundation

/// The shell scripts family setup runs as root, through `PrivilegedShell`.
/// File contents travel inside the script as base64, so nothing is staged in
/// a folder the child's account could write to between the prompt and the copy.
public enum FamilyScripts {
    /// The launch agent. launchd loads it in every account's login session.
    /// A short shell gate starts ToneDown only in accounts the policy locks
    /// (or when the policy can't be read, so ToneDown decides); elsewhere it
    /// exits 0 and ToneDown never launches. ToneDown checks again itself.
    ///
    /// - KeepAlive with SuccessfulExit false: launchd starts ToneDown again
    ///   after it crashes, is killed, or exits non-zero. A locked ToneDown
    ///   exits non-zero when it is quit (except at logout), so quitting brings
    ///   it back too.
    /// - ThrottleInterval 5: at most one start every 5 seconds, so a crash on
    ///   launch can't spin.
    public static func launchAgentPlist(executable: String = FamilyPaths.appExecutable.path,
                                        policy: String = FamilyPaths.policy.path) -> Data {
        let plist: [String: Any] = [
            "Label": FamilyPaths.agentLabel,
            "ProgramArguments": ["/bin/sh", "-c", agentGate(executable: executable, policy: policy)],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ThrottleInterval": 5,
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }

    /// The agent's shell gate: exec ToneDown if this account is in the
    /// policy's `accounts`, or if the policy exists but plutil can't read it.
    public static func agentGate(executable: String, policy: String) -> String {
        let q = PrivilegedShell.quoted
        return [
            "p=\(q(policy))",
            "[ -e \"$p\" ] || exit 0",
            "u=$(/usr/bin/id -un)",
            "if a=$(/usr/bin/plutil -extract accounts json -o - \"$p\" 2>/dev/null); then",
            "  case \"$a\" in *\"\\\"$u\\\"\"*) ;; *) exit 0 ;; esac",
            "fi",
            "exec \(q(executable)) \(FamilyPaths.agentArgument)",
        ].joined(separator: "\n")
    }

    /// Writes the policy, makes each account's record and heartbeat, installs
    /// the launch agent and starts it in any locked account that is logged in
    /// right now. Safe to run again: later saves use it too.
    public static func lock(policy: Data, accounts: [(name: String, uid: Int)],
                            folder: URL = FamilyPaths.folder, agent: URL = FamilyPaths.agent,
                            agentPlist: Data = launchAgentPlist()) -> String {
        let q = PrivilegedShell.quoted
        let parent = folder.deletingLastPathComponent().path
        var lines = [
            "set -e",
            "umask 022",
            // Root-owned folders; replace anything planted in their place.
            "for d in \(q(parent)) \(q(folder.path)); do",
            "  if [ -L \"$d\" ] || { [ -e \"$d\" ] && [ ! -d \"$d\" ]; }; then rm -f \"$d\"; fi",
            "  mkdir -p \"$d\"; chown root:wheel \"$d\"; chmod 755 \"$d\"",
            "done",
            writeFile(policy, to: folder.appendingPathComponent("policy.json").path, mode: "644"),
        ]
        for account in accounts {
            let record = q(FamilyPaths.record(for: account.name, in: folder).path)
            let heartbeat = q(FamilyPaths.heartbeat(for: account.name, in: folder).path)
            lines += [
                // The record: root:wheel 666, append-only. Clear the flag first
                // so chown and chmod work on an existing record.
                "if [ -L \(record) ]; then rm -f \(record); fi",
                "if [ -e \(record) ]; then chflags nosappnd \(record); else : > \(record); fi",
                "chown root:wheel \(record); chmod 666 \(record); chflags sappnd \(record)",
                // The heartbeat: owned by the account so ToneDown there can rewrite it.
                "if [ -L \(heartbeat) ]; then rm -f \(heartbeat); fi",
                "[ -f \(heartbeat) ] || : > \(heartbeat)",
                "chown \(account.uid):staff \(heartbeat); chmod 644 \(heartbeat)",
            ]
        }
        lines.append(writeFile(agentPlist, to: agent.path, mode: "644"))
        // Start the agent in locked accounts that are logged in now. Others
        // get it at their next login. In an account that was logged in
        // before it was locked, the agent is already loaded but its gate
        // exited at login, so kickstart it (a no-op if it's running).
        for account in accounts {
            let domain = "gui/\(account.uid)"
            let job = "\(domain)/\(FamilyPaths.agentLabel)"
            lines.append("if launchctl print \(domain) >/dev/null 2>&1; then launchctl enable \(job) || true; launchctl print \(job) >/dev/null 2>&1 || launchctl bootstrap \(domain) \(q(agent.path)) || true; launchctl kickstart \(job) || true; fi")
        }
        return lines.joined(separator: "\n")
    }

    /// Takes off everything `lock` put on the Mac. `stopIn` are the user IDs
    /// whose running agent should be stopped; leave out the account that runs
    /// this, so ToneDown isn't killed halfway through.
    public static func remove(stopIn uids: [Int], folder: URL = FamilyPaths.folder,
                              agent: URL = FamilyPaths.agent) -> String {
        let q = PrivilegedShell.quoted
        let parent = folder.deletingLastPathComponent().path
        var lines = [
            "rm -f \(q(agent.path))",
            "if [ -d \(q(folder.path)) ]; then chflags -R nosappnd \(q(folder.path)); fi",
            "rm -rf \(q(folder.path))",
            "rmdir \(q(parent)) 2>/dev/null || true",
        ]
        for uid in uids {
            lines.append("launchctl bootout gui/\(uid)/\(FamilyPaths.agentLabel) 2>/dev/null || true")
        }
        return lines.joined(separator: "\n")
    }

    static func writeFile(_ data: Data, to path: String, mode: String) -> String {
        let q = PrivilegedShell.quoted
        let temporary = q(path + ".new")
        return [
            "rm -f \(temporary)",
            "printf '%s' \(q(data.base64EncodedString())) | /usr/bin/base64 -D > \(temporary)",
            "chown root:wheel \(temporary); chmod \(mode) \(temporary)",
            "mv -f \(temporary) \(q(path))",
        ].joined(separator: "\n")
    }
}

/// The launch agent as this account's launchd sees it.
public enum LaunchAgentStatus: Equatable, Sendable {
    case loaded
    /// The file is there but the agent isn't loaded in this session.
    case notLoaded
    /// `launchctl disable` was used on it in this account.
    case disabled
    /// /Library/LaunchAgents has no file for it.
    case missing

    public static func current(uid: uid_t = getuid()) -> LaunchAgentStatus {
        guard FileManager.default.fileExists(atPath: FamilyPaths.agent.path) else { return .missing }
        let domain = "gui/\(uid)"
        if parseDisabled(launchctl(["print-disabled", domain]).output) { return .disabled }
        return launchctl(["print", "\(domain)/\(FamilyPaths.agentLabel)"]).status == 0 ? .loaded : .notLoaded
    }

    /// Finds `"dev.tonedown.family" => disabled` (or `=> true` on older
    /// macOS) in `launchctl print-disabled`.
    public static func parseDisabled(_ output: String, label: String = FamilyPaths.agentLabel) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            line.contains("\"\(label)\"") && (line.contains("=> disabled") || line.contains("=> true"))
        }
    }

    /// Turns the agent back on in this account and loads it. A standard
    /// account may do this in its own login session.
    @discardableResult
    public static func restore(uid: uid_t = getuid()) -> Bool {
        let domain = "gui/\(uid)"
        _ = launchctl(["enable", "\(domain)/\(FamilyPaths.agentLabel)"])
        if launchctl(["print", "\(domain)/\(FamilyPaths.agentLabel)"]).status == 0 { return true }
        _ = launchctl(["bootstrap", domain, FamilyPaths.agent.path])
        return current(uid: uid) == .loaded
    }

    /// Asks launchd to start the agent if it isn't running.
    public static func kickstart(uid: uid_t = getuid()) {
        _ = launchctl(["kickstart", "gui/\(uid)/\(FamilyPaths.agentLabel)"])
    }

    static func launchctl(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}

/// When accounts logged in, from utmpx.
public enum LoginSessions {
    /// When `account`'s current console session started, or nil if it isn't logged in.
    public static func consoleLogin(for account: String) -> Date? {
        var latest: Date?
        setutxent()
        defer { endutxent() }
        while let entry = getutxent() {
            guard entry.pointee.ut_type == USER_PROCESS else { continue }
            let user = withUnsafeBytes(of: entry.pointee.ut_user) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let line = withUnsafeBytes(of: entry.pointee.ut_line) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard user == account, line == "console" else { continue }
            let time = Date(timeIntervalSince1970: Double(entry.pointee.ut_tv.tv_sec))
            if latest.map({ time > $0 }) ?? true { latest = time }
        }
        return latest
    }
}
