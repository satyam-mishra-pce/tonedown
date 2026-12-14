import AVFoundation
import Foundation
import ToneDownKit

// tonedown-cli lock-test <audio> [--seeks 60] [--gain -6] [--noise -40] [--other clip.wav] [--live-audio variant.wav] [--rate 1.0]
//
// Measures the waveform lock without any audio hardware. The reference is the
// file. The live stream is built from the same audio the way a player would
// produce it: it starts somewhere, plays a few seconds, then seeks, or pauses
// and resumes. Reports how long each lock took and how far off it was.

struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        var z = state
        z = (z ^ (z >> 33)) &* 0xff51afd7ed558ccd
        z = (z ^ (z >> 33)) &* 0xc4ceb9fe1a85ec53
        return z ^ (z >> 33)
    }
}

@MainActor
func lockTest(_ options: Options) async {
    guard let path = options.positional.first else {
        fail("usage: tonedown-cli lock-test <audio> [--seeks 60] [--gain dB] [--noise dB] [--other clip] [--live-audio variant] [--rate r]")
    }
    setvbuf(stdout, nil, _IONBF, 0)
    let rate = AudioFeatures.sampleRate
    let reference: [Float]
    do { reference = try loadMono(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    var source = reference
    if let variant = options.flags["--live-audio"] {
        do { source = try loadMono(URL(fileURLWithPath: variant), rate: rate) } catch { fail("Can't read \(variant): \(error)") }
    }
    var other: [Float] = []
    if let otherPath = options.flags["--other"] {
        do { other = try loadMono(URL(fileURLWithPath: otherPath), rate: rate) } catch { fail("Can't read \(otherPath): \(error)") }
    }
    let gain = Float(pow(10, options.double("--gain", 0) / 20))
    let noise = options.flags["--noise"].flatMap(Double.init).map { Float(pow(10, $0 / 20)) } ?? 0
    let otherGain = Float(pow(10, options.double("--other-gain", -12) / 20))
    let speed = options.double("--rate", 1.0)
    let seeks = Int(options.double("--seeks", 60))
    var generator = SeededGenerator(state: UInt64(options.double("--seed", 7)))

    let clock = ContinuousClock.now
    let features = reference.withUnsafeBufferPointer { FeatureExtractor.features(of: $0) }
    let featureTime = ContinuousClock.now - clock
    let duration = Double(reference.count) / rate
    print(String(format: "%@: %.0f s, %d feature frames in %.0f ms", (path as NSString).lastPathComponent, duration,
                 features.count, Double(featureTime.components.attoseconds) / 1e15 + Double(featureTime.components.seconds) * 1000))

    let loudest = features.levels.max() ?? 1

    // Sound that has nothing to do with the file must never lock.
    if let unrelatedPath = options.flags["--unrelated"] {
        let unrelated: [Float]
        do { unrelated = try loadMono(URL(fileURLWithPath: unrelatedPath), rate: rate) } catch { fail("Can't read \(unrelatedPath): \(error)") }
        let lock = WaveformLock()
        lock.tuning = lockTuning(options)
        lock.setReference(1, features: features)
        var locks = 0, lockedSeconds = 0.0, position = 0
        while position < unrelated.count {
            let n = min(160, unrelated.count - position)
            let changes = unrelated.withUnsafeBufferPointer {
                lock.ingest(UnsafeBufferPointer(start: $0.baseAddress! + position, count: n), startTime: 100 + Double(position) / rate)
            }
            for change in changes { if case .locked = change { locks += 1 } }
            if lock.position != nil { lockedSeconds += Double(n) / rate }
            position += n
        }
        print(String(format: "Unrelated sound (%@, %.0f s): %d false locks, held for %.2f s in total, %d searches",
                     (unrelatedPath as NSString).lastPathComponent, Double(unrelated.count) / rate, locks, lockedSeconds, lock.searches))
        return
    }

    // Build the live stream.
    struct Segment {
        var liveStart: Int     // samples
        var fileStart: Double  // seconds
        var length: Int        // samples
        var resume: Bool       // continues where the last one stopped, after a pause
    }
    var live: [Float] = []
    var segments: [Segment] = []
    var filePosition = 0.0
    live.append(contentsOf: [Float](repeating: 0, count: Int(0.5 * rate)))
    for index in 0..<seeks {
        let resume = index > 0 && Double.random(in: 0..<1, using: &generator) < 0.3
        if resume || Double.random(in: 0..<1, using: &generator) < 0.25 {
            // A pause: the player sends silence.
            live.append(contentsOf: [Float](repeating: 0, count: Int(Double.random(in: 0.3...1.5, using: &generator) * rate)))
        }
        let seconds = Double.random(in: 2.0...6.0, using: &generator)
        let start = resume ? filePosition : Double.random(in: 0...(max(1, duration - 8)), using: &generator)
        guard start + seconds * speed < duration else { continue }
        let length = Int(seconds * rate)
        // A stretch that is mostly silence has nothing to lock on, and nothing to bleep.
        let firstFrame = Int(start * AudioFeatures.framesPerSecond)
        let early = features.levels[firstFrame..<min(features.count, firstFrame + 60)].filter { $0 > loudest * 0.003 }.count
        guard early >= 40 else { continue }
        segments.append(Segment(liveStart: live.count, fileStart: start, length: length, resume: resume))
        if speed == 1 {
            let from = Int(start * rate)
            live.append(contentsOf: source[from..<(from + length)])
        } else {
            // A crude speed change (resampling, so pitch moves too).
            for i in 0..<length {
                let position = start * rate + Double(i) * speed
                let k = Int(position), f = Float(position - Double(k))
                live.append(source[k] * (1 - f) + source[min(source.count - 1, k + 1)] * f)
            }
        }
        filePosition = start + seconds * speed
    }
    live.append(contentsOf: [Float](repeating: 0, count: Int(0.5 * rate)))
    for i in 0..<live.count {
        var sample = live[i] * gain
        if noise > 0 { sample += Float.random(in: -1...1, using: &generator) * noise }
        if !other.isEmpty { sample += other[i % other.count] * otherGain }
        live[i] = sample
    }

    if options.switches.contains("--trace") {
        for (index, segment) in segments.enumerated() {
            print(String(format: "  segment %2d%@: live %.2f to %.2f, file from %.2f", index, segment.resume ? "r" : " ",
                         100 + Double(segment.liveStart) / rate, 100 + Double(segment.liveStart + segment.length) / rate,
                         segment.fileStart))
        }
    }

    // Feed it in 10 ms chunks and watch the lock.
    let lock = WaveformLock()
    lock.tuning = lockTuning(options)
    lock.setReference(1, features: features)
    let base = 100.0
    struct Result { var delay: Double?; var error: Double?; var wrong = false; var lossDelay: Double? }
    var results = [Result](repeating: Result(), count: segments.count)
    var searchTimes: [Double] = []
    var wrongLockSeconds = 0.0
    var falseLocks = 0, nearLocks = 0
    let chunk = 160
    var position = 0
    var segmentIndex = -1
    while position < live.count {
        let n = min(chunk, live.count - position)
        let changes = live.withUnsafeBufferPointer {
            lock.ingest(UnsafeBufferPointer(start: $0.baseAddress! + position, count: n), startTime: base + Double(position) / rate)
        }
        position += n
        let now = Double(position) / rate
        while segmentIndex + 1 < segments.count, segments[segmentIndex + 1].liveStart < position { segmentIndex += 1 }
        if !changes.isEmpty { searchTimes.append(lock.lastSearchSeconds) }
        for change in changes {
            // A lock placed somewhere the sound isn't.
            if case .locked(let held) = change, segmentIndex >= 0, speed == 1 {
                let segment = segments[segmentIndex]
                let liveStart = Double(segment.liveStart) / rate
                if position <= segment.liveStart + segment.length {
                    let error = abs(held.offset - (segment.fileStart - (base + liveStart)))
                    if error > 0.5 { falseLocks += 1 } else if error > 0.03 { nearLocks += 1 }
                }
            }
        }
        if options.switches.contains("--trace") {
            for change in changes {
                let index = max(0, segmentIndex)
                let segment = segments[index]
                let liveStart = Double(segment.liveStart) / rate
                switch change {
                case .locked(let held):
                    let truthOffset = segment.fileStart - (base + liveStart)
                    print(String(format: "  seg %2d%@ +%4.0f ms: locked, error %+.0f ms, confidence %.2f, validFrom +%.0f ms",
                                 index, segment.resume ? "r" : " ", (now - liveStart) * 1000, (held.offset - truthOffset) * 1000,
                                 held.confidence, (held.validFrom - base - liveStart) * 1000))
                case .lost(let at):
                    print(String(format: "  seg %2d%@ +%4.0f ms: lost (break put at +%.0f ms; segment is %.0f ms long)",
                                 index, segment.resume ? "r" : " ", (now - liveStart) * 1000, (at - base - liveStart) * 1000,
                                 Double(segment.length) / rate * 1000))
                }
            }
        }
        // Which segment is playing right now, if any?
        var current: Int?
        if segmentIndex >= 0, position <= segments[segmentIndex].liveStart + segments[segmentIndex].length { current = segmentIndex }
        if let current, let held = lock.position {
            let segment = segments[current]
            let liveStart = Double(segment.liveStart) / rate
            let truthOffset = segment.fileStart - (base + liveStart)
            let error = held.offset - truthOffset
            // Only meaningful at normal speed; otherwise the offset moves.
            if abs(error) < 0.03 || speed != 1 {
                if results[current].delay == nil {
                    results[current].delay = now - liveStart
                    results[current].error = error
                }
            } else if now - liveStart > 0.25 {
                // Locked to the wrong place well after the segment began.
                results[current].wrong = true
                wrongLockSeconds += Double(n) / rate
            }
        }
        if segmentIndex >= 0, current == nil, results[segmentIndex].lossDelay == nil, lock.position == nil {
            let end = Double(segments[segmentIndex].liveStart + segments[segmentIndex].length) / rate
            results[segmentIndex].lossDelay = now - end
        }
    }

    func summarize(_ label: String, _ values: [Double]) {
        guard !values.isEmpty else { print("  \(label): none"); return }
        let sorted = values.sorted()
        func at(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))] }
        print(String(format: "  %@: median %.0f ms, p90 %.0f ms, max %.0f ms (n=%d)", label as NSString,
                     at(0.5) * 1000, at(0.9) * 1000, sorted.last! * 1000, sorted.count))
    }
    let seekResults = zip(segments, results).filter { !$0.0.resume }.map(\.1)
    let resumeResults = zip(segments, results).filter { $0.0.resume }.map(\.1)
    func within(_ list: [Result], _ limit: Double) -> Int { list.filter { ($0.delay ?? .infinity) <= limit }.count }
    print("Lock after a seek or a fresh start (\(seekResults.count)):")
    summarize("time to lock", seekResults.compactMap(\.delay))
    print("  within 250 ms: \(within(seekResults, 0.25)), 400 ms: \(within(seekResults, 0.4)), 1 s: \(within(seekResults, 1.0)), never: \(seekResults.filter { $0.delay == nil }.count)")
    print("Lock after a pause, resuming at the same place (\(resumeResults.count)):")
    summarize("time to lock", resumeResults.compactMap(\.delay))
    print("  within 250 ms: \(within(resumeResults, 0.25)), 400 ms: \(within(resumeResults, 0.4)), never: \(resumeResults.filter { $0.delay == nil }.count)")
    summarize("position error at lock", results.compactMap(\.error).map(abs))
    summarize("time to notice a break", results.compactMap(\.lossDelay))
    print(String(format: "  locks on the wrong place: %d. Locks 30 to 500 ms off: %d. Time held wrong past 250 ms: %.2f s over %d segments",
                 falseLocks, nearLocks, wrongLockSeconds, results.filter(\.wrong).count))
    summarize("search time", searchTimes)
    print("  searches: \(lock.searches)")
}

func lockTuning(_ options: Options) -> WaveformLock.Tuning {
    var tuning = WaveformLock.Tuning()
    tuning.minQuery = Int(options.double("--min-query", Double(tuning.minQuery)))
    tuning.minHintQuery = Int(options.double("--min-hint", Double(tuning.minHintQuery)))
    tuning.certainScore = Float(options.double("--certain", Double(tuning.certainScore)))
    tuning.certainMargin = Float(options.double("--certain-margin", Double(tuning.certainMargin)))
    tuning.verifyEvery = Int(options.double("--verify-every", Double(tuning.verifyEvery)))
    tuning.recentFrames = Int(options.double("--recent", Double(tuning.recentFrames)))
    return tuning
}
