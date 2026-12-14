import Foundation

/// What ToneDown writes every 30 seconds in a locked account, so the next
/// start can tell how long it was off.
public struct Heartbeat: Codable, Equatable, Sendable {
    /// Why ToneDown stopped, when it stopped cleanly.
    public enum Ending: String, Codable, Sendable {
        /// The account logged out, or the Mac restarted or shut down.
        case logout
        /// A parent quit it while unlocked.
        case parentQuit
        /// ToneDown restarted itself, for example to run a newer copy.
        case restart
        /// It was asked to quit while locked. That attempt is already in the
        /// record; launchd starts it again.
        case quitWhileLocked

        /// Endings that leave nothing to explain until the next login.
        public var isClean: Bool { self != .quitWhileLocked }
    }

    public var time: Date
    /// `kern.bootsessionuuid`: changes every time the Mac starts.
    public var boot: String
    /// Seconds the Mac has been awake since it started (sleep doesn't count).
    public var awake: Double
    public var pid: Int32
    public var version: String
    public var ending: Ending?
    /// What the menu would say: "Filtering", "Needs permission"…
    public var status: String
    /// Whether System Audio Recording was allowed.
    public var permission: Bool

    public init(time: Date, boot: String, awake: Double, pid: Int32, version: String,
                ending: Ending? = nil, status: String, permission: Bool) {
        self.time = time
        self.boot = boot
        self.awake = awake
        self.pid = pid
        self.version = version
        self.ending = ending
        self.status = status
        self.permission = permission
    }

    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)) ?? Data()
    }

    public static func decode(_ data: Data) -> Heartbeat? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Heartbeat.self, from: data)
    }

    /// Reads the heartbeat file: `.empty` if nothing has been written yet
    /// (setup leaves it empty), `.unreadable` if it has been changed into
    /// something else, `.noAccess` if it's there but can't be opened.
    public static func read(_ url: URL) -> Read {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return errno == ENOENT ? .missing : .noAccess(errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard let data = try? handle.readToEnd() ?? Data() else { return .noAccess(EIO) }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A }) { return .empty }
        return decode(data).map(Read.heartbeat) ?? .unreadable
    }

    public enum Read: Equatable, Sendable {
        case missing, empty, unreadable
        /// The file is there but ToneDown can't read it. The error number.
        case noAccess(Int32)
        case heartbeat(Heartbeat)

        public var heartbeat: Heartbeat? {
            if case .heartbeat(let beat) = self { return beat }
            return nil
        }
    }

    /// Whether the file can be opened for writing, without changing it: nil
    /// if it can, otherwise the error number.
    public static func writeProblem(_ url: URL) -> Int32? {
        let descriptor = open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return errno }
        close(descriptor)
        return nil
    }

    /// Overwrites the file in place. The folder belongs to root, so it can't
    /// be replaced with a rename.
    public static func write(_ beat: Heartbeat, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_TRUNC | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw FamilyRecordFile.WriteError(code: errno) }
        defer { close(descriptor) }
        var data = beat.encoded()
        data.append(0x0A)
        let written = data.withUnsafeBytes { Foundation.write(descriptor, $0.baseAddress, $0.count) }
        if written != data.count { throw FamilyRecordFile.WriteError(code: written < 0 ? errno : EIO) }
    }
}

/// The Mac's clocks at one moment.
public struct ClockReading: Equatable, Sendable {
    public var now: Date
    public var boot: String
    public var awake: Double
    /// When the Mac last started.
    public var bootTime: Date

    public init(now: Date, boot: String, awake: Double, bootTime: Date) {
        self.now = now
        self.boot = boot
        self.awake = awake
        self.bootTime = bootTime
    }

    public static var current: ClockReading {
        ClockReading(now: Date(), boot: bootSession, awake: awakeSeconds, bootTime: bootDate)
    }

    /// `CLOCK_UPTIME_RAW` stops while the Mac sleeps.
    public static var awakeSeconds: Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9
    }

    public static var bootSession: String {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }

    public static var bootDate: Date {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return Date.distantPast }
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1e6)
    }
}

/// What ToneDown notes, at start, about the heartbeat file itself.
public enum HeartbeatCheck {
    /// Whether the record's latest word on the heartbeat file is that it
    /// can't be used. A problem is noted once, and noted again only after
    /// a `.heartbeatRecovered`.
    public static func failing(in history: [FamilyRecord]) -> Bool {
        history.last { $0.kind == .heartbeatFailed || $0.kind == .heartbeatRecovered }?.kind == .heartbeatFailed
    }

