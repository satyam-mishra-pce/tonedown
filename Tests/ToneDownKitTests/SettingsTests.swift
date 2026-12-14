import CoreAudio
import Foundation
import Testing
@testable import ToneDownKit

@Suite struct SettingsTests {
    @Test func settingsFromOlderBuildsTurnPictureSyncOn() throws {
        // Saved before picture sync existed: no "syncPicture" key.
        let json = #"{"delaySeconds": 0.8, "mode": "silence", "categories": ["strong"]}"#
        let settings = try JSONDecoder().decode(ToneDownSettings.self, from: Data(json.utf8))
        #expect(settings.syncPicture)
        #expect(settings.delaySeconds == 0.8)
        #expect(settings.mode == .silence)
    }

    @Test func pictureSyncRoundTrips() throws {
        var settings = ToneDownSettings()
        settings.syncPicture = false
        let decoded = try JSONDecoder().decode(ToneDownSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.syncPicture == false)
    }

    @Test func onlyTheDriverDeviceCountsAsTheSyncDevice() {
        #expect(!SyncOutput.isSyncDevice(.unknown))
        if let speakers = try? AudioObjectID.defaultOutputDevice(), speakers.isValid,
           (try? speakers.deviceUID()) != SyncOutput.deviceUID {
            #expect(!SyncOutput.isSyncDevice(speakers))
        }
    }

    @Test func timingIsAutomaticUnlessSetByHand() throws {
        var settings = ToneDownSettings()
        #expect(settings.timing == .automatic)
        #expect(settings.effectiveDelay == 0.2)
        settings.timing = .manual
        settings.delaySeconds = 1.5
        #expect(settings.effectiveDelay == 1.5)
    }

    @Test func settingsSavedBeforeAutomaticTimingStillLoad() throws {
        // An older build's settings: no timing, no look-up choices.
        let old = #"{"mode":"silence","delaySeconds":2.0,"syncPicture":true,"customWords":["frick*"]}"#
        let settings = try JSONDecoder().decode(ToneDownSettings.self, from: Data(old.utf8))
        #expect(settings.mode == .silence)
        #expect(settings.timing == .automatic, "the delay they had becomes the manual delay, kept for when they want it")
        #expect(settings.delaySeconds == 2.0)
        #expect(settings.readAheadFiles)
        #expect(!settings.lookUpOnline, "nothing is looked up online until the user turns it on")
        #expect(!settings.identifyMusic)
        #expect(!settings.browserExtension)
        #expect(settings.customWords == ["frick*"])
    }
}
