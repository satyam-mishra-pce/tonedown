import AppKit
import SwiftUI
import ToneDownKit
import UniformTypeIdentifiers

struct SettingsView: View {
    @Bindable var model: AppModel
    @Bindable var family = FamilyModel.shared
    var initialTab: SettingsTab = .general
    @State private var tab: SettingsTab?

    var body: some View {
        VStack(spacing: 0) {
            TabView(selection: Binding { tab ?? initialTab } set: { tab = $0 }) {
                Tab("General", systemImage: "gearshape", value: .general) { page(GeneralSettings(model: model)) }
                Tab("Detection", systemImage: "waveform.badge.magnifyingglass", value: .detection) {
                    page(DetectionSettings(model: model))
                }
                Tab("Words", systemImage: "text.badge.xmark", value: .words) { page(WordSettings(model: model)) }
                Tab("Apps", systemImage: "app.badge.checkmark", value: .apps) { page(AppSettings(model: model)) }
                Tab("Family", systemImage: "figure.and.child.holdinghands", value: .family) {
                    page(FamilySettings(model: model, family: family), lockable: false)
                }
                Tab("Advanced", systemImage: "slider.horizontal.3", value: .advanced) {
                    // Locked section by section: saving logs stays open in a locked account.
                    page(AdvancedSettings(model: model, locked: family.isEnforcing), lockable: false)
                }
            }
            if family.isLockedAccount {
                Divider()
                LockBar(family: family)
                    .transition(Style.row)
            }
        }
        .animation(Style.motion, value: family.isLockedAccount)
        .frame(width: 520, height: family.isLockedAccount ? 650 : 600)
        // Closing Settings locks ToneDown again. Changes that weren't saved
        // with the Lock button are thrown away, and the lock bar says so.
        .onDisappear { family.settingsClosed() }
    }

    /// A tab's page. The styles go on the page, not on the TabView, so the
    /// tab bar keeps the system's own buttons and its glass slides between
    /// tabs. `lockable` pages are disabled while a parent's lock is on.
    private func page<Content: View>(_ content: Content, lockable: Bool = true) -> some View {
        content
            .disabled(lockable && family.isEnforcing)
            .settingsStyle()
    }
}

enum SettingsTab: Hashable { case general, detection, words, apps, advanced, family }

extension View {
    /// Coral switches and sliders, neutral glass buttons. Everything else
    /// keeps the system's neutral colours.
    func settingsStyle() -> some View {
        self
            .toggleStyle(CoralSwitchStyle())
            .buttonStyle(.glass)
    }
}

/// A switch in the one accent colour.
struct CoralSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .tint(Color.bleep)
    }
}

// MARK: - General

/// What people change most: on or off, how a bleep sounds, video sync, updates.
private struct GeneralSettings: View {
    @Bindable var model: AppModel
    @State private var launchAtLogin = AppModel.shared.launchAtLogin

