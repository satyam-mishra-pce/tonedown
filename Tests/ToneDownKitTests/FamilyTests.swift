import Foundation
import Testing
@testable import ToneDownKit

@Suite struct SettingsPrecedenceTests {
    func policy(accounts: [String]) -> FamilyPolicy {
        var locked = ToneDownSettings()
        locked.mode = .silence
        locked.customWords = ["frick*"]
        locked.excludedBundleIDs = []
        return FamilyPolicy(accounts: accounts, settings: locked, expectsDriver: false, changedBy: "parent")
    }

    @Test func lockedValuesWinInALockedAccount() {
        var own = ToneDownSettings()
        own.mode = .beep
        own.excludedBundleIDs = ["com.google.Chrome"]
        let result = SettingsPrecedence.resolve(policy: policy(accounts: ["kid"]), account: "kid",
                                                user: own, userFiltering: false)
        #expect(result.locked)
        #expect(result.filtering, "filtering is on whatever the account's own preference says")
        #expect(result.settings.mode == .silence)
        #expect(result.settings.customWords == ["frick*"])
        #expect(result.settings.excludedBundleIDs.isEmpty, "the child's skipped apps don't survive the lock")
    }

    @Test func otherAccountsKeepTheirOwn() {
        var own = ToneDownSettings()
        own.mode = .beep
        let result = SettingsPrecedence.resolve(policy: policy(accounts: ["kid"]), account: "parent",
                                                user: own, userFiltering: false)
        #expect(!result.locked)
        #expect(!result.filtering)
        #expect(result.settings == own)
    }

    @Test func noPolicyMeansNoLock() {
        let own = ToneDownSettings()
        let result = SettingsPrecedence.resolve(policy: nil, account: "kid", user: own, userFiltering: true)
        #expect(!result.locked)
        #expect(result.settings == own)
    }

    @Test func policyRoundTripsAndToleratesMissingSettings() throws {
        let original = policy(accounts: ["kid", "kid2"])
        let decoded = try FamilyPolicy.decode(original.encoded())
        #expect(decoded.accounts == ["kid", "kid2"])
        #expect(decoded.settings == original.settings)

        // A policy whose settings were saved by an older build still loads.
        let json = #"{"version":1,"accounts":["kid"],"settings":{"mode":"silence"},"expectsDriver":true,"seen":{},"changed":"2026-12-12T10:00:00Z","changedBy":"parent"}"#
        let old = try FamilyPolicy.decode(Data(json.utf8))
        #expect(old.settings.mode == .silence)
        #expect(old.settings.categories == ProfanityCategory.defaultEnabled)
    }

    @Test func loadReportsMissingAndDamagedFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("policy.json")
        #expect(FamilyPolicy.load(from: url) == .none)
        try Data("not json".utf8).write(to: url)
        if case .unreadable = FamilyPolicy.load(from: url) {} else { Issue.record("expected unreadable") }
        try policy(accounts: ["kid"]).encoded().write(to: url)
        #expect(FamilyPolicy.load(from: url).policy?.accounts == ["kid"])
    }
}

@Suite struct FamilyRecordTests {
    let time = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func oneJSONObjectPerLine() throws {
        let record = FamilyRecord(time: time, kind: .blocked, detail: "turn filtering off")
        let line = record.line()
        #expect(line.last == 0x0A)
        #expect(line.dropLast().contains(0x0A) == false)
        let text = String(decoding: line, as: UTF8.self)
        #expect(text == #"{"detail":"turn filtering off","kind":"blocked","time":"2027-01-15T08:00:00Z"}"# + "\n")
    }

