import SwiftUI
import ToneDownKit

/// The licence window: asks for the key from the receipt email and checks it
/// with Dodo Payments. Opened from the menu, Welcome and Settings.
struct LicenceView: View {
    @Bindable var licensing: LicenceModel
    @State var key = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Style.Space.m) {
            VStack(alignment: .leading, spacing: Style.Space.xs) {
                Text("Enter your licence key").font(Style.title)
                Text("It's in your receipt email from Dodo Payments.")
                    .foregroundStyle(.secondary)
            }
            if let licence = licensing.access.licence {
                Label("Licensed. Key ending \(licence.ending).", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .transition(Style.row)
            }
            TextField("Licence key", text: $key)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
                .autocorrectionDisabled()
                .onSubmit(activate)
            if let error = licensing.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .transition(Style.row)
            }
            Text("ToneDown sends the key to Dodo Payments to check it, and nothing else.").note()
            HStack(spacing: Style.Space.s) {
                if licensing.buyURL != nil, licensing.access.licence == nil {
                    Button("Buy ToneDown") { licensing.buy() }
                        .buttonStyle(.link)
                }
                Spacer()
                if licensing.activating {
                    ProgressView().controlSize(.small)
                        .transition(.opacity.combined(with: .scale(scale: 0.6)))
                }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Activate", action: activate)
                    .buttonStyle(.glassProminent)
                    .tint(Color.bleep)
                    .keyboardShortcut(.defaultAction)
                    .disabled(LicenceAPI.clean(key).isEmpty || licensing.activating)
            }
        }
        .font(Style.body)
        .padding(Style.Space.xl)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .buttonStyle(.glass)
        .animation(Style.motion, value: licensing.error)
        .animation(Style.motion, value: licensing.activating)
        .onAppear { if Snapshot.directory == nil { licensing.clearError() } }
    }

    private func activate() {
        guard !LicenceAPI.clean(key).isEmpty, !licensing.activating else { return }
        Task {
            if await licensing.activate(key) { dismiss() }
        }
    }
}