    var body: some View {
        Form {
            Section {
                Toggle("Filter swearing", isOn: $model.isOn)
                Toggle("Open at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, value in model.launchAtLogin = value }
                Toggle("Live captions in the menu", isOn: $model.settings.showCaptions)
            }

            Section("Bleep") {
                Picker("Replace words with", selection: $model.settings.mode) {
                    ForEach(CensorMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)

                if model.settings.mode == .beep {
                    LabeledContent("Tone") {
                        SliderRow(value: $model.settings.beepFrequency.rounded(to: 50), range: 300...2000,
                                  text: "\(Int(model.settings.beepFrequency)) Hz")
                    }
                    .transition(Style.row)
                    LabeledContent("Volume") {
                        HStack(spacing: Style.Space.s) {
                            Slider(value: $model.settings.beepVolume, in: 0.02...0.6)
                                .tint(Color.bleep)
                            IconButton(symbol: "play.fill", help: "Play the beep") {
                                BeepPreview.shared.play(frequency: model.settings.beepFrequency,
                                                        level: model.settings.beepVolume,
                                                        device: model.realOutputDevice)
                            }
                            .frame(width: Style.valueColumn, alignment: .trailing)
                        }
                    }
                    .transition(Style.row)
                }
            }
            .animation(Style.motion, value: model.settings.mode)

            Section("Video") {
                Toggle(isOn: $model.settings.syncPicture) {
                    RowLabel(title: "Keep video in sync",
                             info: "Players hold the picture back by the same amount as the sound, so lips match. Uses ToneDown's audio driver.")
                }
                .disabled(!model.driverInstalled)
                DriverRow(model: model)
            }
            .animation(Style.motion, value: model.driverInstalled)
            .animation(Style.motion, value: model.installingDriver)
            .animation(Style.motion, value: model.driverUpdateAvailable)
            .animation(Style.motion, value: model.driverError)

            UpdatesSection()
            LicenceSettingsSection()
        }
        .formStyle(.grouped)
    }
}

/// Which of the three kinds of copy this is: licensed, waiting for its key,
/// or built from source. Hidden in a locked child account.
private struct LicenceSettingsSection: View {
    @Bindable private var licensing = LicenceModel.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if !FamilyModel.shared.isEnforcing {
            Section("Licence") {
                switch licensing.access {
                case .developer:
                    RowLabel(title: "Developer build",
                             note: "Built from source. Everything works except Family setup.")
                case .locked:
                    LabeledContent {
                        HStack(spacing: Style.Space.s) {
                            Button("Enter Licence\u{2026}") {
                                NSApp.activate()
                                openWindow(id: LicenceModel.windowID)
                            }
                            if licensing.buyURL != nil {
                                Button("Buy") { licensing.buy() }
                            }
                        }
                    } label: {
                        RowLabel(title: "No licence yet", note: "ToneDown filters once you enter your key.")
                    }
                case .licensed(let licence):
                    LabeledContent {
                        Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    } label: {
                        RowLabel(title: "Licensed", note: "Key ending \(licence.ending)",
                                 info: "One licence covers up to 5 Macs.")
                    }
                }
            }
        }
    }
}

/// A slider with its value in a fixed column, so values line up row to row.
private struct SliderRow: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let text: String

    var body: some View {
        HStack(spacing: Style.Space.s) {
            Slider(value: $value, in: range)
                .tint(Color.bleep)
            Text(text)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(value: value))
                .animation(Style.quick, value: text)
                .frame(width: Style.valueColumn, alignment: .trailing)
        }
    }
}

/// Only when the driver needs installing, updating or has a problem.
/// Reinstalling and removing it are under Advanced > Details.
private struct DriverRow: View {
    let model: AppModel

    var body: some View {
        if model.installingDriver {
            LabeledContent("Audio driver") {
                HStack(spacing: Style.Space.s) {
                    ProgressView().controlSize(.small)
                    Text("Installing…").foregroundStyle(.secondary)
                }
            }
            .transition(Style.row)
        } else if !model.driverInstalled {
            LabeledContent {
                Button("Install…") { Task { await model.installSyncDriver() } }
                    .buttonStyle(.glassProminent)
                    .tint(Color.bleep)
            } label: {
                RowLabel(title: "Audio driver", note: "Needed for video sync. Asks for your password.")
            }
            .transition(Style.row)
        } else if model.driverUpdateAvailable {
            LabeledContent {
                Button("Update…") { Task { await model.installSyncDriver() } }
                    .buttonStyle(.glassProminent)
                    .tint(Color.bleep)
            } label: {
                RowLabel(title: "Audio driver", note: "An update is ready.")
            }
            .transition(Style.row)
        }
        if let error = model.driverError {
            Text(error).font(Style.secondary).foregroundStyle(.orange)
                .transition(Style.row)
        }
    }
}

/// Sparkle's controls. Hidden in builds without an update feed.
private struct UpdatesSection: View {
    private let updater = Updater.shared