    @Test func parsesRecordsAndSkipsJunk() {
        var data = Data()
        data.append(FamilyRecord(time: time, kind: .quit).line())
        data.append(Data("someone typed this\n\n".utf8))
        data.append(FamilyRecord(time: time, kind: .notRunning, from: time, to: time.addingTimeInterval(600), seconds: 600).line())
        data.append(Data(#"{"kind":"fromTheFuture","time":"2027-01-15T08:00:00Z"}"#.utf8))  // no newline at the end
        let parsed = FamilyRecord.parse(data)
        #expect(parsed.entries.map(\.record.kind) == [.quit, .notRunning, .other])
        #expect(parsed.unreadable == 1)
        #expect(parsed.length == UInt64(data.count))
        #expect(parsed.entries.last?.end == UInt64(data.count))
        // Offsets mark the end of each line, for "seen" bookkeeping.
        #expect(parsed.entries[0].end == UInt64(FamilyRecord(time: time, kind: .quit).line().count))
    }

    @Test func summariesSayWhatHappened() {
        let utc = TimeZone(identifier: "UTC")!
        let gap = FamilyRecord(time: time, kind: .notRunning, from: time, to: time.addingTimeInterval(1500), seconds: 1500)
        let text = gap.summary(timeZone: utc)
        #expect(text.hasPrefix("ToneDown wasn't running from "))
        #expect(text.contains("25 minutes of it with the Mac awake"))
        #expect(FamilyRecord(kind: .blocked, detail: "quit ToneDown").summary() == "Someone tried to quit ToneDown while it was locked.")
        #expect(FamilyRecord.duration(59) == "59 seconds")
        #expect(FamilyRecord.duration(3660) == "1 hour 1 minute")
        #expect(FamilyRecord.duration(7200) == "2 hours")
    }

    @Test func appendsWithAppendOnlySemantics() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = FamilyRecordFile(url: url)
        try file.append(FamilyRecord(time: time, kind: .quit))
        try file.append(FamilyRecord(time: time, kind: .permissionMissing))
        #expect(file.read().entries.map(\.record.kind) == [.quit, .permissionMissing])
        #expect(!file.isAppendOnly)
        // A missing record isn't created: only root makes them.
        let missing = FamilyRecordFile(url: url.appendingPathExtension("missing"))
        #expect(throws: FamilyRecordFile.WriteError.self) { try missing.append(FamilyRecord(kind: .quit)) }
    }
}

@Suite struct GapCheckTests {
    let login = Date(timeIntervalSince1970: 1_800_000_000)

    func beat(at offset: Double, awake: Double, boot: String = "A", ending: Heartbeat.Ending? = nil) -> Heartbeat {
        Heartbeat(time: login.addingTimeInterval(offset), boot: boot, awake: awake, pid: 1, version: "1",
                  ending: ending, status: "Filtering", permission: true)
    }

    func clock(at offset: Double, awake: Double, boot: String = "A") -> ClockReading {
        ClockReading(now: login.addingTimeInterval(offset), boot: boot, awake: awake,
                     bootTime: login.addingTimeInterval(-60))
    }

    @Test func aQuickRestartAfterAKillIsAQuitNotAGap() {
        // Killed, and launchd started it again 6 seconds later.
        let records = GapCheck.check(previous: beat(at: 600, awake: 1000), clock: clock(at: 636, awake: 1036),
                                     loginTime: login)
        #expect(records.map(\.kind) == [.quit])
        #expect(records.first?.detail?.contains("killed") == true)
    }

    @Test func aQuitAlreadyRecordedIsntRecordedTwice() {
        let previous = beat(at: 600, awake: 1000, ending: .quitWhileLocked)
        #expect(GapCheck.check(previous: previous, clock: clock(at: 606, awake: 1006), loginTime: login).isEmpty)
        // ...but if nothing started it again for a while, that's a gap.
        let late = GapCheck.check(previous: previous, clock: clock(at: 1600, awake: 2000), loginTime: login)
        #expect(late.map(\.kind) == [.notRunning])
    }

    @Test func itsOwnRestartIsClean() {
        let previous = beat(at: 600, awake: 1000, ending: .restart)
        #expect(GapCheck.check(previous: previous, clock: clock(at: 605, awake: 1005), loginTime: login).isEmpty)
    }

    @Test func awakeTimeWithoutHeartbeatsIsAGap() {
        let records = GapCheck.check(previous: beat(at: 600, awake: 1000), clock: clock(at: 1800, awake: 2200),
                                     loginTime: login)
        #expect(records.count == 1)
        #expect(records[0].kind == .notRunning)
        #expect(records[0].seconds == 1200)
        #expect(records[0].from == login.addingTimeInterval(600))
        #expect(records[0].to == login.addingTimeInterval(1800))
    }

    @Test func sleepDoesntCount() {
        // An hour passed on the wall clock, but the Mac slept for all but a minute of it.
        let records = GapCheck.check(previous: beat(at: 600, awake: 1000), clock: clock(at: 4200, awake: 1060),
                                     loginTime: login)
        #expect(!records.contains { $0.kind == .notRunning })
    }

