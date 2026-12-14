import Foundation
import ToneDownKit

// tonedown-cli family-script lock --account <name> --uid <id> [--by <admin>] [--driver] [--keep-log]
// tonedown-cli family-script remove --uid <id>
//
// Prints the root script family setup runs, built by the same code the app
// uses (FamilyScripts), with default settings (and Keep a log on with --keep-log). For testing family setup with
// a test account from a terminal: pipe it to a root shell.

func familyScript(_ arguments: [String]) {
    let usage = "usage: tonedown-cli family-script lock --account <name> --uid <id> [--by <admin>] [--driver] [--keep-log] | remove --uid <id>"
    func value(_ flag: String) -> String? {
        arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
    }
    guard let uidText = value("--uid"), let uid = Int(uidText) else { fail(usage) }
    switch arguments.first {
    case "lock":
        guard let account = value("--account") else { fail(usage) }
        var settings = ToneDownSettings()
        settings.keepLog = arguments.contains("--keep-log")
        let policy = FamilyPolicy(accounts: [account], settings: settings,
                                  expectsDriver: arguments.contains("--driver"),
                                  changedBy: value("--by") ?? NSUserName())
        do {
            print(FamilyScripts.lock(policy: try policy.encoded(), accounts: [(name: account, uid: uid)]))
        } catch {
            fail("Couldn't encode the policy: \(error)")
        }
    case "remove":
        print(FamilyScripts.remove(stopIn: [uid]))
    default:
        fail(usage)
    }
}
