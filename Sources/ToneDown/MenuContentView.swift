import SwiftUI
import ToneDownKit

struct MenuContentView: View {
    @Bindable var model: AppModel
    private let family = FamilyModel.shared
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    /// State cards morph into one another in here.
    @Namespace private var glass

    var body: some View {
        GlassEffectContainer(spacing: Style.Space.m) {
            VStack(alignment: .leading, spacing: Style.Space.m) {
                header
                    .padding(.horizontal, Style.Space.m)
                    .padding(.bottom, Style.Space.xs)

                if let notice = family.notice {
                    NoticeLine(text: notice, symbol: "lock.fill")
                }

                switch model.phase {
                case .off:
                    OffCard()
                case .needsLicence:
                    LicenceCard()
                case .needsPermission:
                    if family.isLockedAccount {
                        AskAParentCard(model: model)
                    } else {
                        PermissionCard(model: model)
                    }
                case .downloadingModel(let progress):
                    ActionCard(symbol: "arrow.down.circle", title: "Downloading the speech model",
                               note: "One time. Recognition then runs on this Mac.") {
                        ProgressView(value: progress)
                            .animation(Style.motion, value: progress)
                    }
                case .starting:
                    ActionCard(symbol: nil, title: "Starting…", note: "Loading the speech model.") { EmptyView() }
                case .running:
                    if model.settings.showCaptions {
                        CaptionsCard(model: model)
                    }
                    BleepsCard(model: model)
                    SyncLine(model: model)
                    if !model.browserVideos.isEmpty {
                        BrowserLine(videos: model.browserVideos,
                                    delayed: model.engine.isDelaying && !model.browserBypassed)
                            .transition(Style.appear)
                    }
                case .failed(let message):
                    ActionCard(symbol: "exclamationmark.triangle.fill", tint: .orange,
                               title: "ToneDown couldn't start", note: message) {
                        Button("Try Again") { model.retry() }
                            .buttonStyle(.glass)
                            .hoverLift(1.04)
                    }
                }

                footer
                    .padding(.top, Style.Space.xs)
            }
            .padding(Style.Space.l)
        }
        .environment(\.glassNamespace, glass)
        .font(Style.body)
        .frame(width: 340)
        .animation(Style.morph, value: model.phase)
        .animation(Style.morph, value: model.permission)
        .animation(Style.morph, value: model.settings.showCaptions)
        .animation(Style.motion, value: model.syncState)
        .animation(Style.motion, value: model.browserVideos.isEmpty)
        .animation(Style.motion, value: family.notice)
        .animation(Style.quick, value: family.isUnlocked)
        .onAppear { model.refreshPermission() }
    }

    private var header: some View {
        HStack(spacing: Style.Space.m) {
            HeaderGlyph(active: model.isOn)
                .frame(width: 27, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text("ToneDown")
                    .font(Style.title)
                StatusLine(model: model)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: Style.Space.s)
            Toggle("Filter swearing", isOn: $model.isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .tint(Color.bleep)
        }
    }

    private var footer: some View {
        HStack(spacing: Style.Space.s) {
            IconButton(symbol: "gearshape", help: "Settings") {
                NSApp.activate()
                openSettings()
            }
            .keyboardShortcut(",")
            IconButton(symbol: "questionmark", help: "How ToneDown works", action: showWelcome)
            Spacer()
            if family.isLockedAccount {
                Image(systemName: family.isUnlocked ? "lock.open.fill" : "lock.fill")
                    .foregroundStyle(.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: Style.iconButton, height: Style.iconButton)
                    .help(family.isUnlocked ? "Unlocked by \(family.unlockedBy ?? "a parent")"
                          : "Locked by a parent")
            }
            IconButton(symbol: "power", help: "Quit ToneDown") { family.quit() }
                .keyboardShortcut("q")
        }
    }

    private func showWelcome() {
        NSApp.activate()
        openWindow(id: WelcomeView.windowID)
    }
}

// MARK: - Header

/// The mark: the bleep bar fades in when filtering turns on, and the mark
/// gives a small pop.
private struct HeaderGlyph: View {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            GlyphView(active: false).opacity(active ? 0 : 1)
            GlyphView(active: true).opacity(active ? 1 : 0)
        }
        .animation(Style.quick, value: active)
        .keyframeAnimator(initialValue: 1.0, trigger: active) { content, scale in
            content.scaleEffect(reduceMotion ? 1 : scale)
        } keyframes: { _ in
            CubicKeyframe(1.12, duration: 0.1)
            SpringKeyframe(1.0, duration: 0.35, spring: .bouncy)
        }
    }
}

