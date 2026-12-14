import Foundation

/// One line of an account's tamper record: something the parent should
/// hear about. Stored as one JSON object per line, appended, never rewritten.
public struct FamilyRecord: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Someone tried to turn filtering off, change a setting, quit or
        /// remove ToneDown while it was locked. `detail` says which.
        case blocked
        /// macOS's administrator prompt for unlocking was cancelled or
        /// refused: no administrator approved. Records from before the
        /// system prompt have the name that was typed in `detail`.
        case unlockFailed
        /// An administrator unlocked ToneDown. `detail` is their name.
        case unlocked
        /// ToneDown's preferences were changed from outside ToneDown, for
        /// example with `defaults write`. They were ignored.
        case preferencesEdited
        /// ToneDown was quit or stopped while locked and launchd started it again.
        case quit
        /// ToneDown wasn't running from `from` to `to`; `seconds` is how much
        /// of that the Mac was awake.
        case notRunning
        /// ToneDown started `seconds` after the account logged in at `from`.
        case lateStart
        /// ToneDown stopped without quitting normally at `from` and the Mac
        /// restarted after that, so how long it was off isn't known.
        case stoppedBeforeRestart
        /// System Audio Recording isn't allowed in this account.
        case permissionMissing
        /// System Audio Recording was allowed before and isn't now.
        case permissionRevoked
        /// The launch agent file is missing from /Library/LaunchAgents.
        case agentMissing
        /// The launch agent was unloaded or disabled in this account. `detail`
        /// says whether ToneDown could turn it back on.
        case agentOff
        /// The audio driver that was there when the parent locked ToneDown is gone.
        case driverMissing
        /// Seen from the parent's account: the child was logged in and
        /// ToneDown hadn't checked in since `from`.
        case notRunningSeenByParent
        /// ToneDown couldn't read or write its heartbeat file. `detail` says
        /// which and why. Noted once until it works again.
        case heartbeatFailed
        /// ToneDown could write its heartbeat file again after a `heartbeatFailed`.
        case heartbeatRecovered
        /// ToneDown started. Not shown to the parent; it lets the next start
        /// tell an emptied heartbeat from a first run. Written at most every
        /// 10 minutes.
        case started
        /// A kind this version of ToneDown doesn't know.
        case other

        public init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = Kind(rawValue: raw) ?? .other
        }
    }

    public var time: Date
    public var kind: Kind
    public var detail: String?
    public var from: Date?
    public var to: Date?
    public var seconds: Double?

    public init(time: Date = Date(), kind: Kind, detail: String? = nil, from: Date? = nil, to: Date? = nil,
                seconds: Double? = nil) {
        self.time = time
        self.kind = kind
        self.detail = detail
        self.from = from
        self.to = to
        self.seconds = seconds
    }

    /// Whether the parent should treat this as a warning rather than a fact.
    public var isWarning: Bool { kind != .unlocked }

    /// Whether the parent's list shows it.
    public var isShown: Bool { kind != .started }

    /// One sentence for the "While you were away" list. Times are formatted
    /// by the caller's locale and time zone.
    public func summary(timeZone: TimeZone = .current) -> String {
        func clock(_ date: Date?) -> String {
            guard let date else { return "?" }
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.timeZone = timeZone
            return date.formatted(style)
        }
        switch kind {
        case .blocked:
            return "Someone tried to \(detail ?? "change ToneDown") while it was locked."
        case .unlockFailed:
            if let detail {
                return "Someone tried to unlock ToneDown with a name and password that aren't an administrator's (name typed: \(detail))."
            }
            return "Someone tried to unlock ToneDown, but no administrator approved it."
        case .unlocked:
            return "Unlocked with \(detail ?? "an administrator")'s password."
        case .preferencesEdited:
            return "ToneDown's preferences were changed outside ToneDown\(detail.map { " (\($0))" } ?? ""). The locked settings stayed in force."
        case .quit:
            return "ToneDown was quit or stopped while locked\(detail.map { " (\($0))" } ?? ""). It started again on its own."
        case .notRunning:
            return "ToneDown wasn't running from \(clock(from)) to \(clock(to))\(Self.awake(seconds))."
        case .lateStart:
            return "ToneDown started \(Self.duration(seconds ?? 0)) after this account logged in at \(clock(from))."
        case .stoppedBeforeRestart:
            return "The Mac restarted after ToneDown last checked in at \(clock(from)), and ToneDown didn't quit normally first. A power cut or a crash does that too, so it can't tell how long ToneDown was off."
        case .heartbeatFailed:
            return detail ?? "ToneDown couldn't use its heartbeat file, so it can't keep track of whether it's running."
        case .heartbeatRecovered:
            return "ToneDown can write its heartbeat file again."
        case .started:
            return "ToneDown started."
        case .permissionMissing:
            return "System Audio Recording isn't allowed for ToneDown in this account, so it can't filter."
        case .permissionRevoked:
            return "System Audio Recording was turned off for ToneDown in this account, so it can't filter."
        case .agentMissing:
            return "The file that starts ToneDown at login is missing from /Library/LaunchAgents."
        case .agentOff:
            return "The launch agent that keeps ToneDown running was switched off in this account\(detail.map { ". \($0)" } ?? ".")"
        case .driverMissing:
            return "ToneDown's audio driver has been removed, so video no longer waits for the sound."
        case .notRunningSeenByParent:
            return "This account was logged in, but ToneDown hadn't run since \(clock(from))."
        case .other:
            return detail ?? "Something this version of ToneDown doesn't recognise."
        }
    }

    static func awake(_ seconds: Double?) -> String {
        guard let seconds else { return "" }
        return ", \(duration(seconds)) of it with the Mac awake"
    }

    /// "40 seconds", "1 minute", "12 minutes", "2 hours 5 minutes".
    public static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return total == 1 ? "1 second" : "\(total) seconds" }
        let minutes = total / 60
        if minutes < 60 { return minutes == 1 ? "1 minute" : "\(minutes) minutes" }
        let hours = minutes / 60, rest = minutes % 60
        let hourText = hours == 1 ? "1 hour" : "\(hours) hours"
        return rest == 0 ? hourText : "\(hourText) \(rest == 1 ? "1 minute" : "\(rest) minutes")"
    }

    // MARK: Lines

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    /// The record as one line of JSON, newline included.
    public func line() -> Data {
        var data = (try? Self.encoder.encode(self)) ?? Data(#"{"kind":"other"}"#.utf8)
        data.append(0x0A)
        return data
    }

    public struct Entry: Equatable, Sendable {
        /// Byte offset of the line's end, to compare with `FamilyPolicy.seen`.
        public var end: UInt64
        public var record: FamilyRecord
    }

    public struct Parsed: Equatable, Sendable {
        public var entries: [Entry] = []
        /// Lines that aren't records, for example text someone added by hand.
        public var unreadable = 0
        /// Total bytes read.
        public var length: UInt64 = 0
    }

    /// Reads a whole record. Lines that don't parse are counted, not fatal:
    /// anyone may append to the file.
    public static func parse(_ data: Data) -> Parsed {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var parsed = Parsed(length: UInt64(data.count))
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[start..<newline]
            let end = UInt64(min(newline + 1, data.endIndex) - data.startIndex)
            if !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x09 }) {
                if let record = try? decoder.decode(FamilyRecord.self, from: Data(line)) {
                    parsed.entries.append(Entry(end: end, record: record))
                } else {
                    parsed.unreadable += 1
                }
            }
            start = min(newline + 1, data.endIndex)
        }
        return parsed
    }
}

/// An account's tamper record on disk.
public struct FamilyRecordFile: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }
    public init(account: String) { url = FamilyPaths.record(for: account) }

    public struct WriteError: LocalizedError {
        public let code: Int32
        public var errorDescription: String? { String(cString: strerror(code)) }
    }

    /// Appends one record. Opens with O_APPEND only: the file has the system
    /// append-only flag, so opening it for plain writing fails.
    public func append(_ record: FamilyRecord) throws {
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw WriteError(code: errno) }
        defer { close(descriptor) }
        let data = record.line()
        let written = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
        if written != data.count { throw WriteError(code: written < 0 ? errno : EIO) }
    }

    public func read() -> FamilyRecord.Parsed {
        guard let data = FileManager.default.contents(atPath: url.path) else { return FamilyRecord.Parsed() }
        return FamilyRecord.parse(data)
    }

    /// Whether the append-only flag is set, as family setup leaves it.
    public var isAppendOnly: Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return info.st_flags & UInt32(SF_APPEND) != 0
    }
}