    var body: some View {
        if updater.isRunning {
            Section("Updates") {
                Toggle("Check automatically", isOn: Binding {
                    updater.checksAutomatically
                } set: { updater.setChecksAutomatically($0) })
                LabeledContent(Updater.shortVersion.map { "Version \($0)" } ?? "Updates") {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheck)
                }
            }
        }
    }
}

// MARK: - Detection

/// How ToneDown finds the words: the language, what it may look up to know
/// a word before it's said, and timing.
private struct DetectionSettings: View {
    @Bindable var model: AppModel
    @State private var locales: [Locale] = []

    var body: some View {
        Form {
            Section {
                Picker("Language", selection: $model.settings.detector.localeIdentifier) {
                    if locales.isEmpty {
                        Text(Locale.current.localizedString(forIdentifier: model.settings.detector.localeIdentifier)
                             ?? model.settings.detector.localeIdentifier)
                            .tag(model.settings.detector.localeIdentifier)
                    }
                    ForEach(locales, id: \.identifier) { locale in
                        Text(Locale.current.localizedString(forIdentifier: locale.identifier) ?? locale.identifier)
                            .tag(locale.identifier)
                    }
                }
            }

            LookAheadSection(model: model)

            Section("Timing") {
                Toggle(isOn: manualTiming) {
                    RowLabel(title: "Set the delay by hand",
                             info: "Automatic holds sound 0.2 s behind. More delay lets ToneDown hear more of each word before it plays. From 1 s up it waits for each word to finish.")
                }
                if model.settings.timing == .manual {
                    LabeledContent("Delay") {
                        SliderRow(value: $model.settings.delaySeconds.rounded(to: 0.1), range: ToneDownSettings.delayRange,
                                  text: String(format: "%.1f s", model.settings.delaySeconds))
                    }
                    .transition(Style.row)
                    if model.settings.delaySeconds >= 1 {
                        Picker("Responsiveness", selection: $model.settings.detector.hopSeconds) {
                            Text("Low CPU").tag(0.5)
                            Text("Balanced").tag(0.3)
                            Text("Fastest").tag(0.2)
                        }
                        .pickerStyle(.segmented)
                        .transition(Style.row)
                    }
                }
                LabeledContent {
                    SliderRow(value: padding.rounded(to: 0.01), range: 0...0.25,
                              text: "\(Int(model.settings.detector.padAfterSeconds * 1000)) ms")
                } label: {
                    RowLabel(title: "Padding", info: "Extra sound bleeped before and after each word.")
                }
            }
            .animation(Style.motion, value: model.settings.timing)
            .animation(Style.motion, value: model.settings.delaySeconds >= 1)
        }
        .formStyle(.grouped)
        .task { locales = await SpeechAssets.supportedEnglishLocales() }
    }

    private var manualTiming: Binding<Bool> {
        Binding {
            model.settings.timing == .manual
        } set: { manual in
            model.settings.timing = manual ? .manual : .automatic
        }
    }

    private var padding: Binding<Double> {
        Binding {
            model.settings.detector.padAfterSeconds
        } set: { value in
            model.settings.detector.padAfterSeconds = value
            model.settings.detector.padBeforeSeconds = max(0, value - 0.02)
        }
    }
}

/// What ToneDown may learn about what is playing, beyond listening to it.
private struct LookAheadSection: View {
    @Bindable var model: AppModel