/// Under the name: what ToneDown is doing. While filtering, an icon says
/// how it is finding the words and the text names what is playing.
private struct StatusLine: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: Style.Space.xs) {
            if let symbol {
                Image(systemName: symbol)
                    .contentTransition(.symbolEffect(.replace))
                    .transition(.opacity.combined(with: .scale(scale: 0.5)))
            }
            Text(text)
                .lineLimit(1)
                .truncationMode(.middle)
                .contentTransition(.numericText())
        }
        .animation(Style.quick, value: symbol)
        .animation(Style.quick, value: text)
        .font(Style.secondary)
        .foregroundStyle(.secondary)
        .help(help)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(help.isEmpty ? text : "\(help) \(text)")
    }

    private var filtering: Bool { model.phase == .running && !model.pausedForOtherSession }

    private var symbol: String? {
        guard filtering else { return nil }
        return switch model.method {
        case .readingAhead: "doc.text.magnifyingglass"
        case .following: "captions.bubble"
        case .listening: model.readAhead.phase != .idle ? "doc.text.magnifyingglass" : "ear"
        }
    }

    private var text: String {
        guard filtering else {
            return model.phase == .off ? "Off" : model.statusLine
        }
        switch model.method {
        case .readingAhead(let title):
            return title.isEmpty ? "Read ahead" : title
        case .following(let title):
            return title.isEmpty ? "Following captions" : title
        case .listening:
            if model.readAhead.phase != .idle, let title = model.readAhead.title {
                let percent = Int((model.readAhead.scanned * 100).rounded())
                return percent >= 100 ? title : "\(title), \(percent)%"
            }
            return model.deviceInfo?.outputDeviceName ?? "Listening"
        }
    }

    private var help: String {
        guard filtering else { return "" }
        return switch model.method {
        case .readingAhead: "Read ahead:"
        case .following: "Following captions:"
        case .listening: model.readAhead.phase != .idle ? "Reading the file ahead:" : "Listening live on"
        }
    }
}

/// A round glass button with only an icon. The name is in the tooltip and
/// for VoiceOver.
struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var presses = 0

    var body: some View {
        Button {
            presses += 1
            action()
        } label: {
            Image(systemName: symbol)
                .frame(width: Style.iconButton, height: Style.iconButton)
                .symbolEffect(.bounce, options: .speed(1.5), value: presses)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .hoverLift()
        .tint(nil)
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Cards

/// A glass card for a state that needs something done: an icon, a title,
/// one line, and the control.
private struct ActionCard<Accessory: View>: View {
    let symbol: String?
    var tint: Color = .secondary
    let title: String
    var note: String?
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Style.Space.s) {
            Group {
                if let symbol {
                    Image(systemName: symbol).foregroundStyle(tint)
                        .bounceOnAppear()
                } else {
                    ProgressView().controlSize(.mini)
                }
            }
            .frame(width: Style.iconColumn)
            VStack(alignment: .leading, spacing: Style.Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Style.bodyEmphasis)
                        .contentTransition(.interpolate)
                    if let note {
                        Text(note).note()
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .contentTransition(.interpolate)
                    }
                }
                accessory()
            }
        }
        .glassCard(id: "state")
        .transition(Style.swap)
    }
}

private struct OffCard: View {
    var body: some View {
        ActionCard(symbol: "speaker.wave.2", title: "Sound plays normally") { EmptyView() }
    }
}

private struct PermissionCard: View {
    let model: AppModel

    var body: some View {
        if model.permission == .denied {
            ActionCard(symbol: "waveform.badge.mic", tint: .orange, title: "Allow System Audio Recording",
                       note: "Turn on ToneDown in Screen & System Audio Recording.") {
                Button("Open System Settings") { model.openPermissionSettings() }
                    .buttonStyle(.glassProminent)
                    .tint(Color.bleep)
                    .hoverLift(1.04)
            }
        } else {
            ActionCard(symbol: "waveform.badge.mic", tint: .orange, title: "Allow System Audio Recording",
                       note: "So ToneDown can hear what your Mac plays.") {
                Button("Allow…") { Task { await model.enable() } }
                    .buttonStyle(.glassProminent)
                    .tint(Color.bleep)
                    .hoverLift(1.04)
            }
        }
    }
}

