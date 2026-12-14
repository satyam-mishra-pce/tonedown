import Foundation
import Testing
@testable import ToneDownKit

struct RemovalPlanTests {
    let library = URL(fileURLWithPath: "/Users/someone/Library")

    @Test func removesOnlyToneDownsOwnFiles() {
        let files = RemovalPlan.userFiles(library: library, bundleID: "dev.tonedown.ToneDown")
        #expect(!files.isEmpty)
        for url in files {
            // Every path is inside the Library, at least two levels down, and named for ToneDown.
            #expect(url.path.hasPrefix(library.path + "/"))
            #expect(url.pathComponents.count >= library.pathComponents.count + 2)
            #expect(url.lastPathComponent.hasPrefix("dev.tonedown.ToneDown") || url.lastPathComponent == "ToneDown")
        }
    }

    @Test func coversSettingsCachesAndSupport() {
        let paths = RemovalPlan.userFiles(library: library, bundleID: "dev.tonedown.ToneDown").map(\.path)
        #expect(paths.contains("/Users/someone/Library/Preferences/dev.tonedown.ToneDown.plist"))
        #expect(paths.contains("/Users/someone/Library/Caches/dev.tonedown.ToneDown"))
        #expect(paths.contains("/Users/someone/Library/Application Support/ToneDown"))
        #expect(paths.contains("/Users/someone/Library/Logs/ToneDown"))
        // The bridge socket lives in the support folder that gets removed.
        #expect(BrowserBridge.socketURL.deletingLastPathComponent().lastPathComponent == "ToneDown")
    }
}

struct SystemRemovalTests {
    @Test func familySetupGoesBeforeTheDriver() throws {
        let command = try #require(RemovalPlan.systemCommand(driver: true, family: true, stopAgentIn: [502]))
        let family = try #require(command.range(of: "rm -f '/Library/LaunchAgents/dev.tonedown.family.plist'"))
        let driver = try #require(command.range(of: "killall coreaudiod"))
        #expect(family.lowerBound < driver.lowerBound)
        #expect(command.contains("chflags -R nosappnd"))
    }

    @Test func nothingToDoWithoutEither() {
        #expect(RemovalPlan.systemCommand(driver: false, family: false, stopAgentIn: []) == nil)
        #expect(RemovalPlan.systemCommand(driver: true, family: false, stopAgentIn: [])?.contains("dev.tonedown.family") == false)
    }
}

struct AppLocationTests {
    @Test func anOrdinaryFolderIsMovable() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = folder.appendingPathComponent("ToneDown.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AppLocation.original(of: app) == app)
        #expect(AppLocation.of(app) == .folder(app))
    }

    @Test func theSystemVolumeIsReadOnlyButNotADiskImage() {
        let app = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        #expect(AppLocation.of(app) == .readOnly(app))
        #expect(!AppLocation.isDiskImage(URL(fileURLWithPath: "/")))
    }
}
