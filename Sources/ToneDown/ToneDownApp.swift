import SwiftUI
import ToneDownKit

@main
struct ToneDownApp: App {
    @State private var model: AppModel

    init() {
        // Snapshots fill the app with sample data; none of it belongs in
        // the log.
        if Snapshot.directory != nil { Log.silence() }
        // Family setup: one ToneDown per session, and none in accounts the
        // launch agent has no business in. May exit here.
        FamilyLaunch.run()
        _model = State(initialValue: AppModel.shared)
        FamilyModel.shared.start()
        if let directory = Snapshot.directory {
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                Snapshot.run(model: AppModel.shared, into: directory)
            }
        } else if let test = SelfTest.arguments {
            Task { @MainActor in await SelfTest.run(model: AppModel.shared, input: test.input, output: test.output) }
        } else if let report = SelfTest.syncReport {
            Task { @MainActor in await SelfTest.runSync(model: AppModel.shared, report: report) }
        } else if LookupTest.isRunning {
            Task { @MainActor in await LookupTest.run() }
        } else if !FamilyModel.shared.isLockedAccount {
            // A locked account can't install updates (that needs an
            // administrator). The parent updates from their own account, and
            // the copy here restarts into the new version.
            Updater.shared.start()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            Image(nsImage: QuoteGlyph.menuBarImage(active: model.isOn && model.phase == .running))
        }
        .menuBarExtraStyle(.window)

        Window("Welcome to ToneDown", id: WelcomeView.windowID) {
            WelcomeView(model: model)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(model.hasCompletedOnboarding || SelfTest.isRunning || LookupTest.isRunning || Snapshot.directory != nil
                                   ? .suppressed : .presented)
        .restorationBehavior(.disabled)

        Window("ToneDown Licence", id: LicenceModel.windowID) {
            LicenceView(licensing: LicenceModel.shared)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        Settings {
            SettingsView(model: model)
        }
    }
}
