import CoreMedia
import Foundation
import Speech
import Testing
@testable import ToneDownKit

@Suite struct TimedWordTests {
    private func run(_ text: String, _ start: Double, _ end: Double) -> AttributedString {
        var piece = AttributedString(text)
        piece.audioTimeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 1000),
                                           end: CMTime(seconds: end, preferredTimescale: 1000))
        return piece
    }

    @Test func splitsRunsIntoWords() {
        let text = run("What", 1.2, 1.5) + run(" the", 1.5, 1.74) + run(" fuck", 1.74, 1.98) + run("?", 1.98, 2.0)
        let words = TimedWord.words(from: text)
        #expect(words.map(\.text) == ["What", "the", "fuck?"])
        #expect(abs(words[2].start - 1.74) < 0.001)
        #expect(abs(words[2].end - 2.0) < 0.001)
    }

    @Test func joinsSubwordRuns() {
        let text = run(" mother", 3.0, 3.3) + run("fucker", 3.3, 3.7) + run(" who", 3.8, 4.0)
        let words = TimedWord.words(from: text)
        #expect(words.map(\.text) == ["motherfucker", "who"])
        #expect(abs(words[0].start - 3.0) < 0.001 && abs(words[0].end - 3.7) < 0.001)
    }

    @Test func distributesMultiWordRuns() {
        let words = TimedWord.words(from: run("ab cdef", 0, 1.2))
        #expect(words.map(\.text) == ["ab", "cdef"])
        #expect(abs(words[0].end - 0.4) < 0.001)
        #expect(abs(words[1].start - 0.4) < 0.001)
    }
}

@Suite struct BleepAgeTests {
    private func event(at date: Date) -> CensorEvent {
        CensorEvent(id: UUID(), text: "damn", category: .mild, range: 0..<1, leadSeconds: 0.2, missedSeconds: 0,
                    detectionLatency: 0, detectedAt: date)
    }

    @Test func aBleepFoundAheadOfPlaybackIsNotInTheFuture() {
        let now = Date()
        #expect(event(at: now.addingTimeInterval(0.3)).age(at: now) == 0)
        #expect(event(at: now).age(at: now) == 0)
        #expect(event(at: now.addingTimeInterval(-5)).age(at: now) == 5)
    }
}