    @Test func aCleanLogoutOnlyCountsFromTheNextLogin() {
        let previous = beat(at: -7200, awake: 500, ending: .logout)
        #expect(GapCheck.check(previous: previous, clock: clock(at: 20, awake: 9000), loginTime: login).isEmpty)
        let late = GapCheck.check(previous: previous, clock: clock(at: 900, awake: 9900), loginTime: login)
        #expect(late.map(\.kind) == [.lateStart])
        #expect(late.first?.seconds == 900)
    }

    @Test func anUncleanStopBeforeARestartIsNotedButNotMeasured() {
        let previous = beat(at: -7200, awake: 500, boot: "A")
        let records = GapCheck.check(previous: previous, clock: clock(at: 15, awake: 80, boot: "B"), loginTime: login)
        #expect(records.map(\.kind) == [.stoppedBeforeRestart])
    }

    @Test func theFirstStartAfterSetupHasNothingToCompare() {
        // The child may have been logged in for hours before the parent locked ToneDown.
        #expect(GapCheck.check(previous: nil, clock: clock(at: 10, awake: 100), loginTime: login).isEmpty)
        #expect(GapCheck.check(previous: nil, clock: clock(at: 6000, awake: 6100), loginTime: login).isEmpty)
    }

    @Test func theParentsAccountSpotsAStoppedToneDown() {
        let now = login.addingTimeInterval(3600)
        // Not logged in: nothing to say.
        #expect(!GapCheck.looksOff(beat: nil, loggedInSince: nil, now: now))
        // Logged in and checking in.
        #expect(!GapCheck.looksOff(beat: beat(at: 3590, awake: 1), loggedInSince: login, now: now))
        // Logged in an hour, last check-in 20 minutes ago.
        #expect(GapCheck.looksOff(beat: beat(at: 2400, awake: 1), loggedInSince: login, now: now))
        // Logged in an hour and never checked in this session.
        #expect(GapCheck.looksOff(beat: beat(at: -9000, awake: 1, ending: .logout), loggedInSince: login, now: now))
        #expect(GapCheck.looksOff(beat: nil, loggedInSince: login, now: now))
        // Just logged in: give it a moment.
        #expect(!GapCheck.looksOff(beat: beat(at: -9000, awake: 1, ending: .logout), loggedInSince: login, now: login.addingTimeInterval(20)))
        // A parent quit it this session.
        #expect(!GapCheck.looksOff(beat: beat(at: 600, awake: 1, ending: .parentQuit), loggedInSince: login, now: now))
    }

