import Foundation

/// Family setup: what a parent locked, for which accounts.
///
/// This is a deterrent, not a security boundary. The policy lives in a
/// root-owned file that a standard account can read but not change, so a
/// child can't unlock ToneDown by editing their own preferences
/// (`defaults write dev.tonedown.ToneDown …`) or anything in their home
/// folder. Anyone with an administrator's password, or who can start the Mac
/// some other way, can still undo it. README.md, "Family setup", lists what it
/// doesn't stop.
public struct FamilyPolicy: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public var version = FamilyPolicy.currentVersion
    /// Short names of the locked accounts.
    public var accounts: [String]
    /// The settings every locked account runs with. They replace the
    /// account's own settings; filtering is always on.
    public var settings: ToneDownSettings
    /// Whether the audio driver was installed when the parent locked
    /// ToneDown, so its absence later is worth a note.
    public var expectsDriver: Bool
    /// How many bytes of each account's record the parent has already seen.
    /// "While you were away" shows what comes after.
    public var seen: [String: UInt64]
    public var changed: Date
    /// The administrator who approved the last save, as far as ToneDown
    /// knows (macOS doesn't always say who it was).
    public var changedBy: String
    /// The licence, so every locked account on this Mac runs as licensed
    /// (see FamilyLicence).
    public var licence: StoredLicence?

    public init(accounts: [String], settings: ToneDownSettings, expectsDriver: Bool,
                seen: [String: UInt64] = [:], changed: Date = Date(), changedBy: String,
                licence: StoredLicence? = nil) {
        self.accounts = accounts
        self.settings = settings
        self.expectsDriver = expectsDriver
        self.seen = seen
        self.changed = changed
        self.changedBy = changedBy
        self.licence = licence
    }

    public func locks(_ account: String) -> Bool { accounts.contains(account) }

    /// Saving `next` over this policy changes what's locked or how, which
    /// needs a licence. Marking notes as read and adding a licence don't.
    public func changesLock(_ next: FamilyPolicy) -> Bool {
        next.accounts.sorted() != accounts.sorted() || next.settings != settings
    }

    /// The policy to save after a parent's unlock, or nil when nothing
    /// changed and the Lock button should lock without asking.
    ///
    /// - Parameters:
    ///   - settings: the locked settings as they are now, nil if unchanged.
    ///   - recordLengths: each account's record length as the parent saw it.
    ///   - markRead: the parent asked to mark the notes as read.
    ///   - licence: a licence entered since the last save, nil to keep the
    ///     saved one.
    ///
    /// Reading the notes isn't a change by itself. They're marked as read
    /// with any save, or on their own when the parent asks.
    public func edited(accounts: [String], settings: ToneDownSettings?, recordLengths: [String: UInt64],
                       markRead: Bool, licence: StoredLicence? = nil) -> FamilyPolicy? {
        var next = self
        next.accounts = accounts.sorted()
        if let settings { next.settings = settings }
        if let licence { next.licence = licence }
        var seen = self.seen
        for name in Set(self.accounts).union(next.accounts) {
            if let length = recordLengths[name] { seen[name] = length }
        }
        guard next != self || (markRead && seen != self.seen) else { return nil }
        next.seen = seen
        return next
    }

    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> FamilyPolicy {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(FamilyPolicy.self, from: data)
    }

    public enum Loaded: Equatable, Sendable {
        /// No family setup on this Mac.
        case none
        case policy(FamilyPolicy)
        /// The file is there but can't be read. Only an administrator can
        /// change it, so this means a damaged file or a newer ToneDown.
        case unreadable(String)

        public var policy: FamilyPolicy? {
            if case .policy(let policy) = self { return policy }
            return nil
        }
    }

    public static func load(from url: URL = FamilyPaths.policy) -> Loaded {
        guard FileManager.default.fileExists(atPath: url.path) else { return .none }
        do {
            return .policy(try decode(Data(contentsOf: url)))
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }
}

/// Where family setup keeps its files. Everything here is written by root;
/// see `FamilyScripts`.
public enum FamilyPaths {
    /// root:wheel 755. A standard account can read in here but can't create,
    /// rename or delete anything.
    public static let folder = URL(fileURLWithPath: "/Library/Application Support/ToneDown/Family")
    /// The parent folder ToneDown creates in /Library/Application Support.
    public static let supportFolder = URL(fileURLWithPath: "/Library/Application Support/ToneDown")
    /// root:wheel 644.
    public static var policy: URL { folder.appendingPathComponent("policy.json") }

    /// The account's tamper record: root:wheel 666 with the system
    /// append-only flag (`chflags sappnd`). Anyone can add lines; only root
    /// can shorten or delete it.
    public static func record(for account: String, in folder: URL = folder) -> URL {
        folder.appendingPathComponent("\(account).log")
    }

    /// The account's heartbeat: owned by the account, 644, rewritten every
    /// 30 seconds while ToneDown runs there. The account can change what it
    /// says but can't delete it.
    public static func heartbeat(for account: String, in folder: URL = folder) -> URL {
        folder.appendingPathComponent("\(account).heartbeat")
    }

    public static let agentLabel = "dev.tonedown.family"
    /// root:wheel 644. Loaded in every account's login session; ToneDown
    /// exits straight away in accounts that aren't locked.
    public static let agent = URL(fileURLWithPath: "/Library/LaunchAgents/\(agentLabel).plist")
    /// The copy family setup runs. A standard account can't delete or change
    /// an app an administrator put in /Applications.
    public static let app = URL(fileURLWithPath: "/Applications/ToneDown.app")
    public static var appExecutable: URL { app.appendingPathComponent("Contents/MacOS/ToneDown") }
    /// The argument the launch agent passes, so ToneDown knows launchd started it.
    public static let agentArgument = "--family-agent"
}

/// What an account runs with once family setup is taken into account.
public struct EffectiveSettings: Equatable, Sendable {
    public var settings: ToneDownSettings
    public var filtering: Bool
    /// True when a policy locks this account.
    public var locked: Bool

    public init(settings: ToneDownSettings, filtering: Bool, locked: Bool) {
        self.settings = settings
        self.filtering = filtering
        self.locked = locked
    }
}

public enum SettingsPrecedence {
    /// Locked values win: in a locked account the policy's settings replace
    /// the account's own and filtering is on, whatever the account's
    /// preferences say. Other accounts keep their own.
    public static func resolve(policy: FamilyPolicy?, account: String,
                               user: ToneDownSettings, userFiltering: Bool) -> EffectiveSettings {
        guard let policy, policy.locks(account) else {
            return EffectiveSettings(settings: user, filtering: userFiltering, locked: false)
        }
        return EffectiveSettings(settings: policy.settings, filtering: true, locked: true)
    }
}