    var body: some View {
        Section {
            Toggle(isOn: $model.settings.readAheadFiles) {
                RowLabel(title: "Read local files ahead", note: "Stays on this Mac.",
                         info: "When a player opens a video or audio file, ToneDown listens to the file itself before the player gets there.")
            }
            Toggle(isOn: $model.settings.lookUpOnline) {
                RowLabel(title: "Look up captions and lyrics", note: "No audio is sent.",
                         info: "For YouTube, Music and Spotify. Sends the video's ID to YouTube, or the song's title, artist, album and length to the lyrics database LRCLIB. macOS asks once for each browser and music app.")
            }
            if model.settings.lookUpOnline {
                Toggle(isOn: $model.settings.identifyMusic) {
                    RowLabel(title: "Identify other music with Shazam", note: "Sends a fingerprint, not audio.",
                             info: "For songs playing anywhere else. Sends an audio fingerprint to Apple.")
                }
                .transition(Style.row)
                if model.settings.identifyMusic, let problem = model.musicProblem {
                    Text("Shazam isn't answering: \(problem)")
                        .font(Style.secondary).foregroundStyle(.orange)
                        .transition(Style.row)
                }
                if !model.lookupNotAllowed.isEmpty {
                    LabeledContent {
                        Button("Open Settings") {
                            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation")!)
                        }
                    } label: {
                        Text("macOS hasn't let ToneDown ask \(Self.names(model.lookupNotAllowed)) what is playing.")
                            .font(Style.secondary).foregroundStyle(.orange)
                    }
                    .transition(Style.row)
                }
            }
        } header: {
            Text("Look ahead")
        }
        .animation(Style.motion, value: model.settings.lookUpOnline)
        .animation(Style.motion, value: model.settings.identifyMusic)
        .animation(Style.motion, value: model.musicProblem)
        .animation(Style.motion, value: model.lookupNotAllowed)
    }

    static func names(_ bundleIDs: [String]) -> String {
        bundleIDs.map { id in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
        }.joined(separator: ", ")
    }
}

// MARK: - Words

