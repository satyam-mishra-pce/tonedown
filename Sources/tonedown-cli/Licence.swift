import Foundation
import ToneDownKit

// tonedown-cli licence activate <key> [--product pdt_…] [--api https://test.dodopayments.com] [--name "…"]
// tonedown-cli licence validate <key> <lki_…> [--product pdt_…] [--api …]
//
// Talks to Dodo Payments with the same code the app uses (LicenceAPI), for
// testing a Family licence from a terminal. The product and API default to
// release.conf's TONEDOWN_LICENCE_PRODUCT and TONEDOWN_LICENCE_API, read from
// the environment. Activating uses up one of the key's activations.

func licenceCommand(_ arguments: [String]) async {
    let usage = """
    usage: tonedown-cli licence activate <key> [--product pdt_…] [--api https://…] [--name "…"]
           tonedown-cli licence validate <key> <instance id> [--product pdt_…] [--api https://…]
    """
    func value(_ flag: String) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
    let environment = ProcessInfo.processInfo.environment
    let info: [String: Any] = [
        LicenceConfig.apiKey: value("--api") ?? environment["TONEDOWN_LICENCE_API"] ?? "",
        LicenceConfig.productKey: value("--product") ?? environment["TONEDOWN_LICENCE_PRODUCT"] ?? "",
    ]
    guard let config = LicenceConfig(info: info) else {
        fail("Needs an https --api and a --product (or TONEDOWN_LICENCE_API and TONEDOWN_LICENCE_PRODUCT).\n\(usage)")
    }
    let positional = arguments.dropFirst().prefix { !$0.hasPrefix("--") }
    switch arguments.first {
    case "activate":
        guard let key = positional.first else { fail(usage) }
        let name = value("--name") ?? "tonedown-cli test"
        switch await LicenceAPI.activate(key: key, name: name, config: config) {
        case .success(let licence):
            print("Activated. Instance \(licence.instanceID), key ending \(licence.ending), \(config.api.host ?? "").")
        case .failure(let failure):
            fail("Not activated: \(failure.message) (\(failure))")
        }
    case "validate":
        guard positional.count >= 2 else { fail(usage) }
        let licence = StoredLicence(key: LicenceAPI.clean(positional[positional.startIndex]),
                                    instanceID: positional[positional.startIndex + 1], activated: Date())
        do {
            let (data, response) = try await URLSession.shared.data(for: LicenceAPI.validateRequest(config: config, licence: licence))
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch LicenceAPI.parseValidation(status: status, data: data) {
            case true?: print("Valid.")
            case false?: fail("Not valid.")
            case nil: fail("No answer (HTTP \(status)): \(String(decoding: data, as: UTF8.self))")
            }
        } catch {
            fail("Couldn't reach Dodo Payments: \(error.localizedDescription)")
        }
    default:
        fail(usage)
    }
}
