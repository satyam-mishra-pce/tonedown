import Foundation
import Testing
@testable import ToneDownKit

@Suite struct LicenceTests {
    let config = LicenceConfig(api: URL(string: "https://test.dodopayments.com")!, productID: "pdt_family",
                               buyURL: URL(string: "https://test.checkout.dodopayments.com/buy/pdt_family"))
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Config

    @Test func buildsFromSourceAreDeveloperBuilds() {
        #expect(LicenceConfig(info: [:]) == nil)
        let access = LicenceAccess.resolve(config: nil, licence: nil)
        #expect(access == .developer)
        #expect(access.canFilter, "a build from source filters")
        #expect(!access.canUseFamily, "but has no Family setup")
        #expect(!access.isSold)
    }

    @Test func configComesFromInfoPlistAndNeedsHttps() {
        let info: [String: Any] = [LicenceConfig.apiKey: "https://live.dodopayments.com",
                                   LicenceConfig.productKey: " pdt_x ",
                                   LicenceConfig.buyKey: "https://checkout.dodopayments.com/buy/pdt_x"]
        let read = LicenceConfig(info: info)
        #expect(read?.productID == "pdt_x")
        #expect(read?.isTestMode == false)
        #expect(read?.buyURL?.host == "checkout.dodopayments.com")
        #expect(config.isTestMode)

        var plain = info
        plain[LicenceConfig.apiKey] = "http://live.dodopayments.com"
        #expect(LicenceConfig(info: plain) == nil, "never send keys over plain http")
        var noProduct = info
        noProduct[LicenceConfig.productKey] = ""
        #expect(LicenceConfig(info: noProduct) == nil)
        var badBuy = info
        badBuy[LicenceConfig.buyKey] = "javascript:alert(1)"
        #expect(LicenceConfig(info: badBuy)?.buyURL == nil)
    }

    // MARK: The official download

    @Test func theOfficialDownloadIsLockedUntilThereIsALicence() {
        let locked = LicenceAccess.resolve(config: config, licence: nil)
        #expect(locked == .locked)
        #expect(!locked.canFilter)
        #expect(!locked.canUseFamily)
        #expect(locked.isSold)

        let licence = StoredLicence(key: "ABCD-1234-WXYZ", instanceID: "lki_1", activated: start)
        let licensed = LicenceAccess.resolve(config: config, licence: licence)
        #expect(licensed == .licensed(licence))
        #expect(licensed.canFilter)
        #expect(licensed.canUseFamily)
        #expect(licensed.licence?.ending == "WXYZ")
    }

    // MARK: Dodo Payments

    @Test func activationRequestSendsOnlyTheKeyAndAName() throws {
        let request = LicenceAPI.activateRequest(config: config, key: "KEY-1", name: "ToneDown on Mac16,1")
        #expect(request.url?.absoluteString == "https://test.dodopayments.com/licenses/activate")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil, "public endpoint: no API key in the app")
        let body = try #require(request.httpBody)
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(object == ["license_key": "KEY-1", "name": "ToneDown on Mac16,1"])
    }

    @Test func pastedKeysLoseTheirWhitespace() {
        #expect(LicenceAPI.clean("  ABCD-1234\n-WXYZ \t") == "ABCD-1234-WXYZ")
    }

    @Test func activationAnswers() {
        let ok = Data(#"{"id":"lki_9","business_id":"b","name":"n","license_key_id":"lic_1","created_at":"2026-12-15T00:00:00Z","product":{"product_id":"pdt_family","name":"ToneDown Family"},"customer":{"customer_id":"c","name":"Sam","email":"s@example.com"}}"#.utf8)
        let result = LicenceAPI.parseActivation(status: 201, data: ok, config: config, key: "K", now: start)
        #expect(result == .success(StoredLicence(key: "K", instanceID: "lki_9", activated: start)))

        let other = Data(#"{"id":"lki_9","product":{"product_id":"pdt_other"}}"#.utf8)
        #expect(LicenceAPI.parseActivation(status: 201, data: other, config: config, key: "K") == .failure(.wrongProduct))
        #expect(LicenceAPI.parseActivation(status: 201, data: Data("{}".utf8), config: config, key: "K") == .failure(.malformed))
        #expect(LicenceAPI.parseActivation(status: 403, data: Data(), config: config, key: "K") == .failure(.inactive))
        #expect(LicenceAPI.parseActivation(status: 404, data: Data(), config: config, key: "K") == .failure(.notFound))
        #expect(LicenceAPI.parseActivation(status: 422, data: Data(), config: config, key: "K") == .failure(.limitReached))
        #expect(LicenceAPI.parseActivation(status: 500, data: Data(), config: config, key: "K") == .failure(.server(500)))
    }

    @Test func validationAnswers() {
        #expect(LicenceAPI.parseValidation(status: 200, data: Data(#"{"valid":true}"#.utf8)) == true)
        #expect(LicenceAPI.parseValidation(status: 200, data: Data(#"{"valid":false}"#.utf8)) == false)
        #expect(LicenceAPI.parseValidation(status: 500, data: Data()) == nil)
    }

    // MARK: The policy

    @Test func policyCarriesTheLicenceAndOldPoliciesStillLoad() throws {
        let licence = StoredLicence(key: "K", instanceID: "lki_1", activated: start)
        let policy = FamilyPolicy(accounts: ["kid"], settings: ToneDownSettings(), expectsDriver: false,
                                  changedBy: "parent", licence: licence)
        let decoded = try FamilyPolicy.decode(policy.encoded())
        #expect(decoded.licence == licence)

        // Saved before licences existed.
        let json = #"{"version":1,"accounts":["kid"],"settings":{},"expectsDriver":false,"seen":{},"changed":"2026-12-12T10:00:00Z","changedBy":"parent"}"#
        let old = try FamilyPolicy.decode(Data(json.utf8))
        #expect(old.licence == nil)
    }

    @Test func onlyChangesToTheLockNeedALicence() throws {
        let policy = FamilyPolicy(accounts: ["kid"], settings: ToneDownSettings(), expectsDriver: false,
                                  changedBy: "parent")
        let read = try #require(policy.edited(accounts: ["kid"], settings: nil, recordLengths: ["kid": 40], markRead: true))
        #expect(!policy.changesLock(read), "marking notes as read is free")

        let licence = StoredLicence(key: "K", instanceID: "lki_1", activated: start)
        let paid = try #require(policy.edited(accounts: ["kid"], settings: nil, recordLengths: [:], markRead: false,
                                              licence: licence))
        #expect(paid.licence == licence)
        #expect(!policy.changesLock(paid), "adding a licence is free")

        let more = try #require(policy.edited(accounts: ["kid", "kid2"], settings: nil, recordLengths: [:], markRead: false))
        #expect(policy.changesLock(more))
        var quieter = ToneDownSettings()
        quieter.mode = .silence
        let changed = try #require(policy.edited(accounts: ["kid"], settings: quieter, recordLengths: [:], markRead: false))
        #expect(policy.changesLock(changed))
    }
}
