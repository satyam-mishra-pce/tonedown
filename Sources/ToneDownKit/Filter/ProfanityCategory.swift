import Foundation

/// Groups of words the user can switch on and off.
public enum ProfanityCategory: String, Codable, CaseIterable, Sendable, Identifiable, Comparable {
    case strong
    case moderate
    case sexual
    case slurs
    case mild
    case religious
    case custom

    public var id: String { rawValue }

    public static var builtIn: [ProfanityCategory] { allCases.filter { $0 != .custom } }

    public static let defaultEnabled: Set<ProfanityCategory> = [.strong, .moderate, .sexual, .slurs]

    public var title: String {
        switch self {
        case .strong: "Strong profanity"
        case .moderate: "Moderate profanity"
        case .sexual: "Sexual terms"
        case .slurs: "Slurs"
        case .mild: "Mild language"
        case .religious: "Religious exclamations"
        case .custom: "Your words"
        }
    }

    public var examples: String {
        switch self {
        case .strong: "f***, s***, c***, motherf*****"
        case .moderate: "a**, a**hole, b****, b******, d***"
        case .sexual: "explicit sexual words"
        case .slurs: "racial, homophobic and ableist slurs"
        case .mild: "damn, hell, crap, bloody"
        case .religious: "oh my God, Jesus Christ"
        case .custom: "words you add yourself"
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        allCases.firstIndex(of: lhs)! < allCases.firstIndex(of: rhs)!
    }
}

/// Built-in vocabulary. Syntax: `word` matches exactly, `word*` matches words
/// starting with `word`, `*word` words ending with it, `*word*` words
/// containing it. Entries with spaces match consecutive words.
///
/// Wildcards are only used where they can't produce famous false positives
/// ("Scunthorpe", "cocktail", "Dickens", "class", "assume", "cum laude").
enum WordLists {
    /// Innocent words that a wildcard entry would otherwise catch.
    static let exceptions: Set<String> = [
        "shitake", "shiitake", "shiitakes", "shitakes", "mishit", "mishits", "shittim",
        "cocktail", "cockpit", "peacock", "hitchcock", "shuttlecock", "cockatoo", "cockroach",
        "dickens", "dickinson", "scunthorpe", "pissarro", "bassist", "hello", "shell",
    ]

    static let entries: [ProfanityCategory: [String]] = [
        .strong: [
            "*fuck*",
            "*shit*", "shite",
            "cunt*",
            "*motherf*",
            "cocksucker*", "*cocksucker*",
            "twat*",
            "wank", "wanks", "wanker*", "wanking",
        ],
        .moderate: [
            "ass", "asses", "arse", "arses",
            "*asshole*", "*arsehole*",
            "jackass*", "dumbass*", "smartass*", "badass*", "fatass*", "lardass*", "kickass",
            "asswipe*", "asshat*", "assclown*", "asskiss*", "asslick*",
            "*bitch*",
            "bastard*",
            "dick", "dicks", "*dickhead*", "dickwad*", "dickface*", "dickish",
            "prick", "pricks",
            "piss", "pissed", "pisses", "pissing", "pisser", "pisshead*", "piss off",
            "douche*",
            "bollock*",
            "goddamn*", "goddam", "goddammit", "god damn", "god damned", "god dammit",
            "jerkoff*", "jerk off",
        ],
        .sexual: [
            "cock", "cocks",
            "pussy", "pussies",
            "tits", "titty", "titties",
            "boobs", "boobies",
            "dildo*",
            "blowjob*", "blow job", "blow jobs",
            "handjob*", "hand job",
            "jizz*",
            "cumshot*", "cumming", "cumslut*",
            "slut*",
            "whore*",
            "skank*",
            "porno", "porn",
            "horndog*",
            "milf*",
        ],
        .slurs: [
            "nigger*", "nigga*", "niggas", "niggaz",
            "faggot*", "fag", "fags", "faggy",
            "retard", "retards", "retarded",
            "spic", "spics",
            "chink", "chinks",
            "kike", "kikes",
            "wetback*",
            "tranny", "trannies",
            "dyke", "dykes",
            "gook", "gooks",
            "beaner*",
            "towelhead*", "raghead*",
            "coon", "coons",
            "paki", "pakis",
            "gyp", "gypped",
        ],
        .mild: [
            "damn", "damned", "damnit", "dammit", "damn it", "damning",
            "hell",
            "crap", "crappy", "craps", "crapped",
            "bloody",
            "bugger*",
            "turd*",
            "bullcrap",
        ],
        .religious: [
            "oh my god", "my god", "oh god", "good god", "omg",
            "god almighty",
            "jesus", "jesus christ", "jesus h christ",
            "christ",
            "christ almighty",
            "for christ's sake", "for christs sake",
            "lord almighty",
            "oh my lord",
            "holy christ",
        ],
    ]
}