    @Test func heartbeatReadsEmptyAndChangedFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).heartbeat")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(Heartbeat.read(url) == .empty)
        let beat = beat(at: 0, awake: 10)
        try Heartbeat.write(beat, to: url)
        #expect(Heartbeat.read(url).heartbeat == beat)
        try Data("{}".utf8).write(to: url)
        #expect(Heartbeat.read(url) == .unreadable)
        #expect(Heartbeat.read(url.appendingPathExtension("gone")) == .missing)
        #expect(Heartbeat.writeProblem(url) == nil)
        #expect(Heartbeat.writeProblem(url.appendingPathExtension("gone")) == ENOENT)
        // Not ours to read or write, as when setup's chown didn't happen.
        chmod(url.path, 0o000)
        #expect(Heartbeat.read(url) == .noAccess(EACCES))
        #expect(Heartbeat.writeProblem(url) == EACCES)
        chmod(url.path, 0o644)
    }

    @Test func heartbeatThatCantBeWrittenIsNotedOnceAndNotCalledEmptied() {
        let started = FamilyRecord(time: login, kind: .started)
        // A first start: empty is how setup leaves it.
        #expect(HeartbeatCheck.atStart(read: .empty, writeProblem: nil, history: []).isEmpty)
        // Started before and could write: someone emptied it.
        let emptied = HeartbeatCheck.atStart(read: .empty, writeProblem: nil, history: [started])
        #expect(emptied.count == 1 && emptied[0].detail?.contains("emptied") == true)

        // Permission denied: one honest note, not "emptied".
        let first = HeartbeatCheck.atStart(read: .empty, writeProblem: EACCES, history: [started])
        #expect(first.count == 1)
        #expect(first[0].kind == .heartbeatFailed)
        #expect(first[0].summary().contains("couldn't write"))
        #expect(first[0].summary().contains("Permission denied"))
        #expect(first[0].summary().contains("emptied") == false)
        // Every later start while it still fails: nothing new, and the
        // empty file isn't called emptied even once writing works again.
        let history = [started] + first + [FamilyRecord(kind: .started)]
        #expect(HeartbeatCheck.atStart(read: .empty, writeProblem: EACCES, history: history).isEmpty)
        #expect(HeartbeatCheck.atStart(read: .noAccess(EACCES), writeProblem: EACCES, history: history).isEmpty)
        #expect(HeartbeatCheck.atStart(read: .empty, writeProblem: nil, history: history).isEmpty)
        // After it worked again, a new failure is noted again.
        let recovered = history + [FamilyRecord(kind: .heartbeatRecovered)]
        #expect(!HeartbeatCheck.failing(in: recovered))
        #expect(HeartbeatCheck.atStart(read: .empty, writeProblem: EACCES, history: recovered).count == 1)
        // Can't be read: says so, rather than "missing".
        let unread = HeartbeatCheck.atStart(read: .noAccess(EACCES), writeProblem: nil, history: [started])
        #expect(unread.count == 1 && unread[0].summary().contains("couldn't read"))
        // Missing: noted once across starts too.
        let missing = HeartbeatCheck.atStart(read: .missing, writeProblem: ENOENT, history: [started])
        #expect(missing.count == 1 && missing[0].summary().contains("missing"))
        #expect(HeartbeatCheck.atStart(read: .missing, writeProblem: ENOENT, history: [started] + missing).isEmpty)
    }
}

@Suite struct AccountCheckTests {
    let ids = """
        _mbsetupuser             248
        daemon                   1
        nobody                   -2
        parent                   501
        kid                      502
        kid2                     503
        """
    let names = """
        _mbsetupuser             Setup User
        parent                   Sam Parent
        kid                      Alex Kid
        kid2                     Jo
        """

    func accounts(admins: Set<String>) -> [MacAccount] {
        MacAccounts.people(ids: MacAccounts.parseIDs(ids), realNames: MacAccounts.parseRealNames(names),
                           isAdmin: { admins.contains($0) })
    }

    @Test func listsPeopleNotSystemAccounts() {
        let list = accounts(admins: ["parent"])
        #expect(list.map(\.name) == ["kid", "kid2", "parent"])
        #expect(list.first { $0.name == "kid" }?.fullName == "Alex Kid")
        #expect(list.first { $0.name == "parent" }?.isAdmin == true)
        #expect(list.first { $0.name == "kid" }?.displayName == "Alex Kid (kid)")
    }

    @Test func refusesAdministrators() {
        let list = accounts(admins: ["parent", "kid"])
        let problems = AccountCheck.problems(chosen: ["kid", "kid2"], accounts: list)
        #expect(problems.count == 1)
        guard case .administrator(let account) = problems.first else { Issue.record("expected administrator"); return }
        #expect(account.name == "kid")
        #expect(AccountCheck.explanation(problems[0]).contains("System Settings > Users & Groups"))
    }

    @Test func acceptsStandardAccounts() {
        #expect(AccountCheck.problems(chosen: ["kid", "kid2"], accounts: accounts(admins: ["parent"])).isEmpty)
    }

    @Test func needsAChoiceAndAKnownAccount() {
        let list = accounts(admins: [])
        #expect(AccountCheck.problems(chosen: [], accounts: list) == [.noneChosen])
        #expect(AccountCheck.problems(chosen: ["gone"], accounts: list) == [.unknown("gone")])
    }

    @Test func membershipOutput() {
        #expect(MacAccounts.parseMembership("user is a member of the group\n"))
        #expect(!MacAccounts.parseMembership("user is not a member of the group\n"))
        #expect(!MacAccounts.parseMembership(""))
    }

    @Test func fullNamesResolveToShortNames() {
        let list = accounts(admins: ["parent"])
        #expect(MacAccounts.shortName(for: "Sam Parent", in: list) == "parent")
        #expect(MacAccounts.shortName(for: "sam parent", in: list) == "parent")
        #expect(MacAccounts.shortName(for: "parent", in: list) == "parent")
        #expect(MacAccounts.shortName(for: "someone", in: list) == "someone")
    }
}

