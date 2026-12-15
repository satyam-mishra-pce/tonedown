import Foundation

/// ToneDown is sold: the official download asks for a one-time licence,
/// bought through Dodo Payments, before it filters anything. It's also GPL,
/// so anyone may build it from source. A build from source has no licence
/// settings in its Info.plist, and runs as a developer build: filtering
/// works, Family setup doesn't.
///
/// Three states (`LicenceAccess`):
/// - developer: built from source. Everything but Family setup.
/// - locked: the official download, no key entered yet. Nothing filters.
/// - licensed: the official download with a key. Everything.
///
/// A child's account that Family setup locked always filters, whatever the
/// licence says. ToneDown never stops protecting a child over a licence.
public struct LicenceConfig: Equatable, Sendable {
    /// Dodo Payments' API host: https://live.dodopayments.com, or
    /// https://test.dodopayments.com for test-mode keys.
    public var api: URL
    /// The Dodo product a key has to belong to.
    public var productID: String
    /// The checkout page.
    public var buyURL: URL?

    /// Info.plist keys, written by scripts/build-app.sh from release.conf.
    public static let apiKey = "TDLicenceAPI"
    public static let productKey = "TDLicenceProduct"
    public static let buyKey = "TDBuyURL"

    public init(api: URL, productID: String, buyURL: URL?) {
        self.api = api
        self.productID = productID
        self.buyURL = buyURL
    }

    /// The settings in an app's Info.plist, or nil when there are none (a
    /// build from source) or they aren't usable.
    public init?(info: [String: Any]) {
        guard let apiText = info[Self.apiKey] as? String, let api = URL(string: apiText),
              api.scheme == "https", api.host != nil,
              let product = (info[Self.productKey] as? String)?.trimmingCharacters(in: .whitespaces),
              !product.isEmpty else { return nil }
        let buy = (info[Self.buyKey] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        self.init(api: api, productID: product, buyURL: buy)
    }

    /// Test-mode keys come from test purchases and must never ship.
    public var isTestMode: Bool { api.host?.hasPrefix("test.") == true }
}

/// An activated licence. Kept in the parent's preferences, and copied into
/// the family policy so every account on the Mac sees it.
public struct StoredLicence: Codable, Equatable, Sendable {
    public var key: String
    /// Dodo's ID for this activation (`lki_…`).
    public var instanceID: String
    public var activated: Date

    public init(key: String, instanceID: String, activated: Date) {
        self.key = key
        self.instanceID = instanceID
        self.activated = activated
    }

    /// The last four characters, for showing which key it is.
    public var ending: String { String(key.suffix(4)) }
}

public enum LicenceAccess: Equatable, Sendable {
    /// Built from source: filtering works, Family setup is locked.
    case developer
    /// The official download without a licence: nothing filters until one
    /// is entered.
    case locked
    case licensed(StoredLicence)

    public static func resolve(config: LicenceConfig?, licence: StoredLicence?) -> LicenceAccess {
        guard config != nil else { return .developer }
        return licence.map(LicenceAccess.licensed) ?? .locked
    }

    /// Filtering may run (outside a locked child account, which always may).
    public var canFilter: Bool { self != .locked }

    /// Family setup may lock accounts and save changes to a lock.
    public var canUseFamily: Bool { licence != nil }

    /// The official download, which has licence rows and buttons.
    public var isSold: Bool { self != .developer }

    public var licence: StoredLicence? {
        if case .licensed(let licence) = self { return licence }
        return nil
    }
}

/// Dodo Payments' public licence endpoints. They need no API key, so
/// nothing secret ships in the app. Sent: the key, and for activation a
/// name for the activation that doesn't identify anyone ("ToneDown on
/// Mac16,1"). Nothing about what's playing.
public enum LicenceAPI {
    public enum Failure: Error, Equatable, Sendable {
        case empty
        /// 404: no such key.
        case notFound
        /// 403: the key is switched off (for example after a refund).
        case inactive
        /// 422: the key is already active on as many Macs as it allows.
        case limitReached
        /// The key belongs to another product.
        case wrongProduct
        case server(Int)
        case network(String)
        case malformed

        public var message: String {
            switch self {
            case .empty:
                "Paste the licence key from your receipt email."
            case .notFound:
                "That isn't a ToneDown licence key. Check it against the receipt email from Dodo Payments."
            case .inactive:
                "That licence key has been switched off, for example after a refund."
            case .limitReached:
                "That licence key is already active on as many Macs as it allows."
            case .wrongProduct:
                "That licence key is for a different product."
            case .server(let status):
                "Dodo Payments couldn't check the key just now (error \(status)). Try again in a while."
            case .network(let reason):
                "ToneDown couldn't reach Dodo Payments to check the key. \(reason)"
            case .malformed:
                "Dodo Payments sent an answer ToneDown doesn't understand. Try again in a while."
            }
        }
    }

    /// Keys pasted from an email often carry spaces or line breaks.
    public static func clean(_ key: String) -> String {
        key.components(separatedBy: .whitespacesAndNewlines).joined()
    }

    public static func activateRequest(config: LicenceConfig, key: String, name: String) -> URLRequest {
        request(config.api.appendingPathComponent("licenses/activate"), ["license_key": key, "name": name])
    }

    public static func validateRequest(config: LicenceConfig, licence: StoredLicence) -> URLRequest {
        request(config.api.appendingPathComponent("licenses/validate"),
                ["license_key": licence.key, "license_key_instance_id": licence.instanceID])
    }

    private static func request(_ url: URL, _ body: [String: String]) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    /// Reads the answer to an activation.
    public static func parseActivation(status: Int, data: Data, config: LicenceConfig, key: String,
                                       now: Date = Date()) -> Result<StoredLicence, Failure> {
        switch status {
        case 200, 201:
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? String, !id.isEmpty else { return .failure(.malformed) }
            if let product = (object["product"] as? [String: Any])?["product_id"] as? String,
               product != config.productID {
                return .failure(.wrongProduct)
            }
            return .success(StoredLicence(key: key, instanceID: id, activated: now))
        case 403: return .failure(.inactive)
        case 404: return .failure(.notFound)
        case 422: return .failure(.limitReached)
        default: return .failure(.server(status))
        }
    }

    /// Reads the answer to a validation: true or false when Dodo said so,
    /// nil when it couldn't be told.
    public static func parseValidation(status: Int, data: Data) -> Bool? {
        guard status == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return object["valid"] as? Bool
    }

    /// Activates `key` for this Mac.
    public static func activate(key raw: String, name: String, config: LicenceConfig,
                                session: URLSession = .shared) async -> Result<StoredLicence, Failure> {
        let key = clean(raw)
        guard !key.isEmpty else { return .failure(.empty) }
        do {
            let (data, response) = try await session.data(for: activateRequest(config: config, key: key, name: name))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return parseActivation(status: status, data: data, config: config, key: key)
        } catch {
            return .failure(.network(error.localizedDescription))
        }
    }
}
