import Foundation
import Testing
@testable import ToneDownKit

/// A deterministic stand-in for speech: a few tones whose pitches and levels
/// jump every 40 to 90 ms, so every stretch sounds different from the others.
private func syntheticAudio(seconds: Double, seed: UInt64, rate: Double = AudioFeatures.sampleRate) -> [Float] {
    var state = seed
    func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double((state >> 33) % 1_000_000) / 1_000_000
    }
    var samples: [Float] = []
    samples.reserveCapacity(Int(seconds * rate))
    var phases = [0.0, 0.0, 0.0]
    while samples.count < Int(seconds * rate) {
        let length = Int((0.04 + 0.05 * next()) * rate)
        let frequencies = [200 + 600 * next(), 900 + 1800 * next(), 2800 + 2500 * next()]
        let levels = [0.2 + 0.3 * next(), 0.05 + 0.25 * next(), 0.02 + 0.15 * next()]
        for _ in 0..<length {
            var value = 0.0
            for k in 0..<3 {
                phases[k] += 2 * .pi * frequencies[k] / rate
                value += levels[k] * sin(phases[k])
            }
            samples.append(Float(value))
        }
    }
    return Array(samples.prefix(Int(seconds * rate)))
}

private func feed(_ lock: WaveformLock, _ samples: ArraySlice<Float>, at time: inout Double) -> [WaveformLock.Change] {
    var changes: [WaveformLock.Change] = []
    var index = samples.startIndex
    while index < samples.endIndex {
        let end = min(samples.endIndex, index + 160)
        let chunk = Array(samples[index..<end])
        changes += chunk.withUnsafeBufferPointer { lock.ingest($0, startTime: time) }
        time += Double(chunk.count) / AudioFeatures.sampleRate
        index = end
    }
    return changes
}

@Suite struct WaveformLockTests {
    private let rate = AudioFeatures.sampleRate

    @Test func featuresIgnoreVolume() {
        let audio = syntheticAudio(seconds: 3, seed: 11)
        let quiet = audio.map { $0 * 0.02 }
        let a = audio.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) }
        let b = quiet.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) }
        #expect(a.count == b.count)
        #expect(a.count == (audio.count - AudioFeatures.frameLength) / AudioFeatures.hop + 1)
        let query = FeatureQuery(b, from: 50, length: 40)!
        #expect(query.score(a, at: 50) > 0.999)
        #expect(query.score(a, at: 120) < 0.6, "a different stretch doesn't match")
    }

    @Test func locksOntoTheRightPlaceAndFollowsASeek() {
        let file = syntheticAudio(seconds: 40, seed: 3)
        let lock = WaveformLock()
        lock.setReference(7, features: file.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) })

        var now = 500.0
        // The player starts 12.34 s into the file, at a third of the level.
        let firstStart = now
        let first = file[Int(12.34 * rate)..<Int(15.34 * rate)].map { $0 * 0.3 }
        var changes = feed(lock, first[...], at: &now)
        guard case .locked(let found)? = changes.first else {
            Issue.record("no lock: \(changes)")
            return
        }
        #expect(found.reference == 7)
        #expect(abs(found.offset - (12.34 - firstStart)) < 0.005, "off by \(found.offset - (12.34 - firstStart)) s")
        #expect(found.verifiedThrough - firstStart < 0.4, "locked \(found.verifiedThrough - firstStart) s in")
        let held = lock.position!
        #expect(abs(held.fileTime(atLive: now) - 15.34) < 0.005)

        // A seek to 30 s: the old place is dropped and the new one found.
        let seekAt = now
        changes = feed(lock, file[Int(30.0 * rate)..<Int(32.0 * rate)].map { $0 * 0.3 }[...], at: &now)
        guard changes.count >= 2, case .lost(let lostAt) = changes[0], case .locked(let second) = changes[1] else {
            Issue.record("expected lost then locked: \(changes)")
            return
        }
        #expect(abs(lostAt - seekAt) < 0.06, "break put \(lostAt - seekAt) s from the seek")
        #expect(abs(second.offset - (30.0 - seekAt)) < 0.005)
        #expect(second.verifiedThrough - seekAt < 0.4)
    }

    @Test func aPauseEndsTheLockAndResumingFindsTheSamePlaceFast() {
        let file = syntheticAudio(seconds: 30, seed: 5)
        let lock = WaveformLock()
        lock.setReference(1, features: file.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) })
        var now = 0.0
        _ = feed(lock, file[Int(4.0 * rate)..<Int(7.0 * rate)], at: &now)
        #expect(lock.position != nil)

        let pausedAt = now
        var changes = feed(lock, [Float](repeating: 0, count: Int(1.0 * rate))[...], at: &now)
        guard case .lost(let lostAt)? = changes.first else {
            Issue.record("the pause wasn't noticed: \(changes)")
            return
        }
        #expect(abs(lostAt - pausedAt) < 0.06)
        #expect(lock.position == nil)

        let resumedAt = now
        changes = feed(lock, file[Int(7.0 * rate)..<Int(9.0 * rate)], at: &now)
        guard case .locked(let again)? = changes.first else {
            Issue.record("no lock after resuming: \(changes)")
            return
        }
        #expect(abs(again.offset - (7.0 - resumedAt)) < 0.005)
        #expect(again.verifiedThrough - resumedAt < 0.2, "resumed lock took \(again.verifiedThrough - resumedAt) s")
    }

    @Test func soundFromSomethingElseNeverLocks() {
        let file = syntheticAudio(seconds: 40, seed: 21)
        let other = syntheticAudio(seconds: 20, seed: 99)
        let lock = WaveformLock()
        lock.setReference(1, features: file.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) })
        var now = 0.0
        let changes = feed(lock, other[...], at: &now)
        #expect(changes.isEmpty)
        #expect(lock.position == nil)
    }

    @Test func removingTheFileEndsTheLock() {
        let file = syntheticAudio(seconds: 20, seed: 8)
        let lock = WaveformLock()
        lock.setReference(1, features: file.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) })
        var now = 0.0
        _ = feed(lock, file[Int(2.0 * rate)..<Int(5.0 * rate)], at: &now)
        #expect(lock.position != nil)
        let changes = lock.removeReference(1)
        #expect(changes.count == 1)
        #expect(lock.position == nil)
        #expect(!lock.hasReferences)
    }
}

@Suite struct MediaFileProbeTests {
    @Test func findsAFileThisProcessHasOpen() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tonedown-probe-\(UUID().uuidString).m4a")
        FileManager.default.createFile(atPath: url.path, contents: Data([0, 1, 2, 3]))
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let found = MediaFileProbe.openMediaFiles(of: getpid()).map { $0.resolvingSymlinksInPath().path }
        #expect(found.contains(url.resolvingSymlinksInPath().path))
        try handle.close()
        let after = MediaFileProbe.openMediaFiles(of: getpid()).map { $0.resolvingSymlinksInPath().path }
        #expect(!after.contains(url.resolvingSymlinksInPath().path))
    }

    @Test func ignoresAppResourcesAndOtherFileTypes() {
        #expect(MediaFileProbe.isUninteresting("/Applications/Player.app/Contents/Resources/ding.aiff"))
        #expect(MediaFileProbe.isUninteresting("/System/Library/Sounds/Glass.aiff"))
        #expect(!MediaFileProbe.isUninteresting("/Users/me/Movies/film.mp4"))
        #expect(MediaFileProbe.extensions.contains("mkv"))
        #expect(!MediaFileProbe.extensions.contains("txt"))
    }
}
