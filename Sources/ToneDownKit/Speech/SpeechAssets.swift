import Foundation
import Speech

/// On-device speech model management (download/installation via AssetInventory).
public enum SpeechAssets {
    public enum Status: Sendable, Equatable {
        case unavailable          // this Mac can't run SpeechTranscriber
        case unsupportedLocale
        case notInstalled
        case downloading
        case installed
    }

    /// English variants the transcriber supports, for the language picker.
    public static func supportedEnglishLocales() async -> [Locale] {
        await SpeechTranscriber.supportedLocales
            .filter { $0.language.languageCode?.identifier == "en" }
            .sorted { $0.identifier < $1.identifier }
    }

    public static func resolvedLocale(for identifier: String) async -> Locale? {
        await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier))
    }

    public static func status(localeIdentifier: String) async -> Status {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        guard let locale = await resolvedLocale(for: localeIdentifier) else { return .unsupportedLocale }
        let installed = await SpeechTranscriber.installedLocales
        if installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            return .installed
        }
        switch await AssetInventory.status(forModules: [SpeechWindowDetector.makeTranscriber(locale: locale)]) {
        case .installed: return .installed
        case .downloading: return .downloading
        case .supported: return .notInstalled
        case .unsupported: return .unsupportedLocale
        @unknown default: return .notInstalled
        }
    }

    /// Downloads and installs the model, reporting progress (0...1).
    public static func install(localeIdentifier: String,
                               progress: @escaping @Sendable (Double) -> Void) async throws {
        guard let locale = await resolvedLocale(for: localeIdentifier) else {
            throw NSError(domain: "ToneDown", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Speech recognition doesn't support \(localeIdentifier).",
            ])
        }
        let modules: [any SpeechModule] = [SpeechWindowDetector.makeTranscriber(locale: locale)]
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            let observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { p, _ in
                progress(p.fractionCompleted)
            }
            defer { observation.invalidate() }
            try await request.downloadAndInstall()
        }
        _ = try? await AssetInventory.reserve(locale: locale)
        progress(1)
    }

    /// Gives back the speech languages ToneDown reserved, so macOS can delete
    /// their models when no other app uses them. Returns how many it released.
    @discardableResult
    public static func releaseReservations() async -> Int {
        var released = 0
        for locale in await AssetInventory.reservedLocales where await AssetInventory.release(reservedLocale: locale) {
            released += 1
        }
        return released
    }
}
