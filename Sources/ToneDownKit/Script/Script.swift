import Foundation

/// A word of text known ahead of time, with roughly when it is said.
public struct ScriptWord: Sendable, Equatable {
    /// The word as written. Empty for a masked token.
    public var text: String
    /// Normalized for matching against what the recognizer hears.
    public var key: String
    /// Seconds on the script's own timeline.
    public var start: Double
    public var end: Double
    /// Whether the time was given for this word, not shared out across a line.
    public var exactTime: Bool
    /// A swear whose text the source hides ("[ __ ]" in YouTube's captions).
    public var isMasked: Bool

    public init(text: String, start: Double, end: Double, exactTime: Bool, isMasked: Bool = false) {
        self.text = text
        self.key = isMasked ? "" : ProfanityFilter.normalize(text)
        self.start = start
        self.end = end
        self.exactTime = exactTime
        self.isMasked = isMasked
    }
}

/// Words to bleep in a script.
public struct ScriptSwear: Sendable, Equatable {
    /// Indices into the script's words.
    public var words: ClosedRange<Int>
    public var category: ProfanityCategory
    /// Masked for display ("f***", or "****" when the source hid the word).
    public var masked: String
}

/// Text for what is playing, known before it is heard: captions for a video,
/// subtitles for a film, lyrics for a song.
public struct Script: Sendable, Equatable {
    public enum Kind: String, Sendable { case captions, lyrics }

    public var kind: Kind
    public var title: String
    public var words: [ScriptWord]

    public init(kind: Kind, title: String, words: [ScriptWord]) {
        self.kind = kind
        self.title = title
        self.words = words.sorted { $0.start < $1.start }
    }

    /// Whether most words carry their own time.
    public var hasWordTimes: Bool {
        guard !words.isEmpty else { return false }
        return words.filter(\.exactTime).count * 2 > words.count
    }

    /// The words a filter would bleep, plus every masked token.
    public func swears(filter: ProfanityFilter) -> [ScriptSwear] {
        var result: [ScriptSwear] = []
        for match in filter.matches(in: words.map(\.text)) {
            let text = words[match.words].map(\.text).joined(separator: " ")
            result.append(ScriptSwear(words: match.words, category: match.category, masked: ProfanityFilter.masked(text)))
        }
        for (index, word) in words.enumerated() where word.isMasked {
            result.append(ScriptSwear(words: index...index, category: .strong, masked: "****"))
        }
        return result.sorted { $0.words.lowerBound < $1.words.lowerBound }
    }

    // MARK: Parsing

