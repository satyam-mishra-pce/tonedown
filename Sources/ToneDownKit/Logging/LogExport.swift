import CoreAudio
import Foundation
import OSLog

/// The file "Save logs…" writes: a short header about this Mac and ToneDown,
/// the kept log, and what this process can still read from the unified log.
/// Plain text, so the user can read it before sending it to anyone.
public enum LogExport {
    /// One header line: "macOS: 26.1 (25B78)".
    public typealias Fact = (name: String, value: String)

    /// Puts the file together. Without words and titles, any that were kept
    /// while the switch was on are taken out.
    public static func document(facts: [Fact], kept: String, system: [String], includeWords: Bool,
                                now: Date = Date()) -> String {
        var text = "ToneDown log, saved \(now.formatted(.iso8601))\n"
        text += includeWords
            ? "Words heard and the names of what was playing are included.\n"
            : "Words heard are masked and the names of what was playing are hidden.\n"
        text += "\n"
        let width = min(facts.map(\.name.count).max() ?? 0, 24)
        for fact in facts {
            text += fact.name.padding(toLength: max(width, fact.name.count), withPad: " ", startingAt: 0)
                + "  " + fact.value + "\n"
        }
        text += "\n== Kept log ==\n"
        text += kept.isEmpty ? "(none: \"Keep a log\" is off, or nothing was written yet)\n" : kept
        if !kept.isEmpty, !kept.hasSuffix("\n") { text += "\n" }
        text += "\n== Unified log, this run ==\n"
        text += system.isEmpty ? "(nothing readable)\n" : system.joined(separator: "\n") + "\n"
        return includeWords ? text : LogRedaction.hidingWordsAndTitles(text)
    }

    /// What this process logged under `dev.tonedown` and can still read back.
    /// Takes a moment; call it off the main thread.
    public static func unifiedLog(since start: Date? = processStart()) -> [String] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return [] }
        let position = start.map { store.position(date: $0.addingTimeInterval(-1)) }
        let predicate = NSPredicate(format: "subsystem == %@", Log.subsystem)
        guard let entries = try? store.getEntries(at: position, matching: predicate) else { return [] }
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return entries.compactMap { entry in
            guard let log = entry as? OSLogEntryLog else { return nil }
            return "\(stamp.string(from: log.date)) \(levelName(log.level)) \(log.category): \(log.composedMessage)"
        }
    }

    private static func levelName(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "log"
        }
    }

    /// When this process started, so reading the log can skip what came before.
    public static func processStart() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let started = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
    }

    // MARK: About this Mac

    /// macOS version, Mac model and audio devices.
    public static func macFacts() -> [Fact] {
        var facts: [Fact] = [
            ("macOS", ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: "Version ", with: "")),
            ("Mac", macModel()),
        ]
        let defaultOutput = try? AudioObjectID.defaultOutputDevice()
        let outputs = AudioObjectID.outputDevices().map { device -> String in
            var text = device.name()
            if let rate = try? device.nominalSampleRate() { text += " (\(Int(rate)) Hz)" }
            if device == defaultOutput { text += ", default" }
            return text
        }
        facts.append(("Output devices", outputs.isEmpty ? "none found" : outputs.joined(separator: "; ")))
        return facts
    }

    /// "Mac16,1".
    static func macModel() -> String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        guard size > 0 else { return "unknown" }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
