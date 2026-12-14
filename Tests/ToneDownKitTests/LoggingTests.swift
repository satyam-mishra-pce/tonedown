import Foundation
import Testing
@testable import ToneDownKit

@Suite struct LoggingTests {
    @Test func valuesFollowTheirPrivacy() {
        let file = "Eminem - Superman.mp3"
        let count = 3
        let secret = "a token"
        let lag = 0.123
        let message: LogMessage = "Reading \(file, privacy: .title) with \(count) words, \(secret), lag \(lag, format: .fixed(precision: 2)) s"
        #expect(message.rendered(includeWords: false) == "Reading [hidden] with 3 words, <private>, lag 0.12 s")
        #expect(message.rendered(includeWords: true) == "Reading \u{2039}Eminem - Superman.mp3\u{203A} with 3 words, <private>, lag 0.12 s")
    }

    @Test func bleepedWordsAreMaskedLikeTheMenuUnlessIncluded() {
        let word = "fucking"
        let message: LogMessage = "Bleeped \(word, privacy: .words) (strong)"
        #expect(message.rendered(includeWords: false) == "Bleeped f****** (strong)")
        #expect(message.rendered(includeWords: true) == "Bleeped \u{00AB}fucking\u{00BB} (strong)")
    }

    @Test func publicValuesAreWrittenAsIs() {
        let device = "MacBook Pro Speakers"
        let on = true
        let message: LogMessage = "Engine running on \(device, privacy: .public), sync \(on)"
        #expect(message.rendered(includeWords: false) == "Engine running on MacBook Pro Speakers, sync true")
    }

    @Test func markedWordsAndTitlesComeOutOfOldLines() {
        let kept = LogMessage("Lyrics for \("Eminem - Superman", privacy: .title): 412 words").rendered(includeWords: true)
            + "\n" + LogMessage("Bleeped \("you", privacy: .words) (strong)").rendered(includeWords: true)
        #expect(LogRedaction.containsMarks(kept))
        let hidden = LogRedaction.hidingWordsAndTitles(kept)
        #expect(hidden == "Lyrics for [hidden]: 412 words\nBleeped y** (strong)")
        #expect(!LogRedaction.containsMarks(hidden))
    }

    @Test func aTitleCantCloseItsOwnMark() {
        // A title that contains the closing mark would otherwise leak its tail.
        let title = "Song \u{203A} name \u{00AB}x\u{00BB}"
        let line = LogMessage("Playing \(title, privacy: .title) now").rendered(includeWords: true)
        #expect(LogRedaction.hidingWordsAndTitles(line) == "Playing [hidden] now")
    }

    @Test func theKeptLogRollsOverAndStaysCapped() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tonedown-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let book = LogBook(directory: directory, maxFileBytes: 2_000, fileCount: 3)
        book.append(level: .info, category: "test", text: "before keeping")
        book.flush()
        #expect(book.files.isEmpty, "nothing is written until the log is kept")

        book.configure(keep: true, includeWords: false)
        for index in 0..<200 {
            book.append(level: .info, category: "test", text: "line \(index) " + String(repeating: "x", count: 40))
        }
        book.flush()
        let files = book.files
        #expect(files.count == 3)
        for file in files {
            let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0
            #expect(size <= 2_000)
        }
        let kept = book.keptLog()
        #expect(kept.contains("line 199 "))
        #expect(!kept.contains("line 0 "), "the oldest lines roll off")
        #expect(!kept.contains("before keeping"))
        let permissions = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        book.configure(keep: false, includeWords: false)
        book.flush()
        #expect(book.files.isEmpty, "turning the log off deletes it")
    }

    @Test func turningWordsOffTakesThemOutOfTheKeptLog() {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tonedown-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let book = LogBook(directory: directory)
        book.configure(keep: true, includeWords: true)
        book.append(level: .info, category: "app",
                    text: LogMessage("Bleeped \("bitch", privacy: .words) in \("Superman", privacy: .title)").rendered(includeWords: true))
        book.flush()
        #expect(book.keptLog().contains("\u{00AB}bitch\u{00BB}"))

        book.configure(keep: true, includeWords: false)
        book.flush()
        let kept = book.keptLog()
        #expect(kept.contains("Bleeped b**** in [hidden]"))
        #expect(!kept.contains("bitch"))
        #expect(!kept.contains("Superman"))

        // A line rendered with words just before the switch went off is still cleaned on the way in.
        book.append(level: .info, category: "app", text: LogMessage("Heard \("you", privacy: .words)").rendered(includeWords: true))
        book.flush()
        #expect(book.keptLog().contains("Heard y**"))
    }

    @Test func anExportHasAHeaderAndHidesWordsUnlessIncluded() {
        let kept = "2026-05-01 14:05:03.123 [812] info app: Bleeped \u{00AB}you\u{00BB} (strong)\n"
        let system = ["2026-05-01 14:05:04.000 info lookup: Lyrics for \u{2039}Eminem - Superman\u{203A}: 412 words"]
        let facts: [LogExport.Fact] = [("ToneDown", "1.0 (5)"), ("Timing", "automatic, 0.2 s")]
        let hidden = LogExport.document(facts: facts, kept: kept, system: system, includeWords: false)
        #expect(hidden.contains("ToneDown  1.0 (5)"))
        #expect(hidden.contains("Timing    automatic, 0.2 s"))
        #expect(hidden.contains("Bleeped y** (strong)"))
        #expect(hidden.contains("Lyrics for [hidden]: 412 words"))
        #expect(!hidden.contains("Superman"))
        #expect(!LogRedaction.containsMarks(hidden))

        let shown = LogExport.document(facts: facts, kept: kept, system: system, includeWords: true)
        #expect(shown.contains("Eminem - Superman"))
        #expect(shown.contains("you"))
    }

    @Test func thisProcessCanReadItsOwnLinesBack() {
        let marker = UUID().uuidString
        Log("test").notice("Export check \(marker, privacy: .public) for \("Some Song", privacy: .title)")
        let lines = LogExport.unifiedLog()
        let line = lines.first { $0.contains(marker) }
        #expect(line != nil)
        #expect(line?.contains("notice test: Export check") == true)
        #expect(line?.contains("[hidden]") == true, "titles are hidden in the unified log too")
        #expect(line?.contains("Some Song") == false)
    }

    @Test func theMacModelIsReadable() {
        #expect(LogExport.macModel() != "unknown")
        #expect(!LogExport.macModel().isEmpty)
    }

    @Test func settingsSavedBeforeLogsKeepNoLog() throws {
        let old = #"{"mode":"beep","showCaptions":true}"#
        let settings = try JSONDecoder().decode(ToneDownSettings.self, from: Data(old.utf8))
        #expect(!settings.keepLog)
        #expect(!settings.logWordsAndTitles)
        var kept = ToneDownSettings()
        kept.keepLog = true
        kept.logWordsAndTitles = true
        let decoded = try JSONDecoder().decode(ToneDownSettings.self, from: JSONEncoder().encode(kept))
        #expect(decoded.keepLog && decoded.logWordsAndTitles)
    }
}
