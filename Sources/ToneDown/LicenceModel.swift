import AppKit
import Observation
import ToneDownKit

/// The licence in the running app. The rules are in Licence.swift
/// (ToneDownKit): the official download is locked until a key is entered,
/// builds from source run without Family setup.
///
/// The licence is kept in this account's preferences, where it was entered,
/// and copied into the family policy when a parent locks accounts, so every
/// locked account runs as licensed and a parent can save changes from the
/// child's account too.
@MainActor
@Observable
final class LicenceModel {
    static let shared = LicenceModel()
    private static let log = Log("licence")
    static let windowID = "licence"

    /// From Info.plist. Nil in a build from source.
    let config = LicenceConfig(info: Bundle.main.infoDictionary ?? [:])

    private enum Key {
        static let licence = "licence"
    }

    /// The licence entered in this account.
    private(set) var savedHere: StoredLicence?
    private(set) var activating = false
    private(set) var error: String?
    /// Set by snapshots.
    private var previewAccess: LicenceAccess?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Key.licence) {
            savedHere = try? Self.decoder.decode(StoredLicence.self, from: data)
        }
    }

    // MARK: State

    var licence: StoredLicence? { savedHere ?? FamilyModel.shared.policy?.licence }

    var access: LicenceAccess {
        previewAccess ?? .resolve(config: config, licence: licence)
    }

    /// Filtering may run here. A child's account that Family setup locked
    /// always filters: a missing licence never switches off a child's
    /// protection.
    var allowsFiltering: Bool {
        access.canFilter || FamilyModel.shared.isLockedAccount
    }

    /// A licence entered in this account that the policy doesn't have yet.
    var licenceForPolicy: StoredLicence? {
        guard let savedHere, FamilyModel.shared.policy?.licence != savedHere else { return nil }
        return savedHere
    }

    // MARK: Actions

    /// Checks `key` with Dodo Payments and keeps it. Returns whether it
    /// worked. ToneDown starts filtering straight away if it was waiting
    /// for the licence.
    func activate(_ key: String) async -> Bool {
        guard let config, !activating else { return false }
        activating = true
        error = nil
        defer { activating = false }
        switch await LicenceAPI.activate(key: key, name: Self.activationName, config: config) {
        case .success(let licence):
            savedHere = licence
            if let data = try? Self.encoder.encode(licence) {
                UserDefaults.standard.set(data, forKey: Key.licence)
            }
            Self.log.notice("Licence activated, key ending \(licence.ending, privacy: .public)")
            let app = AppModel.shared
            if app.phase == .needsLicence { Task { await app.enable() } }
            Task { await FamilyModel.shared.saveLicence() }
            return true
        case .failure(let failure):
            error = failure.message
            Self.log.error("Licence not activated: \(failure.message, privacy: .public)")
            return false
        }
    }

    func clearError() { error = nil }

    var buyURL: URL? {
        previewAccess != nil ? URL(string: "https://checkout.example") : config?.buyURL
    }

    func buy() {
        guard let buyURL else { return }
        NSWorkspace.shared.open(buyURL)
    }

    /// What Dodo Payments lists the activation as. The Mac's model, never
    /// its name (which is often a person's name).
    static var activationName: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &model, &size, nil, 0)
        let name = String(decoding: model.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? "ToneDown on a Mac" : "ToneDown on \(name)"
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // MARK: Previews

    func preview(_ access: LicenceAccess?, error: String? = nil, activating: Bool = false) {
        previewAccess = access
        self.error = error
        self.activating = activating
    }
}
