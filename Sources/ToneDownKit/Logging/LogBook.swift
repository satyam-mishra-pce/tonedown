import Foundation
import Synchronization

/// The log ToneDown keeps when the user asks it to: every line `Log` writes,
/// in a few rolling files in ~/Library/Logs/ToneDown. Off until the app
/// configures it, so tools that share ToneDownKit write only to the unified log.
public final class LogBook: Sendable {
    public static let shared = LogBook(directory: defaultDirectory)

    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appending(path: "Logs/ToneDown", directoryHint: .isDirectory)
    }

    /// Each file's size before it rolls over, and how many are kept: 5 MB at most.
    public static let maxFileBytes = 1_000_000
    public static let fileCount = 5

    private struct State {
        var keep = false
        var includeWords = false
        var configured = false
    }

    private let state = Mutex(State())
    let file: RollingLogFile

    public init(directory: URL, maxFileBytes: Int = LogBook.maxFileBytes, fileCount: Int = LogBook.fileCount) {
        file = RollingLogFile(directory: directory, maxBytes: maxFileBytes, count: fileCount)
    }

    public var directory: URL { file.directory }
    public var isKeeping: Bool { state.withLock { $0.keep } }
    /// Whether log lines carry the words heard and the names of what is playing.
    public var includesWords: Bool { state.withLock { $0.includeWords } }

    /// Applies the user's choices. Turning the log off deletes it; turning
    /// words and titles off takes them out of what was already kept.
    public func configure(keep: Bool, includeWords: Bool) {
        let previous = state.withLock { state -> State in
            let previous = state
            state = State(keep: keep, includeWords: includeWords, configured: true)
            return previous
        }
        if !keep {
            if previous.keep || !previous.configured { file.removeAll() }
        } else if !includeWords, previous.includeWords || !previous.configured {
            file.rewrite(LogRedaction.hidingWordsAndTitles)
        }
    }

    func append(level: LogLevel, category: String, text: String, date: Date = Date()) {
        let (keep, words) = state.withLock { ($0.keep, $0.includeWords) }
        guard keep else { return }
        let text = words ? text : LogRedaction.hidingWordsAndTitles(text)
        file.append(Self.line(date: date, level: level, category: category, text: text))
    }

    /// Everything kept, oldest first.
    public func keptLog() -> String { file.contents() }

    /// The files kept now, newest first.
    public var files: [URL] { file.existing }

    /// Waits for lines already handed over to reach the file.
    public func flush() { file.flush() }

    // MARK: Lines

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
    private static let pid = ProcessInfo.processInfo.processIdentifier

    /// `2026-05-01 14:05:03.123 [812] notice engine: Engine running on MacBook Pro Speakers`
    static func line(date: Date, level: LogLevel, category: String, text: String) -> String {
        "\(stamp.string(from: date)) [\(pid)] \(level.rawValue) \(category): \(text)\n"
    }
}

/// Appends lines to `ToneDown.log`, rolling it over to `ToneDown.1.log` and
/// so on when it grows past `maxBytes`. All file work happens on one queue.
final class RollingLogFile: @unchecked Sendable {
    let directory: URL
    let maxBytes: Int
    let count: Int
    private let queue = DispatchQueue(label: "dev.tonedown.logbook", qos: .utility)
    private var handle: FileHandle?
    private var size = 0

    init(directory: URL, maxBytes: Int, count: Int) {
        self.directory = directory
        self.maxBytes = maxBytes
        self.count = max(count, 1)
    }

    func url(_ index: Int) -> URL {
        directory.appending(path: index == 0 ? "ToneDown.log" : "ToneDown.\(index).log", directoryHint: .notDirectory)
    }

    var existing: [URL] {
        queue.sync { (0..<count).map(url).filter { FileManager.default.fileExists(atPath: $0.path) } }
    }

    func append(_ line: String) {
        let data = Data(line.utf8)
        queue.async { self.write(data) }
    }

    func flush() { queue.sync {} }

    func contents() -> String {
        queue.sync {
            (0..<count).reversed().compactMap { try? String(contentsOf: url($0), encoding: .utf8) }.joined()
        }
    }

    func removeAll() {
        queue.async {
            self.close()
            for index in 0..<self.count { try? FileManager.default.removeItem(at: self.url(index)) }
        }
    }

    /// Rewrites every kept file through `transform`.
    func rewrite(_ transform: @escaping @Sendable (String) -> String) {
        queue.async {
            self.close()
            for index in 0..<self.count {
                let url = self.url(index)
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let changed = transform(text)
                if changed != text { try? Data(changed.utf8).write(to: url, options: .atomic) }
            }
        }
    }

    // MARK: On the queue

    private func write(_ data: Data) {
        // Someone may have deleted or moved the file since it was opened.
        if handle != nil, !FileManager.default.fileExists(atPath: url(0).path) { close() }
        if handle == nil { open() }
        if size > 0, size + data.count > maxBytes {
            rotate()
        }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += data.count
        } catch {
            close()
        }
    }

    private func open() {
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let current = url(0)
        if !manager.fileExists(atPath: current.path) {
            // Only this account can read it.
            manager.createFile(atPath: current.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: current)
        size = Int((try? handle?.seekToEnd()) ?? 0)
    }

    private func close() {
        try? handle?.close()
        handle = nil
        size = 0
    }

    private func rotate() {
        close()
        let manager = FileManager.default
        try? manager.removeItem(at: url(count - 1))
        for index in stride(from: count - 2, through: 0, by: -1) {
            try? manager.moveItem(at: url(index), to: url(index + 1))
        }
        open()
    }
}