/// The official download before its licence key is entered.
private struct LicenceCard: View {
    @Environment(\.openWindow) private var openWindow
    private let licensing = LicenceModel.shared

    var body: some View {
        ActionCard(symbol: "key", tint: .orange, title: "Enter your licence key",
                   note: "It's in your receipt email. ToneDown starts as soon as it's in.") {
            HStack(spacing: Style.Space.s) {
                Button("Enter Licence\u{2026}") {
                    NSApp.activate()
                    openWindow(id: LicenceModel.windowID)
                }
                .buttonStyle(.glassProminent)
                .tint(Color.bleep)
                .hoverLift(1.04)
                if licensing.buyURL != nil {
                    Button("Buy") { licensing.buy() }
                        .buttonStyle(.glass)
                        .hoverLift(1.04)
                }
            }
        }
    }
}

/// A locked account without the System Audio Recording permission. The
/// permission belongs to this account, so the parent has to give it here.
private struct AskAParentCard: View {
    let model: AppModel

    var body: some View {
        ActionCard(symbol: "person.2.badge.key", tint: .orange, title: "Ask a parent to finish setup",
                   note: "A parent needs to allow System Audio Recording here.") {
            if model.permission == .denied {
                Button("Open System Settings") { model.openPermissionSettings() }
                    .buttonStyle(.glass)
                    .hoverLift(1.04)
                    .transition(Style.swap)
            } else {
                Button("Allow…") { Task { await model.enable() } }
                    .buttonStyle(.glass)
                    .hoverLift(1.04)
                    .transition(Style.swap)
            }
        }
    }
}

/// One compact line with an icon in the same column as the cards' icons.
private struct NoticeLine: View {
    let text: String
    let symbol: String
    var tint: Color = .secondary

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Style.Space.s) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .frame(width: Style.iconColumn)
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(Style.secondary)
        .padding(.horizontal, Style.Space.m)
        .transition(Style.appear)
    }
}

// MARK: - Captions

/// Live captions synced to what you're hearing, with bleeped words masked.
private struct CaptionsCard: View {
    let model: AppModel

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let playhead = model.playhead
            let rate = model.engine.sampleRate
            let heard = model.captions.filter { $0.range.lowerBound <= playhead }.suffix(18)
            let recent = heard.last.map { Double(playhead - $0.range.upperBound) / rate < 8 } ?? false

            Group {
                if recent {
                    CaptionFlow(words: Array(heard), events: model.events, filter: model.filter)
                        .transition(Style.swap)
                } else {
                    Text("Listening for speech…")
                        .foregroundStyle(.secondary)
                        .transition(Style.swap)
                }
            }
            .font(Style.body)
            .animation(Style.motion, value: recent)
            .glassCard(id: "captions")
        }
        .transition(Style.appear)
    }
}

private struct CaptionFlow: View {
    let words: [CaptionWord]
    let events: [CensorEvent]
    let filter: ProfanityFilter

    var body: some View {
        // Build one Text so it wraps naturally; bleeped words get a coloured mask.
        words.reduce(Text("")) { text, word in
            let isCensored = word.isBleeped(by: events, filter: filter)
            let piece = isCensored
                ? Text(ProfanityFilter.masked(word.text)).foregroundStyle(Color.bleep).fontWeight(.semibold)
                : Text(word.text)
            return Text("\(text)\(piece) ")
        }
        .lineLimit(3, reservesSpace: false)
        .truncationMode(.head)
        .fixedSize(horizontal: false, vertical: true)
        // New words slide the line along instead of jumping.
        .contentTransition(.interpolate)
        .animation(Style.quick, value: words.last?.id)
    }
}

// MARK: - Bleeps