@Suite struct FamilyScriptTests {
    @Test func launchAgentKeepsToneDownRunningWithoutSpinning() throws {
        let data = FamilyScripts.launchAgentPlist(executable: "/Applications/ToneDown.app/Contents/MacOS/ToneDown")
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "dev.tonedown.family")
        let arguments = try #require(plist["ProgramArguments"] as? [String])
        #expect(arguments.prefix(2) == ["/bin/sh", "-c"])
        #expect(arguments.last?.contains("exec '/Applications/ToneDown.app/Contents/MacOS/ToneDown' --family-agent") == true)
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect((plist["KeepAlive"] as? [String: Bool])?["SuccessfulExit"] == false)
        let throttle = try #require(plist["ThrottleInterval"] as? Int)
        #expect(throttle >= 5 && throttle <= 10)
        #expect(plist["LimitLoadToSessionType"] as? String == "Aqua")
    }

    /// Runs the agent's gate with a fake ToneDown that prints its arguments.
    func gate(policy: String?) throws -> String {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let app = folder.appendingPathComponent("Tone Down")
        try Data("#!/bin/sh\necho started \"$@\"\n".utf8).write(to: app)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.path)
        let policyURL = folder.appendingPathComponent("policy.json")
        if let policy { try Data(policy.utf8).write(to: policyURL) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", FamilyScripts.agentGate(executable: app.path, policy: policyURL.path)]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @Test func agentGateStartsToneDownOnlyInLockedAccounts() throws {
        let me = NSUserName()
        let locked = try FamilyPolicy(accounts: ["someone", me], settings: ToneDownSettings(), expectsDriver: false,
                                      changedBy: "parent").encoded()
        #expect(try gate(policy: String(decoding: locked, as: UTF8.self)) == "started --family-agent\n")
        // Named elsewhere in the policy (as the parent who saved it), but not locked.
        let other = try FamilyPolicy(accounts: ["\(me)2", "someone"], settings: ToneDownSettings(), expectsDriver: false,
                                     seen: ["someone": 4], changedBy: me).encoded()
        #expect(try gate(policy: String(decoding: other, as: UTF8.self)) == "")
        #expect(try gate(policy: nil) == "", "no policy, no ToneDown")
        // A policy plutil can't read: let ToneDown decide.
        #expect(try gate(policy: "{ not json") == "started --family-agent\n")
    }

    @Test func lockScriptMakesAppendOnlyRecords() {
        let script = FamilyScripts.lock(policy: Data("{}".utf8), accounts: [("kid", 502)])
        #expect(script.contains("chflags sappnd '/Library/Application Support/ToneDown/Family/kid.log'"))
        #expect(script.contains("chmod 666 '/Library/Application Support/ToneDown/Family/kid.log'"))
        #expect(script.contains("chown 502:staff '/Library/Application Support/ToneDown/Family/kid.heartbeat'"))
        #expect(script.contains("launchctl bootstrap gui/502 '/Library/LaunchAgents/dev.tonedown.family.plist'"))
        // An account logged in before it was locked has the agent loaded but not running.
        #expect(script.contains("launchctl kickstart gui/502/dev.tonedown.family"))
        #expect(script.contains("chown root:wheel"))
        #expect(script.hasPrefix("set -e"))
    }

    @Test func lockScriptRunsInAShell() throws {
        // Run the script as this user against a temporary folder, without the
        // root-only steps, to check the shell syntax and the base64 copy.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("ToneDown/Family")
        defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent().deletingLastPathComponent()) }
        let agent = folder.deletingLastPathComponent().appendingPathComponent("agent.plist")
        let policy = Data(#"{"it's":"quoted"}"#.utf8)
        let script = FamilyScripts.lock(policy: policy, accounts: [("kid", Int(getuid()))], folder: folder, agent: agent)
            .split(separator: "\n").map(String.init)
            .map { line in
                // chown/chflags need root; launchctl must not touch this session.
                line.replacingOccurrences(of: "chown ", with: ": ").replacingOccurrences(of: "chflags ", with: ": ")
                    .replacingOccurrences(of: "launchctl ", with: "false ")
            }
            .joined(separator: "\n")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(FileManager.default.contents(atPath: folder.appendingPathComponent("policy.json").path) == policy)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("kid.log").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("kid.heartbeat").path))
        #expect(FileManager.default.contents(atPath: agent.path) == FamilyScripts.launchAgentPlist())
    }

    @Test func removeScriptClearsTheFlagBeforeDeleting() {
        let script = FamilyScripts.remove(stopIn: [502])
        let clear = script.range(of: "chflags -R nosappnd")
        let delete = script.range(of: "rm -rf '/Library/Application Support/ToneDown/Family'")
        #expect(clear != nil && delete != nil)
        if let clear, let delete { #expect(clear.lowerBound < delete.lowerBound) }
        #expect(script.contains("launchctl bootout gui/502/dev.tonedown.family"))
        #expect(script.contains("rm -f '/Library/LaunchAgents/dev.tonedown.family.plist'"))
    }

    @Test func privilegedScriptAlwaysUsesTheSystemPrompt() {
        let script = PrivilegedShell.appleScript(command: "echo \"hi\"", prompt: "ToneDown wants \"this\"")
        #expect(script == #"do shell script "echo \"hi\"" with administrator privileges with prompt "ToneDown wants \"this\"""#)
        #expect(!script.contains("password"))
    }

    @Test func disabledAgentIsSpotted() {
        let output = """
            disabled services = {
            \t"com.apple.Siri.agent" => disabled
            \t"dev.tonedown.family" => disabled
            }
            """
        #expect(LaunchAgentStatus.parseDisabled(output))
        #expect(!LaunchAgentStatus.parseDisabled(output.replacingOccurrences(of: "family\" => disabled", with: "family\" => enabled")))
    }

    @Test func unlockOutcomes() {
        #expect(AdminAuthorization.outcome(for: errAuthorizationSuccess) == .approved(by: nil))
        #expect(AdminAuthorization.outcome(for: errAuthorizationCanceled) == .cancelled)
        #expect(AdminAuthorization.outcome(for: errAuthorizationDenied) == .refused)
        #expect(AdminAuthorization.outcome(for: errAuthorizationInternal) == .failed(errAuthorizationInternal))
    }

    @Test func unlockNotesSayWhatHappened() {
        #expect(FamilyRecord(kind: .unlockFailed).summary() == "Someone tried to unlock ToneDown, but no administrator approved it.")
        // Records from ToneDown's own password sheet still read as they did.
        #expect(FamilyRecord(kind: .unlockFailed, detail: "alex").summary().hasSuffix("(name typed: alex)."))
        #expect(FamilyRecord(kind: .unlocked).summary() == "Unlocked with an administrator's password.")
    }

    @Test func lockingWithNothingChangedSavesNothing() {
        let policy = FamilyPolicy(accounts: ["kid"], settings: ToneDownSettings(), expectsDriver: false,
                                  seen: ["kid": 10], changedBy: "parent")
        // Reading new notes alone isn't a change, so no prompt.
        #expect(policy.edited(accounts: ["kid"], settings: nil, recordLengths: ["kid": 50], markRead: false) == nil)
        #expect(policy.edited(accounts: ["kid"], settings: ToneDownSettings(), recordLengths: ["kid": 50],
                              markRead: false) == nil)
        // Nothing new to mark as read.
        #expect(policy.edited(accounts: ["kid"], settings: nil, recordLengths: ["kid": 10], markRead: true) == nil)
    }

    @Test func savingMarksTheNotesAsRead() {
        let policy = FamilyPolicy(accounts: ["kid"], settings: ToneDownSettings(), expectsDriver: false,
                                  seen: ["kid": 10], changedBy: "parent")
        var settings = ToneDownSettings()
        settings.beepVolume = 0.9
        let changed = policy.edited(accounts: ["kid"], settings: settings, recordLengths: ["kid": 50], markRead: false)
        #expect(changed?.settings.beepVolume == 0.9)
        #expect(changed?.seen["kid"] == 50)

        let read = policy.edited(accounts: ["kid"], settings: nil, recordLengths: ["kid": 50], markRead: true)
        #expect(read?.seen["kid"] == 50)
        #expect(read?.settings == policy.settings)

        let accounts = policy.edited(accounts: ["kid", "another"], settings: nil, recordLengths: [:], markRead: false)
        #expect(accounts?.accounts == ["another", "kid"])
    }
}
