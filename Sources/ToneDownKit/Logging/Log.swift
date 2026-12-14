import Foundation
import os
import Synchronization

/// ToneDown's logger. Each line goes to the unified log (subsystem
/// `dev.tonedown`) and, when the user keeps a log, to the file `LogBook`
/// writes. Used the way `os.Logger` is:
///
///     private static let log = Log("engine")
///     log.info("Engine running on \(name, privacy: .public)")
///
/// The message is put together before it is sent, so the privacy of each
/// value is decided here, not by os_log:
/// - `.public`: written as is. Numbers are public unless marked otherwise.
/// - `.private` (the default for anything but a number): always `<private>`.
/// - `.title`: the name of what is playing (a file, song, video ID or page
///   title). Written only when the user includes words and titles; otherwise `[hidden]`.
/// - `.words`: transcribed or bleeped text. Written only when the user
///   includes words and titles; otherwise masked the way the menu shows it (`f***`).
public struct Log: Sendable {
    public static let subsystem = "dev.tonedown"

    public let category: String
    private let logger: Logger

    public init(_ category: String) {
        self.category = category
        logger = Logger(subsystem: Self.subsystem, category: category)
    }

    public func debug(_ message: LogMessage) { write(.debug, message) }
    public func info(_ message: LogMessage) { write(.info, message) }
    public func notice(_ message: LogMessage) { write(.notice, message) }
    public func error(_ message: LogMessage) { write(.error, message) }
    public func fault(_ message: LogMessage) { write(.fault, message) }

    private static let silenced = Atomic<Bool>(false)

    /// Drops every line from now on, for runs that drive the app with sample
    /// data (design snapshots) and would otherwise log made-up activity.
    public static func silence() { silenced.store(true, ordering: .relaxed) }

    public static var isSilenced: Bool { silenced.load(ordering: .relaxed) }

    private func write(_ level: LogLevel, _ message: LogMessage) {
        guard !Self.isSilenced else { return }
        let book = LogBook.shared
        let text = message.rendered(includeWords: book.includesWords)
        logger.log(level: level.osType, "\(text, privacy: .public)")
        book.append(level: level, category: category, text: text)
    }
}

public enum LogLevel: String, Sendable, CaseIterable {
    case debug, info, notice, error, fault

    var osType: OSLogType {
        switch self {
        case .debug: .debug
        case .info: .info
        case .notice: .default
        case .error: .error
        case .fault: .fault
        }
    }
}

public enum LogPrivacy: Sendable {
    case `public`
    case `private`
    /// The name of what is playing.
    case title
    /// Transcribed or bleeped text.
    case words
}

public enum LogFormat: Sendable {
    case fixed(precision: Int)
}

/// A log line with the privacy of each value it carries.
public struct LogMessage: ExpressibleByStringInterpolation, Sendable {
    enum Piece: Sendable, Equatable {
        case text(String)
        case title(String)
        case words(String)
    }

    var pieces: [Piece]

    public init(stringLiteral value: String) {
        pieces = [.text(value)]
    }

    public init(stringInterpolation: StringInterpolation) {
        pieces = stringInterpolation.pieces
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        var pieces: [Piece] = []

        public init(literalCapacity: Int, interpolationCount: Int) {
            pieces.reserveCapacity(interpolationCount * 2 + 1)
        }

        public mutating func appendLiteral(_ literal: String) {
            pieces.append(.text(literal))
        }

        public mutating func appendInterpolation<T>(_ value: T, privacy: LogPrivacy = .private) {
            append(String(describing: value), privacy: privacy)
        }

        public mutating func appendInterpolation<T: BinaryInteger>(_ value: T, privacy: LogPrivacy = .public) {
            append(String(value), privacy: privacy)
        }

        public mutating func appendInterpolation<T: BinaryFloatingPoint>(_ value: T, privacy: LogPrivacy = .public) {
            append("\(Double(value))", privacy: privacy)
        }

        public mutating func appendInterpolation(_ value: Bool, privacy: LogPrivacy = .public) {
            append(value ? "true" : "false", privacy: privacy)
        }

        public mutating func appendInterpolation<T: BinaryFloatingPoint>(_ value: T, format: LogFormat,
                                                                         privacy: LogPrivacy = .public) {
            switch format {
            case .fixed(let precision):
                append(String(format: "%.\(max(precision, 0))f", Double(value)), privacy: privacy)
            }
        }

        mutating func append(_ text: String, privacy: LogPrivacy) {
            switch privacy {
            case .public: pieces.append(.text(text))
            case .private: pieces.append(.text("<private>"))
            case .title: pieces.append(.title(text))
            case .words: pieces.append(.words(text))
            }
        }
    }

    /// The line as written. With words and titles included they are marked
    /// (see `LogRedaction`), so a later export can still take them out.
    public func rendered(includeWords: Bool) -> String {
        var output = ""
        for piece in pieces {
            switch piece {
            case .text(let text):
                output += text
            case .title(let title):
                output += includeWords ? LogRedaction.markTitle(title) : LogRedaction.hiddenTitle
            case .words(let words):
                output += includeWords ? LogRedaction.markWords(words) : ProfanityFilter.masked(LogRedaction.unmarked(words))
            }
        }
        return output
    }
}

/// How words and titles are marked in a log, and taken out again.
///
/// A title is written `‹like this›` and words `«like this»`. Without
/// words and titles, a title becomes `[hidden]` and words are masked
/// (`f***`), as they are when the switch is off at the time of writing.
public enum LogRedaction {
    public static let hiddenTitle = "[hidden]"
    static let titleOpen: Character = "\u{2039}", titleClose: Character = "\u{203A}"
    static let wordsOpen: Character = "\u{00AB}", wordsClose: Character = "\u{00BB}"
    private static let markers: Set<Character> = [titleOpen, titleClose, wordsOpen, wordsClose]

    static func unmarked(_ text: String) -> String {
        String(text.filter { !markers.contains($0) && !$0.isNewline })
    }

    static func markTitle(_ title: String) -> String { "\(titleOpen)\(unmarked(title))\(titleClose)" }
    static func markWords(_ words: String) -> String { "\(wordsOpen)\(unmarked(words))\(wordsClose)" }

    /// Whether any marked words or titles are in `text`.
    public static func containsMarks(_ text: String) -> Bool {
        text.contains(titleOpen) || text.contains(wordsOpen)
    }

    /// `text` with every marked title hidden and every marked word masked.
    public static func hidingWordsAndTitles(_ text: String) -> String {
        guard containsMarks(text) else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var inside: Character?
        var held = ""
        for character in text {
            if let open = inside {
                let close = open == titleOpen ? titleClose : wordsClose
                if character == close {
                    output += open == titleOpen ? hiddenTitle : ProfanityFilter.masked(held)
                    inside = nil
                    held = ""
                } else if character.isNewline {
                    // An unclosed mark ends with its line.
                    output += open == titleOpen ? hiddenTitle : ProfanityFilter.masked(held)
                    output.append(character)
                    inside = nil
                    held = ""
                } else {
                    held.append(character)
                }
            } else if character == titleOpen || character == wordsOpen {
                inside = character
            } else {
                output.append(character)
            }
        }
        if let open = inside { output += open == titleOpen ? hiddenTitle : ProfanityFilter.masked(held) }
        return output
    }
}