/// The two counts, then the last few bleeps.
private struct BleepsCard: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: Style.Space.m) {
            HStack(spacing: Style.Space.xl) {
                stat(value: "\(model.censoredCount)", label: "bleeped")
                stat(value: onTime, label: "caught")
                    .help("Bleeps that began by the end of the word's first sound.")
                Spacer(minLength: 0)
            }
            let recent = Array(model.events.prefix(3))
            if !recent.isEmpty {
                Divider()
                    .transition(.opacity)
                VStack(alignment: .leading, spacing: Style.Space.s) {
                    Text("Recently bleeped")
                        .note()
                    ForEach(recent) { event in
                        HStack(alignment: .firstTextBaseline) {
                            Text(event.masked)
                                .font(Style.body.monospaced())
                                .foregroundStyle(Color.bleep)
                            Spacer()
                            BleepAge(event: event)
                        }
                        .transition(Style.slideIn)
                    }
                }
                .transition(Style.appear)
            }
        }
        .glassCard(id: "state")
        .animation(Style.morph, value: model.censoredCount)
        .animation(Style.morph, value: model.events.first?.id)
        .transition(Style.swap)
    }

    private var onTime: String {
        guard model.censoredCount > 0 else { return "–" }
        return "\(Int((Double(model.caughtInTimeCount) / Double(model.censoredCount) * 100).rounded()))%"
    }

    private func stat(value: String, label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Style.Space.xs) {
            Text(value).font(Style.title).monospacedDigit()
                .contentTransition(.numericText())
                .animation(Style.quick, value: value)
            Text(label).note()
        }
    }
}

/// Only when video sync isn't working: what's wrong, and the fix.
private struct SyncLine: View {
    @Bindable var model: AppModel

    var body: some View {
        switch model.syncState {
        case .active:
            EmptyView()
        case .pausedForCall:
            NoticeLine(text: "Video sync paused during your call", symbol: "phone")
        case .failed(let message):
            NoticeLine(text: "Video sync didn't start", symbol: "exclamationmark.triangle.fill", tint: .orange)
                .help(message)
        case .unavailable, .off:
            HStack(spacing: Style.Space.s) {
                NoticeLine(text: "Sound trails video by \(StatsRowText.delay(model.currentDelay))",
                           symbol: "exclamationmark.triangle.fill", tint: .orange)
                    .padding(.trailing, -Style.Space.m)
                Spacer(minLength: Style.Space.xs)
                if !model.driverInstalled {
                    Button("Fix…") { Task { await model.installSyncDriver() } }
                        .disabled(model.installingDriver)
                        .transition(Style.swap)
                } else if !model.settings.syncPicture {
                    Button("Fix") { model.settings.syncPicture = true }
                        .transition(Style.swap)
                }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .animation(Style.motion, value: model.driverInstalled)
            .animation(Style.motion, value: model.settings.syncPicture)
            .animation(Style.quick, value: model.installingDriver)
        }
    }
}

/// Videos ToneDown hears ahead of time through the browser extension.
private struct BrowserLine: View {
    let videos: [BrowserBridge.Video]
    /// Whether the browser's sound still goes through the delay (something
    /// audible in it can't be heard ahead).
    let delayed: Bool

    var body: some View {
        let unreadable = videos.filter { $0.failure != nil }
        NoticeLine(text: text(unreadable: unreadable.count),
                   symbol: unreadable.isEmpty ? "globe" : "exclamationmark.triangle.fill",
                   tint: unreadable.isEmpty ? .secondary : .orange)
            .lineLimit(1)
            .help(videos.map { video in
                video.failure.map { "\(video.title): \($0)" } ?? video.title
            }.joined(separator: "\n"))
    }

    private func text(unreadable: Int) -> String {
        if unreadable == 0 {
            if delayed { return "Listening ahead in your browser, through the delay" }
            return videos.count == 1 ? "Listening ahead in your browser, no delay"
                : "Listening ahead to \(videos.count) browser videos, no delay"
        }
        return unreadable == 1 ? "One browser video can't be heard ahead"
            : "\(unreadable) browser videos can't be heard ahead"
    }
}

/// "now" for the first second, then "5s ago". Never "in 0s": a bleep is
/// found just before its word plays.
private struct BleepAge: View {
    let event: CensorEvent

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let age = event.age(at: context.date)
            Group {
                if age < 1 {
                    Text("now")
                } else {
                    Text(context.date.addingTimeInterval(-age), format: .relative(presentation: .numeric, unitsStyle: .narrow))
                }
            }
            .note()
            .monospacedDigit()
            .contentTransition(.numericText())
            .animation(Style.quick, value: Int(age))
        }
    }
}
