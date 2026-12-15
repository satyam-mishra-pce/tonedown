import SwiftUI
import ToneDownKit

struct WelcomeView: View {
    static let windowID = "welcome"

    @Bindable var model: AppModel
    @Bindable private var licensing = LicenceModel.shared
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.openWindow) private var openWindow
    @State private var checkingModel = false
    /// Flips on first show, so the heading and steps settle in one by one.
    @State private var shown = false

    var body: some View {
        VStack(alignment: .leading, spacing: Style.Space.xl) {
            VStack(alignment: .leading, spacing: Style.Space.s) {
                GlyphView()
                    .frame(width: 45, height: 40)
                    .scaleEffect(shown || Style.reduceMotion ? 1 : 0.8)
                    .padding(.bottom, Style.Space.xs)
                    .entrance(shown)
                Text("Welcome to ToneDown")
                    .font(Style.title)
                    .entrance(shown, order: 1)
                Text("Bleeps swearing in anything your Mac plays.")
                    .foregroundStyle(.secondary)
                    .entrance(shown, order: 2)
            }

            GlassEffectContainer {
                VStack(spacing: 0) {
                    if licensing.access.isSold && !FamilyModel.shared.isLockedAccount {
                        Step(done: licensing.access.licence != nil,
                             title: "Licence",
                             note: licensing.access.licence.map { "Key ending \($0.ending)." }
                                 ?? "Enter the key from your receipt email.") {
                            Button("Enter\u{2026}") {
                                NSApp.activate()
                                openWindow(id: LicenceModel.windowID)
                            }
                            .buttonStyle(.glassProminent)
                            .tint(Color.bleep)
                            .transition(Style.swap)
                        }
                        .entrance(shown, order: 3)
                        Divider()
                    }
                    Step(done: model.permission == .authorized,
                         title: "System Audio Recording",
                         note: model.permission == .denied ? "Turn it on in System Settings." : "Lets ToneDown hear your Mac.") {
                        if model.permission == .denied {
                            Button("Open Settings") { model.openPermissionSettings() }
                                .buttonStyle(.glassProminent)
                                .tint(Color.bleep)
                                .transition(Style.swap)
                        } else {
                            Button("Allow…") { Task { await model.ensurePermission() } }
                                .buttonStyle(.glassProminent)
                                .tint(Color.bleep)
                                .transition(Style.swap)
                        }
                    }
                    .entrance(shown, order: 3)
                    Divider()
                    Step(done: model.modelStatus == .installed,
                         title: "Speech model",
                         note: modelNote) {
                        if case .downloadingModel(let progress) = model.phase {
                            ProgressView(value: progress).frame(width: 80)
                                .animation(Style.motion, value: progress)
                                .transition(Style.swap)
                        } else if checkingModel {
                            ProgressView().controlSize(.small)
                                .transition(Style.swap)
                        } else {
                            Button("Download") {
                                withAnimation(Style.quick) { checkingModel = true }
                                Task {
                                    await model.ensureModel()
                                    withAnimation(Style.quick) { checkingModel = false }
                                }
                            }
                            .buttonStyle(.glass)
                            .transition(Style.swap)
                        }
                    }
                    .entrance(shown, order: 4)
                    Divider()
                    Step(done: model.pictureSyncOn, optional: true,
                         title: "Video sync",
                         note: model.driverError ?? "Optional. Keeps lips matched.") {
                        if model.installingDriver {
                            ProgressView().controlSize(.small)
                                .transition(Style.swap)
                        } else {
                            Button("Install…") { Task { await model.installSyncDriver() } }
                                .buttonStyle(.glass)
                                .disabled(FamilyModel.shared.isEnforcing)
                                .transition(Style.swap)
                        }
                    }
                    .entrance(shown, order: 5)
                    Divider()
                    Step(done: model.settings.lookUpOnline, optional: true,
                         title: "Captions and lyrics",
                         note: "Optional. Knows words before they're said.") {
                        Button("Turn On") { model.settings.lookUpOnline = true }
                            .buttonStyle(.glass)
                            .disabled(FamilyModel.shared.isEnforcing)
                    }
                    .entrance(shown, order: 6)
                }
                .padding(.horizontal, Style.Space.l)
                .padding(.vertical, Style.Space.xs)
                .glassEffect(.regular, in: Style.card)
                .entrance(shown, order: 2)
            }

            HStack {
                Spacer()
                Button(model.isOn ? "Done" : "Start ToneDown") {
                    model.hasCompletedOnboarding = true
                    if !model.isOn { Task { await model.enable() } }
                    dismissWindow(id: Self.windowID)
                }
                .contentTransition(.interpolate)
                .buttonStyle(.glassProminent)
                .tint(Color.bleep)
                .controlSize(.large)
                .hoverLift(1.03)
                .keyboardShortcut(.defaultAction)
                .disabled(model.permission == .denied || !licensing.allowsFiltering)
            }
            .entrance(shown, order: 7)
        }
        .font(Style.body)
        .padding(32)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .animation(Style.motion, value: model.permission)
        .animation(Style.motion, value: model.modelStatus)
        .animation(Style.motion, value: model.pictureSyncOn)
        .animation(Style.motion, value: model.settings.lookUpOnline)
        .animation(Style.motion, value: model.installingDriver)
        .animation(Style.motion, value: model.driverError)
        .animation(Style.quick, value: model.isOn)
        .animation(Style.motion, value: licensing.access)
        .onAppear {
            model.refreshPermission()
            shown = true
        }
    }

    private var modelNote: String {
        switch model.modelStatus {
        case .installed: "Ready. Runs offline."
        case .unavailable: "This Mac can't run it."
        case .unsupportedLocale: "Pick English in Settings > Detection."
        default: "One-time download from Apple."
        }
    }
}

/// One setup step: a status icon, a title, a few words and the control.
private struct Step<Accessory: View>: View {
    let done: Bool
    var optional = false
    let title: String
    let note: String
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(spacing: Style.Space.m) {
            Image(systemName: done ? "checkmark.circle.fill" : optional ? "circle.dashed" : "circle")
                .font(.system(size: 17))
                .foregroundStyle(done ? Color.green : Color.secondary)
                .contentTransition(.symbolEffect(.replace))
                // A done step's check mark pops as it ticks.
                .symbolEffect(.bounce, options: .speed(1.2), value: done)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Style.bodyEmphasis)
                    .opacity(done ? 0.85 : 1)
                Text(note).note()
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.interpolate)
            }
            Spacer(minLength: Style.Space.s)
            if !done {
                accessory()
                    .hoverLift(1.04)
                    .transition(.asymmetric(insertion: Style.swap,
                                            removal: .opacity.combined(with: .scale(scale: 0.8))))
            }
        }
        .padding(.vertical, Style.Space.m)
        .animation(Style.morph, value: done)
    }
}
