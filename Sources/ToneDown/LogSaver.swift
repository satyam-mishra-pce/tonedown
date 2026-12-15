import AppKit
import ToneDownKit
import UniformTypeIdentifiers

/// "Save logs…": one text file, wherever the user puts it. Reading only:
/// nothing in it changes what ToneDown or the family setup keeps.
@MainActor
enum LogSaver {
    /// Asks where to save, then writes the file. Returns a problem to show, if any.
    static func save(model: AppModel) async -> String? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "ToneDown log \(Date().formatted(.iso8601.year().month().day())).txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return nil }

        let facts = facts(model: model)
        let includeWords = model.settings.logWordsAndTitles
        let written: String? = await Task.detached(priority: .userInitiated) {
            let book = LogBook.shared
            book.flush()
            let text = LogExport.document(facts: facts, kept: book.keptLog(), system: LogExport.unifiedLog(),
                                          includeWords: includeWords)
            do {
                try Data(text.utf8).write(to: url, options: .atomic)
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let written { return "Couldn't save the log: \(written)" }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return nil
    }

    /// The header: this Mac, ToneDown's settings and state. No word lists,
    /// no titles.
    static func facts(model: AppModel) -> [LogExport.Fact] {
        let settings = model.settings
        let family = FamilyModel.shared
        var facts: [LogExport.Fact] = [("ToneDown", Updater.versionText)]
        facts += LogExport.macFacts()
        if let info = model.deviceInfo {
            facts.append(("Plays on", "\(info.outputDeviceName), \(Int(info.sampleRate)) Hz, \(info.outputChannels) ch, "
                          + "\(info.excludedProcessCount) processes played normally"))
        }
        facts.append(("Filtering", model.isOn ? model.statusLine : "off"))
        facts.append(("Permission", "\(model.permission)"))
        facts.append(("Speech model", (model.modelStatus.map { "\($0)" } ?? "unknown") + ", \(settings.detector.localeIdentifier)"))
        facts.append(("Timing", settings.timing == .automatic
                      ? "automatic (\(StatsRowText.delay(ToneDownSettings.automaticDelay)))"
                      : "set by hand (\(StatsRowText.delay(settings.delaySeconds)))"))
        facts.append(("Delay now", StatsRowText.delay(model.currentDelay)))
        let method: String = switch model.method {
        case .listening: "listening live"
        case .readingAhead: "read ahead"
        case .following: "following the words"
        }
        facts.append(("Method", method))
        facts.append(("Replace words with", settings.mode.title))
        let features: [(String, Bool)] = [
            ("read local files ahead", settings.readAheadFiles),
            ("look up captions and lyrics", settings.lookUpOnline),
            ("Shazam", settings.lookUpOnline && settings.identifyMusic),
            ("browser extension", settings.browserExtension),
            ("keep video in sync", settings.syncPicture),
            ("live captions", settings.showCaptions),
            ("open at login", model.launchAtLogin),
        ]
        facts.append(("On", features.filter(\.1).map(\.0).joined(separator: ", ").nonEmpty ?? "nothing"))
        facts.append(("Off", features.filter { !$0.1 }.map(\.0).joined(separator: ", ").nonEmpty ?? "nothing"))
        facts.append(("Bleep", ProfanityCategory.builtIn.filter(settings.categories.contains).map(\.rawValue)
            .joined(separator: ", ") + "; \(settings.customWords.count) added, \(settings.allowedWords.count) never bleeped"))
        facts.append(("Played normally", settings.excludedBundleIDs.joined(separator: ", ").nonEmpty ?? "none"))
        facts.append(("Audio driver", model.driverInstalled
                      ? (model.driverUpdateAvailable ? "installed, update available" : "installed")
                      : "not installed"))
        facts.append(("Video sync", model.syncStatusText))
        facts.append(("Family setup", familyText(family)))
        facts.append(("Licence", licenceText(LicenceModel.shared)))
        facts.append(("Browsers", "\(model.browserConnections) connected"
                      + (model.settings.browserExtension ? ", \(model.browserVideos.count) videos" : "")))
        facts.append(("Updates", Updater.shared.isRunning
                      ? (Updater.shared.checksAutomatically ? "checked automatically" : "checked by hand")
                      : "not checked by this copy"))
        facts.append(("This session", "\(model.censoredCount) bleeped, \(model.caughtInTimeCount) in time, "
                      + String(format: "recognition %.0f ms, lag %.2f s, slowest %.2f s",
                               model.averageProcessing * 1000, model.analysisLag, model.worstLatency)))
        if let error = model.lastError { facts.append(("Last error", error)) }
        facts.append(("Kept log", settings.keepLog ? "on" : "off"))
        facts.append(("Words and titles", settings.logWordsAndTitles ? "included" : "hidden"))
        return facts
    }

    private static func familyText(_ family: FamilyModel) -> String {
        let policy: String = switch family.loaded {
        case .none: "off"
        case .policy(let policy): "on for \(policy.accounts.count) account\(policy.accounts.count == 1 ? "" : "s")"
        case .unreadable(let reason): "policy unreadable (\(reason))"
        }
        let account = !family.isLockedAccount ? "this account isn't locked"
            : family.isUnlocked ? "this account is locked, unlocked by an administrator now"
            : "this account is locked"
        return "\(policy); \(account)"
    }

    /// The licence state, never the key.
    private static func licenceText(_ licensing: LicenceModel) -> String {
        let mode = licensing.config.map { $0.isTestMode ? " (Dodo test mode)" : "" } ?? ""
        return switch licensing.access {
        case .developer: "developer build, Family setup locked"
        case .locked: "no licence entered" + mode
        case .licensed: "licensed" + mode
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
