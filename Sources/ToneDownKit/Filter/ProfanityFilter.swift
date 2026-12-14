import Foundation

/// Decides which transcribed words should be censored.
public struct ProfanityFilter: Sendable, Equatable {
    public struct Match: Sendable, Equatable {
        /// Indices (into the word array passed to `matches`) of the matched words.
        public var words: ClosedRange<Int>
        public var category: ProfanityCategory
        /// The list entry that matched, e.g. `*fuck*`.
        public var entry: String
    }

    enum Pattern: Hashable, Sendable {
        case exact(String)
        case prefix(String)
        case suffix(String)
        case contains(String)

        init?(_ raw: String) {
            let starts = raw.hasPrefix("*"), ends = raw.hasSuffix("*")
            let core = ProfanityFilter.normalize(raw)
            guard !core.isEmpty else { return nil }
            switch (starts, ends) {
            case (true, true): self = .contains(core)
            case (true, false): self = .suffix(core)
            case (false, true): self = .prefix(core)
            case (false, false): self = .exact(core)
            }
        }

        func matches(_ word: String) -> Bool {
            switch self {
            case .exact(let s): word == s
            case .prefix(let s): word.hasPrefix(s)
            case .suffix(let s): word.hasSuffix(s)
            case .contains(let s): word.contains(s)
            }
        }
    }

    struct Rule: Hashable, Sendable {
        var parts: [Pattern]
        var category: ProfanityCategory
        var source: String
    }

    public let enabledCategories: Set<ProfanityCategory>
    public let customWords: [String]
    public let allowedWords: [String]

    private let exactWords: [String: Rule]
    private let wildcardRules: [Rule]
    private let phraseRules: [Rule]
    private let allowed: Set<String>

    public init(categories: Set<ProfanityCategory> = ProfanityCategory.defaultEnabled,
                customWords: [String] = [],
                allowedWords: [String] = []) {
        enabledCategories = categories
        self.customWords = customWords
        self.allowedWords = allowedWords

        var sources: [(String, ProfanityCategory)] = []
        for category in ProfanityCategory.builtIn where categories.contains(category) {
            for entry in WordLists.entries[category] ?? [] { sources.append((entry, category)) }
        }
        for entry in customWords { sources.append((entry, .custom)) }

        var exact: [String: Rule] = [:]
        var wildcards: [Rule] = []
        var phrases: [Rule] = []
        for (source, category) in sources {
            let pieces = source.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let parts = pieces.compactMap(Pattern.init)
            guard !parts.isEmpty, parts.count == pieces.count else { continue }
            let rule = Rule(parts: parts, category: category, source: source)
            if parts.count > 1 {
                phrases.append(rule)
            } else if case .exact(let word) = parts[0] {
                if exact[word] == nil { exact[word] = rule }
            } else {
                wildcards.append(rule)
            }
        }
        exactWords = exact
        wildcardRules = wildcards
        phraseRules = phrases
        allowed = Set(allowedWords.map(Self.normalize).filter { !$0.isEmpty }).union(WordLists.exceptions)
    }

    /// Lowercases, folds accents, and strips everything but letters and digits,
    /// so "F*CK!", "Fück" and "mother-fucker" compare sensibly. A contraction
    /// ending is dropped first: "who're" is "who", not "whore", and "he'll" is
    /// "he", not "hell". "shit's" is still "shit".
    public static func normalize(_ word: String) -> String {
        var folded = word.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        if let mark = folded.lastIndex(where: { apostrophes.contains($0) }),
           folded[..<mark].contains(where: \.isLetter) {
            let ending = String(folded[folded.index(after: mark)...].filter(\.isLetter))
            if contractionEndings.contains(ending) { folded = String(folded[..<mark]) }
        }
        return String(folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    static let apostrophes: Set<Character> = ["'", "\u{2019}", "\u{02BC}", "`"]
    static let contractionEndings: Set<String> = ["s", "re", "ll", "ve", "d", "t", "m"]

    /// Words the speech engine itself redacted (e.g. "f***") are always censored.
    static func isRedacted(_ raw: String) -> Bool {
        raw.contains("*") && raw.contains(where: \.isLetter) || raw.allSatisfy({ $0 == "*" }) && raw.count >= 3
    }

    /// The single-word rule matching `word`, if any.
    public func match(word raw: String) -> Match? {
        let word = Self.normalize(raw)
        if Self.isRedacted(raw) { return Match(words: 0...0, category: .strong, entry: "redacted") }
        guard !word.isEmpty, !allowed.contains(word) else { return nil }
        if let rule = exactWords[word] { return Match(words: 0...0, category: rule.category, entry: rule.source) }
        for rule in wildcardRules where rule.parts[0].matches(word) {
            return Match(words: 0...0, category: rule.category, entry: rule.source)
        }
        return nil
    }

    /// All matches in a word sequence (single words and multi-word phrases).
    /// A match inside a longer one ("my God" in "oh my God") isn't reported twice.
    public func matches(in rawWords: [String]) -> [Match] {
        let all = allMatches(in: rawWords)
        guard all.count > 1 else { return all }
        return all.filter { match in
            !all.contains { other in
                other.words.count > match.words.count && other.words.lowerBound <= match.words.lowerBound
                    && other.words.upperBound >= match.words.upperBound
            }
        }
    }

    private func allMatches(in rawWords: [String]) -> [Match] {
        let words = rawWords.map(Self.normalize)
        var result: [Match] = []
        for (index, raw) in rawWords.enumerated() {
            if var single = match(word: raw) {
                single.words = index...index
                result.append(single)
            }
            for rule in phraseRules where index + rule.parts.count <= words.count {
                let slice = words[index..<(index + rule.parts.count)]
                guard !slice.contains(where: { allowed.contains($0) }) else { continue }
                if zip(rule.parts, slice).allSatisfy({ $0.matches($1) }) {
                    result.append(Match(words: index...(index + rule.parts.count - 1),
                                        category: rule.category, entry: rule.source))
                }
            }
        }
        return result
    }

    /// "fucking" → "f******". Used anywhere a censored word is shown on screen.
    public static func masked(_ text: String) -> String {
        var output = ""
        var seenLetterInWord = false
        for character in text {
            if character.isLetter || character.isNumber {
                output.append(seenLetterInWord ? "*" : character)
                seenLetterInWord = true
            } else {
                output.append(character)
                if character.isWhitespace { seenLetterInWord = false }
            }
        }
        return output
    }
}
