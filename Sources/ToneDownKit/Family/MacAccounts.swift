import Foundation

/// A person's account on this Mac.
public struct MacAccount: Equatable, Sendable, Identifiable, Hashable {
    public var name: String
    public var fullName: String
    public var uid: Int
    public var isAdmin: Bool
    public var id: String { name }

    public init(name: String, fullName: String, uid: Int, isAdmin: Bool) {
        self.name = name
        self.fullName = fullName
        self.uid = uid
        self.isAdmin = isAdmin
    }

    public var displayName: String { fullName.isEmpty || fullName == name ? name : "\(fullName) (\(name))" }
}

/// Lists the Mac's people accounts with `dscl`, and asks `dsmemberutil`
/// which are administrators.
public enum MacAccounts {
    /// Parses `dscl . -list /Users UniqueID`: a name and a number per line.
    public static func parseIDs(_ output: String) -> [(name: String, uid: Int)] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2, let uid = Int(parts[parts.count - 1]) else { return nil }
            return (String(parts[0]), uid)
        }
    }

    /// Parses `dscl . -list /Users RealName`: a name, spaces, then the full
    /// name, which may have spaces of its own.
    public static func parseRealNames(_ output: String) -> [String: String] {
        var names: [String: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            guard let space = line.firstIndex(where: \.isWhitespace) else { continue }
            let name = String(line[..<space])
            names[name] = line[space...].trimmingCharacters(in: .whitespaces)
        }
        return names
    }

    /// People's accounts: user IDs from 501 up, without macOS's own
    /// underscore accounts, sorted by full name.
    public static func people(ids: [(name: String, uid: Int)], realNames: [String: String],
                              isAdmin: (String) -> Bool) -> [MacAccount] {
        ids.filter { $0.uid >= 501 && !$0.name.hasPrefix("_") }
            .map { MacAccount(name: $0.name, fullName: realNames[$0.name] ?? "", uid: $0.uid, isAdmin: isAdmin($0.name)) }
            .sorted { ($0.fullName.isEmpty ? $0.name : $0.fullName).localizedStandardCompare($1.fullName.isEmpty ? $1.name : $1.fullName) == .orderedAscending }
    }

    /// The accounts on this Mac. Runs dscl and dsmemberutil.
    public static func current() -> [MacAccount] {
        let ids = parseIDs(run("/usr/bin/dscl", [".", "-list", "/Users", "UniqueID"]))
        let realNames = parseRealNames(run("/usr/bin/dscl", [".", "-list", "/Users", "RealName"]))
        return people(ids: ids, realNames: realNames, isAdmin: isAdmin)
    }

    /// Asks Directory Services, which also counts nested group membership.
    public static func isAdmin(_ name: String) -> Bool {
        parseMembership(run("/usr/bin/dsmemberutil", ["checkmembership", "-U", name, "-G", "admin"]))
    }

    /// "user is a member of the group" or "user is not a member of the group".
    public static func parseMembership(_ output: String) -> Bool {
        let text = output.lowercased()
        return text.contains("is a member") && !text.contains("not a member")
    }

    /// The short name for what someone typed: a short name or a full name.
    public static func shortName(for typed: String, in accounts: [MacAccount]) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespaces)
        if accounts.contains(where: { $0.name == trimmed }) { return trimmed }
        return accounts.first { $0.fullName.caseInsensitiveCompare(trimmed) == .orderedSame }?.name ?? trimmed
    }

    static func run(_ tool: String, _ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        } catch {
            return ""
        }
    }
}

/// Whether the chosen accounts can be locked.
public enum AccountCheck {
    public enum Problem: Equatable, Sendable {
        case noneChosen
        /// An administrator can undo anything ToneDown does, so locking one
        /// would be pretend. Setup refuses until it is a standard account.
        case administrator(MacAccount)
        /// The account isn't on this Mac any more.
        case unknown(String)
    }

    public static func problems(chosen: [String], accounts: [MacAccount]) -> [Problem] {
        guard !chosen.isEmpty else { return [.noneChosen] }
        return chosen.compactMap { name in
            guard let account = accounts.first(where: { $0.name == name }) else { return .unknown(name) }
            return account.isAdmin ? .administrator(account) : nil
        }
    }

    /// What the parent reads for each problem.
    public static func explanation(_ problem: Problem) -> String {
        switch problem {
        case .noneChosen:
            return "Choose the account or accounts to lock."
        case .administrator(let account):
            return "\(account.fullName.isEmpty ? account.name : account.fullName) is an administrator, who could undo the lock. Make it a standard account first: open System Settings > Users & Groups, click the info button next to the account and turn off \"Allow this user to administer this computer\". macOS asks for your password and may need you to restart."
        case .unknown(let name):
            return "There's no account called \(name) on this Mac any more."
        }
    }
}