    /// - Parameters:
    ///   - read: what reading the file found.
    ///   - writeProblem: the error number from trying to open it for
    ///     writing, or nil if it can be written.
    ///   - history: this account's record so far.
    ///   - now: for the records' times.
    public static func atStart(read: Heartbeat.Read, writeProblem: Int32?, history: [FamilyRecord],
                               now: Date = Date()) -> [FamilyRecord] {
        let failing = failing(in: history)
        func problem(_ text: String) -> [FamilyRecord] {
            failing ? [] : [FamilyRecord(time: now, kind: .heartbeatFailed, detail: text)]
        }
        switch read {
        case .missing:
            return problem("ToneDown's heartbeat file is missing, so it can't keep track of whether it's running. Lock ToneDown again from the Family tab to put it back.")
        case .noAccess(let code):
            return problem("ToneDown couldn't read its heartbeat file (\(String(cString: strerror(code)))), so it can't tell whether it was off.")
        default:
            break
        }
        if let writeProblem {
            return problem("ToneDown couldn't write its heartbeat file (\(String(cString: strerror(writeProblem)))), so it can't keep track of whether it's running.")
        }
        switch read {
        case .unreadable:
            return [FamilyRecord(time: now, kind: .other, detail: "ToneDown's heartbeat file had been changed by something else, so it can't tell whether it was off.")]
        case .empty:
            // Empty is how setup leaves it. If ToneDown has started here and
            // could write the file, someone emptied it. While it couldn't
            // write, empty is expected.
            guard !failing, let lastStart = history.last(where: { $0.kind == .started })?.time else { return [] }
            return [FamilyRecord(time: now, kind: .other, detail: "ToneDown's heartbeat file had been emptied since it last started at \(lastStart.formatted(date: .abbreviated, time: .shortened)), so it can't tell whether it was off.")]
        default:
            return []
        }
    }
}

/// Works out, at start, whether ToneDown was off for a stretch it should
/// have been running.
public enum GapCheck {
    /// Shorter gaps aren't worth a note: launchd brings ToneDown back within
    /// seconds, and the heartbeat is only written every 30 seconds.
    public static let threshold: Double = 120

    /// - Parameters:
    ///   - previous: the last heartbeat written in this account, if any.
    ///   - clock: now.
    ///   - loginTime: when this login session started, if known.
    public static func check(previous: Heartbeat?, clock: ClockReading, loginTime: Date?) -> [FamilyRecord] {
        var records: [FamilyRecord] = []
        // ToneDown should start within seconds of logging in.
        func lateStart(after time: Date?) {
            guard let loginTime, time.map({ loginTime > $0 }) ?? true else { return }
            let late = clock.now.timeIntervalSince(loginTime)
            if late > threshold {
                records.append(FamilyRecord(time: clock.now, kind: .lateStart, from: loginTime, seconds: late))
            }
        }

        // The first start after setup: nothing to compare with. (The child
        // may have logged in long before the parent locked ToneDown.)
        guard let previous else { return records }
        if let ending = previous.ending, ending.isClean {
            // It stopped cleanly (logout, or a parent quit it). Only the time
            // from this login to now counts.
            lateStart(after: previous.time)
            return records
        }
        if previous.boot == clock.boot {
            let awakeGap = clock.awake - previous.awake
            if awakeGap > threshold {
                records.append(FamilyRecord(time: clock.now, kind: .notRunning, from: previous.time, to: clock.now,
                                            seconds: awakeGap))
            } else if previous.ending == nil {
                // Back within moments, but it never said it was quitting:
                // killed, force quit or crashed. launchd started it again.
                records.append(FamilyRecord(time: clock.now, kind: .quit, detail: "it was killed, force quit or crashed",
                                            from: previous.time))
            }
        } else {
            records.append(FamilyRecord(time: clock.now, kind: .stoppedBeforeRestart, from: previous.time))
            lateStart(after: previous.time)
        }
        return records
    }

    /// From another account (the parent's): whether ToneDown looks off in an
    /// account that is logged in right now.
    public static func looksOff(beat: Heartbeat?, loggedInSince: Date?, now: Date) -> Bool {
        guard let loggedInSince else { return false }
        let stale = threshold + 30
        guard let beat else { return now.timeIntervalSince(loggedInSince) > stale }
        // A parent quit it during this session.
        if beat.ending == .parentQuit, beat.time > loggedInSince { return false }
        return now.timeIntervalSince(max(beat.time, loggedInSince)) > stale
    }
}