private struct WordSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Form {
            Section("Bleep these") {
                ForEach(ProfanityCategory.builtIn) { category in
                    Toggle(isOn: binding(for: category)) {
                        RowLabel(title: category.title, note: category.examples)
                    }
                }
            }
            Section {
                WordListEditor(words: $model.settings.customWords, placeholder: "frick*")
            } header: {
                HStack(spacing: Style.Space.xs) {
                    Text("Also bleep")
                    InfoButton("Use * as a wildcard: frick* also catches fricking. Phrases work too.")
                }
            }
            Section {
                WordListEditor(words: $model.settings.allowedWords, placeholder: "hell")
            } header: {
                HStack(spacing: Style.Space.xs) {
                    Text("Never bleep")
                    InfoButton("These always play, even if a category above covers them.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func binding(for category: ProfanityCategory) -> Binding<Bool> {
        Binding {
            model.settings.categories.contains(category)
        } set: { on in
            if on { model.settings.categories.insert(category) } else { model.settings.categories.remove(category) }
        }
    }
}

private struct WordListEditor: View {
    @Binding var words: [String]
    let placeholder: String
    @State private var draft = ""

    var body: some View {
        HStack(spacing: Style.Space.s) {
            TextField("Add a word", text: $draft, prompt: Text(placeholder))
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .onSubmit(add)
            IconButton(symbol: "plus", help: "Add", action: add)
                .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                .animation(Style.quick, value: draft.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        ForEach(words, id: \.self) { word in
            HStack {
                Text(word).font(Style.body.monospaced())
                Spacer()
                Button {
                    withAnimation(Style.motion) { words.removeAll { $0 == word } }
                } label: {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .hoverLift(1.15)
                .help("Remove \(word)")
            }
            .transition(Style.row)
        }
    }

    private func add() {
        let word = draft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !word.isEmpty, !words.contains(word) else { draft = ""; return }
        withAnimation(Style.motion) { words.append(word) }
        draft = ""
    }
}

// MARK: - Apps

private struct AppSettings: View {
    @Bindable var model: AppModel
    @State private var selection: String?

    var body: some View {
        Form {
            Section {
                List(selection: $selection) {
                    ForEach(model.settings.excludedBundleIDs, id: \.self) { bundleID in
                        AppRow(bundleID: bundleID).tag(bundleID)
                    }
                }
                .frame(minHeight: 260)
                HStack(spacing: Style.Space.s) {
                    IconButton(symbol: "plus", help: "Add an app", action: addApp)
                    IconButton(symbol: "minus", help: "Remove the selected app") {
                        withAnimation(Style.motion) {
                            if let selection { model.settings.excludedBundleIDs.removeAll { $0 == selection } }
                            selection = nil
                        }
                    }
                    .disabled(selection == nil)
                    Spacer()
                    Button("Restore Defaults") {
                        withAnimation(Style.motion) {
                            model.settings.excludedBundleIDs = ToneDownSettings.defaultExclusions
                        }
                    }
                }
            } header: {
                HStack(spacing: Style.Space.xs) {
                    Text("Play these apps normally")
                    InfoButton("No delay and no bleeping. Call apps are on the list so conversations stay live.")
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowsMultipleSelection = true
        panel.prompt = "Exclude"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        withAnimation(Style.motion) {
            for url in panel.urls {
                if let id = Bundle(url: url)?.bundleIdentifier, !model.settings.excludedBundleIDs.contains(id) {
                    model.settings.excludedBundleIDs.append(id)
                }
            }
        }
    }
}

private struct AppRow: View {
    let bundleID: String

    var body: some View {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        HStack(spacing: Style.Space.s) {
            if let url {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable().frame(width: 20, height: 20)
            } else {
                Image(systemName: "app.dashed").frame(width: 20, height: 20).foregroundStyle(.secondary)
            }
            Text(url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                 ?? Self.knownNames[bundleID] ?? bundleID)
            if url == nil {
                Text("Not installed").note()
            }
        }
        .help(bundleID)
    }

    static let knownNames = [
        "com.apple.avconferenced": "FaceTime & system calls",
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.hnc.Discord": "Discord",
        "Cisco-Systems.Spark": "Webex",
        "com.apple.VoiceOver": "VoiceOver",
    ]
}

// MARK: - Advanced

/// Full-length tabs for design snapshots.
struct SettingsTabPreview: View {
    enum Tab { case general, detection, words, apps, advanced, advancedDetails, advancedLocked, family }
    let model: AppModel
    let tab: Tab
    var height: CGFloat?
    var body: some View {
        Group {
            switch tab {
            case .general: GeneralSettings(model: model).frame(height: height ?? 640)
            case .detection: DetectionSettings(model: model).frame(height: height ?? 560)
            case .words: WordSettings(model: model).frame(height: height ?? 600)
            case .apps: AppSettings(model: model).frame(height: height ?? 460)
            case .advanced: AdvancedSettings(model: model, locked: false).frame(height: height ?? 520)
            case .advancedDetails: AdvancedSettings(model: model, locked: false, showDetails: true).frame(height: height ?? 900)
            case .advancedLocked: AdvancedSettings(model: model, locked: true).frame(height: height ?? 520)
            case .family: FamilySettings(model: model, family: FamilyModel.shared).frame(height: height ?? 900)
            }
        }
        .frame(width: 520)
        .settingsStyle()
    }
}

/// Defaults key that shows the experimental browser extension's settings:
/// `defaults write <bundle id> ShowBrowserExtension -bool true`.
let showBrowserExtensionKey = "ShowBrowserExtension"

private struct AdvancedSettings: View {
    @Bindable var model: AppModel
    /// A parent's lock is on: everything but saving logs is disabled.
    let locked: Bool
    @State var showDetails = false

    var body: some View {
        Form {
            LogsSection(model: model, locked: locked)

            Section {
                DisclosureRow(title: "Details", isExpanded: $showDetails)
                if showDetails {
                    DiagnosticsRows(model: model)
                        .transition(Style.row)
                }
            }
            .disabled(locked)

            // Developer only, behind a defaults key. Shown also while it's
            // on, so it can be turned off.
            if UserDefaults.standard.bool(forKey: showBrowserExtensionKey) || model.settings.browserExtension {
                BrowserSection(model: model)
                    .disabled(locked)
                    .transition(Style.row)
            }

            Section {
                LabeledContent("Reset all settings") {
                    Button("Reset…", role: .destructive) {
                        let alert = NSAlert()
                        alert.messageText = "Reset all ToneDown settings?"
                        alert.informativeText = "Word lists, skipped apps and preferences go back to their defaults."
                        alert.addButton(withTitle: "Reset")
                        alert.addButton(withTitle: "Cancel")
                        if alert.runModal() == .alertFirstButtonReturn { model.settings = ToneDownSettings() }
                    }
                    .foregroundStyle(.red)
                }
                LabeledContent {
                    Button("Remove…", role: .destructive) {
                        Task { await Uninstaller.run(model: model) }
                    }
                    .foregroundStyle(.red)
                } label: {
                    RowLabel(title: "Remove ToneDown",
                             info: "Removes the audio driver, the browser helper, settings, the login item and the permissions you gave ToneDown, then moves ToneDown to the Bin.")
                }
            } footer: {
                if let version = Updater.shortVersion {
                    Text("ToneDown \(version)")
                        .note()
                        .frame(maxWidth: .infinity)
                }
            }
            .disabled(locked)
        }
        .formStyle(.grouped)
    }
}

/// What ToneDown is doing now, for problem reports, and the driver's
/// reinstall and remove.
private struct DiagnosticsRows: View {
    let model: AppModel

    var body: some View {
        LabeledContent("Method", value: methodText)
            .contentTransition(.opacity)
            .animation(Style.quick, value: methodText)
        LabeledContent("Delay now", value: StatsRowText.delay(model.currentDelay))
            .contentTransition(.numericText())
            .animation(Style.quick, value: model.currentDelay)
        if let info = model.deviceInfo {
            LabeledContent("Output", value: info.outputDeviceName)
            LabeledContent("Format", value: "\(Int(info.sampleRate)) Hz · \(info.outputChannels) ch")
            LabeledContent("Skipped processes", value: "\(info.excludedProcessCount)")
        }
        Group {
            LabeledContent("Recognition time", value: model.averageProcessing > 0
                           ? String(format: "%.0f ms per pass", model.averageProcessing * 1000) : "–")
            LabeledContent("Analysis lag", value: String(format: "%.2f s", model.analysisLag))
            LabeledContent("Slowest detection", value: model.worstLatency > 0
                           ? String(format: "%.2f s after the word", model.worstLatency) : "–")
        }
        .contentTransition(.numericText())
        .animation(Style.quick, value: model.averageProcessing)
        .animation(Style.quick, value: model.analysisLag)
        .animation(Style.quick, value: model.worstLatency)
        LabeledContent("Audio driver") {
            HStack(spacing: Style.Space.s) {
                Text(model.driverInstalled ? model.syncStatusText : "Not installed").foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                if model.driverInstalled {
                    Menu {
                        Button("Reinstall…") { Task { await model.installSyncDriver() } }
                        Button("Remove…", role: .destructive) { Task { await model.uninstallSyncDriver() } }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(model.installingDriver)
                }
            }
        }
        if let error = model.lastError {
            LabeledContent("Last error") { Text(error).foregroundStyle(.orange).textSelection(.enabled) }
                .transition(Style.row)
        }
    }

    private var methodText: String {
        switch model.method {
        case .listening: "Listening live"
        case .readingAhead(let title): "Read ahead: \(title)"
        case .following(let title): "Following captions: \(title)"
        }
    }
}

/// Keeping a log, and saving it for a problem report.
private struct LogsSection: View {
    @Bindable var model: AppModel
    let locked: Bool
    @State private var saving = false
    @State private var problem: String?

    var body: some View {
        Section("Logs") {
            Toggle(isOn: $model.settings.keepLog) {
                RowLabel(title: "Keep a log",
                         info: "Stays on this Mac in Library/Logs/ToneDown, up to 5 MB. Turning it off deletes it. ToneDown never uploads logs.")
            }
            .disabled(locked)
            if model.settings.keepLog {
                Toggle(isOn: $model.settings.logWordsAndTitles) {
                    RowLabel(title: "Include words and titles",
                             info: "Adds the words ToneDown heard and what was playing, which helps find out why a word was bleeped by mistake.")
                }
                .disabled(locked)
                .transition(Style.row)
            }
            LabeledContent {
                HStack(spacing: Style.Space.s) {
                    if saving {
                        ProgressView().controlSize(.small)
                            .transition(.opacity.combined(with: .scale(scale: 0.6)))
                    }
                    Button("Save…") {
                        saving = true
                        problem = nil
                        Task {
                            problem = await LogSaver.save(model: model)
                            saving = false
                        }
                    }
                    .disabled(saving)
                }
            } label: {
                RowLabel(title: "Save logs", note: "One text file to read before you send it.")
            }
            if let problem {
                Text(problem).font(Style.secondary).foregroundStyle(.orange)
                    .transition(Style.row)
            }
        }
        .animation(Style.motion, value: model.settings.keepLog)
        .animation(Style.motion, value: saving)
        .animation(Style.motion, value: problem)
    }
}

/// The experimental browser extension: ToneDown hears web video inside the page before it plays.
private struct BrowserSection: View {
    @Bindable var model: AppModel

    var body: some View {
        Section {
            Toggle("Serve the browser extension", isOn: $model.settings.browserExtension)
            if model.settings.browserExtension {
                LabeledContent("Extension") {
                    Text(model.browserConnections > 0 ? "Connected" : "Not connected")
                        .foregroundStyle(.secondary)
                        .contentTransition(.opacity)
                }
                .transition(Style.row)
                if model.browsers.isEmpty {
                    Text("No Chrome, Brave, Edge or Arc profile found on this Mac.").note()
                } else {
                    LabeledContent("Browsers") {
                        HStack(spacing: Style.Space.s) {
                            Text(browserSummary).foregroundStyle(.secondary)
                            Button(model.browsers.allSatisfy(\.isRegistered) ? "Set Up Again" : "Set Up") {
                                model.setUpBrowsers()
                            }
                        }
                    }
                }
                if let error = model.browserError {
                    Text(error).font(Style.secondary).foregroundStyle(.orange)
                        .transition(Style.row)
                }
            }
        } header: {
            HStack(spacing: Style.Space.xs) {
                Text("Browser extension")
                InfoButton("Experimental. Hears a video's sound inside the page before it plays, for Chrome, Brave, Edge and Arc. Load it by hand from the Extension folder of ToneDown's source.")
            }
        }
        .animation(Style.motion, value: model.settings.browserExtension)
        .animation(Style.motion, value: model.browserConnections > 0)
        .animation(Style.motion, value: model.browserError)
        .onAppear { model.refreshBrowsers() }
    }

    private var browserSummary: String {
        let ready = model.browsers.filter(\.isRegistered).map(\.name)
        if ready.isEmpty { return "Not set up" }
        return ready.count == model.browsers.count ? "Ready: \(ready.joined(separator: ", "))"
            : "Ready: \(ready.joined(separator: ", ")). Not yet: \(model.browsers.filter { !$0.isRegistered }.map(\.name).joined(separator: ", "))"
    }
}

/// "0.2 s", "0.25 s", "2 s".
enum StatsRowText {
    static func delay(_ seconds: Double) -> String {
        let text = String(format: "%.2f", seconds)
        let trimmed = text.hasSuffix("0") ? String(text.dropLast()) : text
        return (trimmed.hasSuffix(".0") ? String(trimmed.dropLast(2)) : trimmed) + " s"
    }
}