    /// Splits a line of text into words, sharing its time out by length.
    static func words(in line: String, from start: Double, to end: Double) -> [ScriptWord] {
        let tokens = clean(line).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return [] }
        let total = Double(tokens.reduce(0) { $0 + $1.count + 1 })
        var cursor = start
        var result: [ScriptWord] = []
        for token in tokens {
            let share = (end - start) * Double(token.count + 1) / max(total, 1)
            if isMaskToken(token) {
                result.append(ScriptWord(text: "", start: cursor, end: cursor + share, exactTime: false, isMasked: true))
            } else if !ProfanityFilter.normalize(token).isEmpty {
                result.append(ScriptWord(text: token, start: cursor, end: cursor + share, exactTime: false))
            }
            cursor += share
        }
        return result
    }

    /// Whether a token is a hidden swear: "[__]", "[ __ ]" (already joined), or all asterisks, dashes or underscores.
    static func isMaskToken(_ token: String) -> Bool {
        let core = token.trimmingCharacters(in: CharacterSet(charactersIn: "[](){}.,!?\"'"))
        guard core.count >= 2 else { return false }
        return core.allSatisfy { $0 == "_" || $0 == "*" || $0 == "\u{2014}" || $0 == "\u{2588}" }
    }

    /// Drops what isn't speech: markup, sound descriptions, music notes.
    static func clean(_ line: String) -> String {
        var text = line.replacingOccurrences(of: "\u{00A0}", with: " ")
        // YouTube writes a hidden swear as "[ __ ]": keep it, as one token.
        text = text.replacingOccurrences(of: #"\[\s*_+\s*\]"#, with: " [__] ", options: .regularExpression)
        // Tags: <i>, <c.color>, <00:01.000>, {\an8}.
        text = text.replacingOccurrences(of: #"<[^>]*>|\{[^}]*\}"#, with: "", options: .regularExpression)
        // Sound descriptions: [Music], (sighs). The hidden-swear token survives.
        text = text.replacingOccurrences(of: #"\[(?!__\])[^\]]*\]|\([^)]*\)"#, with: " ", options: .regularExpression)
        text = text.replacingOccurrences(of: "\u{266A}", with: " ").replacingOccurrences(of: "\u{266B}", with: " ")
        // A speaker label at the start of a line: "JOHN:" or "- ".
        text = text.replacingOccurrences(of: #"^\s*(-\s+|[A-Z][A-Z .']{1,24}:\s)"#, with: "", options: .regularExpression)
        return text
    }

    /// YouTube's json3 captions. Auto-generated tracks time every word and
    /// hide swears as "[ __ ]"; uploaded tracks time whole lines.
    public static func youTube(json3 data: Data, title: String = "") -> Script? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = root["events"] as? [[String: Any]] else { return nil }
        var words: [ScriptWord] = []
        for event in events {
            guard let segments = event["segs"] as? [[String: Any]] else { continue }
            let eventStart = (event["tStartMs"] as? Double ?? 0) / 1000
            let eventEnd = eventStart + (event["dDurationMs"] as? Double ?? 2000) / 1000
            let timed = segments.contains { $0["tOffsetMs"] != nil } || segments.count > 1
            if timed {
                for segment in segments {
                    guard let text = segment["utf8"] as? String else { continue }
                    let start = eventStart + (segment["tOffsetMs"] as? Double ?? 0) / 1000
                    // A segment is one word, now and then two.
                    for var word in Self.words(in: text, from: start, to: start + 0.3) {
                        word.exactTime = true
                        words.append(word)
                    }
                }
            } else if let text = segments.first?["utf8"] as? String {
                words.append(contentsOf: Self.words(in: text.replacingOccurrences(of: "\n", with: " "), from: eventStart, to: eventEnd))
            }
        }
        guard !words.isEmpty else { return nil }
        words.sort { $0.start < $1.start }
        // A timed word lasts until the next one starts, within reason. A pause
        // after it isn't part of it, and a hidden swear is a short word.
        for index in words.indices where words[index].exactTime {
            let next = index + 1 < words.count ? words[index + 1].start : words[index].start + 0.4
            let longest = words[index].isMasked ? 0.45 : SpeechWindowDetector.plausibleDuration(of: words[index].text)
            words[index].end = max(words[index].start + 0.08, min(next, words[index].start + longest))
        }
        return Script(kind: .captions, title: title, words: words)
    }

    /// SubRip (.srt) and WebVTT (.vtt) subtitles.
    public static func subtitles(_ text: String, title: String = "") -> Script? {
        var words: [ScriptWord] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard line.contains("-->") else { continue }
            let parts = line.components(separatedBy: "-->")
            guard parts.count == 2, let start = timestamp(parts[0]),
                  let end = timestamp(parts[1].trimmingCharacters(in: .whitespaces).components(separatedBy: " ")[0]) else { continue }
            var cue: [String] = []
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                cue.append(lines[index])
                index += 1
            }
            // Clean each line on its own, so a speaker label is found at its start.
            let joined = cue.map(clean).joined(separator: " ")
            words.append(contentsOf: Self.words(in: joined, from: start, to: max(end, start + 0.2)))
        }
        return words.isEmpty ? nil : Script(kind: .captions, title: title, words: words)
    }

    /// "00:01:02,345", "01:02.345" or "62.3" as seconds.
    static func timestamp(_ raw: String) -> Double? {
        let text = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let fields = text.split(separator: ":").map { Double($0) }
        guard !fields.isEmpty, fields.allSatisfy({ $0 != nil }) else { return nil }
        return fields.reduce(0) { $0 * 60 + $1! }
    }

    /// LRC lyrics: "[mm:ss.xx] line". Words get times shared out across their line.
    public static func lrc(_ text: String, title: String = "") -> Script? {
        var timed: [(Double, String)] = []
        for line in text.components(separatedBy: .newlines) {
            var rest = Substring(line)
            var stamps: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                if let time = timestamp(String(rest[rest.index(after: rest.startIndex)..<close])) { stamps.append(time) }
                rest = rest[rest.index(after: close)...]
            }
            for stamp in stamps { timed.append((stamp, String(rest))) }
        }
        timed.sort { $0.0 < $1.0 }
        var words: [ScriptWord] = []
        for (index, entry) in timed.enumerated() {
            let next = index + 1 < timed.count ? timed[index + 1].0 : entry.0 + 5
            words.append(contentsOf: Self.words(in: entry.1, from: entry.0, to: min(next, entry.0 + 8)))
        }
        return words.isEmpty ? nil : Script(kind: .lyrics, title: title, words: words)
    }

    /// LRCLIB's "lyricsfile": YAML with a time for every line and, for some songs, every word.
    public static func lyricsFile(_ text: String, title: String = "") -> Script? {
        struct Line { var text = ""; var start = 0.0; var end = 0.0; var words: [(String, Double)] = [] }
        var lines: [Line] = []
        var inLines = false
        var inWords = false
        func scalar(_ raw: Substring) -> String {
            var value = raw.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            } else if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
            }
            return value
        }
        for raw in text.components(separatedBy: "\n") {
            if raw.hasPrefix("lines:") { inLines = true; continue }
            guard inLines else { continue }
            if raw.hasPrefix("- text:") {
                lines.append(Line(text: scalar(raw.dropFirst("- text:".count))))
                inWords = false
            } else if raw.hasPrefix("  words:") {
                inWords = true
            } else if raw.hasPrefix("  - text:"), inWords, !lines.isEmpty {
                lines[lines.count - 1].words.append((scalar(raw.dropFirst("  - text:".count)), -1))
            } else if raw.hasPrefix("    start_ms:"), inWords, let last = lines.indices.last, !lines[last].words.isEmpty,
                      let value = Double(raw.dropFirst("    start_ms:".count).trimmingCharacters(in: .whitespaces)) {
                lines[last].words[lines[last].words.count - 1].1 = value / 1000
            } else if raw.hasPrefix("  start_ms:"), !lines.isEmpty,
                      let value = Double(raw.dropFirst("  start_ms:".count).trimmingCharacters(in: .whitespaces)) {
                lines[lines.count - 1].start = value / 1000
            } else if raw.hasPrefix("  end_ms:"), !lines.isEmpty,
                      let value = Double(raw.dropFirst("  end_ms:".count).trimmingCharacters(in: .whitespaces)) {
                lines[lines.count - 1].end = value / 1000
            } else if !raw.hasPrefix(" ") && !raw.hasPrefix("-") && !raw.isEmpty {
                inLines = false
            }
        }
        var words: [ScriptWord] = []
        for line in lines {
            let timedWords = line.words.filter { $0.1 >= 0 }
            if timedWords.count == line.words.count, !timedWords.isEmpty {
                for (index, entry) in timedWords.enumerated() {
                    let next = index + 1 < timedWords.count ? timedWords[index + 1].1 : max(line.end, entry.1 + 0.2)
                    for var word in Self.words(in: entry.0, from: entry.1, to: max(entry.1 + 0.08, min(next, entry.1 + 1.5))) {
                        word.exactTime = true
                        words.append(word)
                    }
                }
            } else {
                words.append(contentsOf: Self.words(in: line.text, from: line.start, to: max(line.end, line.start + 0.3)))
            }
        }
        return words.isEmpty ? nil : Script(kind: .lyrics, title: title, words: words)
    }
}
