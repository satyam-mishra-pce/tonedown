import AVFoundation
import Foundation
import ToneDownKit

// tonedown-cli simulate-file <movie> --audio <its sound.wav> [--play "0:30,95:20,p2,40:15"]
//                            [--delay 0.25] [--truth truth.json] [--preroll 2] [--live] [--out heard.wav]
//
// Plays a local file the way a player would, with seeks and pauses, through
// the real delay line with read-ahead attached. No audio hardware involved.
// `--play` is a list of steps: "start:seconds" plays from a position in the
// file, "pN" pauses for N seconds. `--live` also runs the live detector, as
// the app does until read-ahead covers the sound.

@MainActor
func simulateFile(_ options: Options) async {
    guard let path = options.positional.first, let audioPath = options.flags["--audio"] else {
        fail("usage: tonedown-cli simulate-file <movie> --audio <sound.wav> [--play steps] [--delay s] [--truth t.json]")
    }
    setvbuf(stdout, nil, _IOLBF, 0)
    let rate = 48_000.0
    let source: [Float]
    do { source = try loadStereo(URL(fileURLWithPath: audioPath), rate: rate) } catch { fail("Can't read \(audioPath): \(error)") }
    let sourceFrames = source.count / 2
    let delay = options.double("--delay", 0.25)
    let preroll = options.double("--preroll", 2)

    // The player's script.
    enum Step { case play(from: Double, seconds: Double), pause(Double) }
    var steps: [Step] = []
    for item in (options.flags["--play"] ?? "0:\(Int(Double(sourceFrames) / rate))").split(separator: ",") {
        if item.hasPrefix("p"), let seconds = Double(item.dropFirst()) {
            steps.append(.pause(seconds))
        } else {
            let parts = item.split(separator: ":").compactMap { Double($0) }
            guard parts.count == 2 else { fail("Bad step \(item)") }
            steps.append(.play(from: parts[0], seconds: min(parts[1], Double(sourceFrames) / rate - parts[0])))
        }
    }
    // The stream the player sends, and where each file moment lands in it.
    var stream: [Float] = []
    var segments: [(streamStart: Double, fileStart: Double, seconds: Double)] = []
    for step in steps {
        switch step {
        case .pause(let seconds):
            stream.append(contentsOf: [Float](repeating: 0, count: Int(seconds * rate) * 2))
        case .play(let from, let seconds):
            segments.append((Double(stream.count / 2) / rate, from, seconds))
            let lo = Int(from * rate) * 2, hi = min(source.count, lo + Int(seconds * rate) * 2)
            stream.append(contentsOf: source[lo..<hi])
        }
    }
    let frames = stream.count / 2

    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    let core = CensorCore(sampleRate: rate, capacitySeconds: 20)
    core.delaySeconds = delay
    core.setMode(.beep)
    core.setBeep(frequency: 1000, level: 0.25)
    let board = MarkBoard(core: core)
    let service = LookaheadService(filter: settings.filter, configuration: settings.detector)
    do { try await service.prepare() } catch { fail("Speech model: \(error)") }
    let serviceTask = Task.detached { await service.run() }

    final class Log: @unchecked Sendable {
        let lock = NSLock()
        var events: [CensorEvent] = []
        var statuses: [(ContinuousClock.Instant, ReadAhead.Status)] = []
        var liveEvents = 0
    }
    let log = Log()
    let started = ContinuousClock.now
    let readAhead = ReadAhead(core: core, board: board, service: service) { event in
        log.lock.withLock {
            switch event {
            case .censored(let censored): log.events.append(censored)
            case .status(let status): log.statuses.append((.now, status))
            case .captions: break
            }
        }
    }
    let readTask = Task.detached { await readAhead.run() }
    await readAhead.add(URL(fileURLWithPath: path))

    var detectorTask: Task<Void, Never>?
    if options.switches.contains("--live") {
        let detector = SpeechWindowDetector(core: core, board: board, configuration: settings.detector, filter: settings.filter,
                                            policy: .suited(to: delay), tuning: .suited(to: delay)) { event in
            if case .censored = event { log.lock.withLock { log.liveEvents += 1 } }
        }
        detectorTask = Task.detached(priority: .userInitiated) { await detector.run() }
        // As the app does: live listening stands down while read-ahead covers the sound.
        Task.detached {
            while !Task.isCancelled {
                let status = await readAhead.currentStatus
                detector.isPaused = status.phase == .following && status.covered
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
    }

    // The player opens the file a moment before it plays.
    let delayFrames = Int(delay * rate)
    let prerollFrames = Int(preroll * rate)
    let total = prerollFrames + frames + delayFrames + Int(rate * 0.5)
    nonisolated(unsafe) let output = UnsafeMutablePointer<Float>.allocate(capacity: total * 2)
    output.initialize(repeating: 0, count: total * 2)
    defer { output.deallocate() }
    let silence = [Float](repeating: 0, count: 1024)
    let playStarted = ContinuousClock.now
    let input = stream
    await Task.detached(priority: .high) {
        var position = 0
        while position < total {
            let n = min(512, total - position)
            let at = position - prerollFrames
            if at >= 0, at + n <= frames {
                input.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress! + at * 2, frames: n, channels: 2) }
            } else {
                silence.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress!, frames: n, channels: 2) }
            }
            core.renderInterleaved(output + position * 2, frames: n, channels: 2)
            position += n
            let due = playStarted + .microseconds(Int64(Double(position) / rate * 1_000_000))
            if due > .now { try? await Task.sleep(until: due, clock: .continuous) }
        }
    }.value
    readTask.cancel()
    detectorTask?.cancel()
    serviceTask.cancel()

    // When did the lock take hold after each start, seek and resume?
    let (events, statuses, liveEvents) = log.lock.withLock { (log.events, log.statuses, log.liveEvents) }
    func seconds(_ instant: ContinuousClock.Instant) -> Double {
        let d = instant - playStarted
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18 - preroll
    }
    print(String(format: "Played %.0f s in %d stretches at delay %.2f s. Read-ahead bleeped %d, live detector %d.",
                 Double(frames) / rate, segments.count, delay, events.count, liveEvents))
    for segment in segments {
        let following = statuses.first { seconds($0.0) >= segment.streamStart - 0.05 && $0.1.phase == .following }
        let covered = statuses.first { seconds($0.0) >= segment.streamStart - 0.05 && $0.1.phase == .following && $0.1.covered }
        print(String(format: "  from %6.1f s of the file (stream %6.1f s): following after %@, covered after %@",
                     segment.fileStart, segment.streamStart,
                     following.map { String(format: "%.0f ms", (seconds($0.0) - segment.streamStart) * 1000) } ?? "never",
                     covered.map { String(format: "%.0f ms", (seconds($0.0) - segment.streamStart) * 1000) } ?? "never"))
    }
    _ = started

    let aligned = UnsafePointer(output + (prerollFrames + delayFrames - 512) * 2)
    let mask = bleepMask(input: stream, output: aligned, frames: frames, rate: rate)
    if let maskPath = options.flags["--mask"] { writeMask(mask, to: maskPath) }
    if let out = options.flags["--out"] {
        try? writeStereo(Array(UnsafeBufferPointer(start: aligned, count: frames * 2)), rate: rate, to: URL(fileURLWithPath: out))
    }
    if let truthPath = options.flags["--truth"] {
        // The truth is in file time: move it onto the stream.
        let truth = loadTruth(truthPath)
        var moved = Truth(duration: Double(frames) / rate, words: [], swears: [])
        for segment in segments {
            for swear in truth.swears where swear.s >= segment.fileStart + 0.05 && swear.e <= segment.fileStart + segment.seconds - 0.05 {
                var copy = swear
                copy.s += segment.streamStart - segment.fileStart
                copy.e += segment.streamStart - segment.fileStart
                moved.swears.append(copy)
            }
        }
        let result = score(moved, mask: mask, standardOnly: false)
        var audible = ""
        if options.switches.contains("--audible") {
            let heard = await stillAudible(UnsafeBufferPointer(start: aligned, count: frames * 2), rate: rate, truth: moved)
            audible = " | still audible \(heard.count) of \(moved.swears.count)"
        }
        print("  " + result.line + audible)
        if options.switches.contains("--verbose") {
            let slot = 0.005
            for swear in moved.swears {
                let lo = max(0, Int((swear.s / slot).rounded())), hi = min(mask.count, Int((swear.e / slot).rounded()))
                let first = (lo..<hi).first { mask[$0] }
                print(String(format: "  %7.2f %-16@ %@", swear.s, swear.text as NSString,
                             first.map { String(format: "leak %3.0f ms", Double($0 - lo) * slot * 1000) } ?? "MISSED"))
            }
        }
    }
}

/// Plays a media file with AVPlayer, the way QuickTime Player and the TV app
/// do, following a schedule of stretches and pauses:
/// `tonedown-cli play movie.mp4 --schedule "0:25,p2,100:20,36:16"`
/// plays 25 s from the start, pauses 2 s, seeks to 100 s for 20 s, then to 36 s for 16 s.
@MainActor
func play(_ options: Options) async {
    guard let path = options.positional.first else { fail("usage: tonedown-cli play <file> [--schedule \"0:25,p2,100:20\"]") }
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let duration = (try? await asset.load(.duration).seconds) ?? 0
    guard duration > 0 else { fail("Can't open \(path)") }
    let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
    player.automaticallyWaitsToMinimizeStalling = false
    let began = ContinuousClock.now
    func stamp() -> String {
        let t = ContinuousClock.now - began
        return String(format: "%6.2f", Double(t.components.seconds) + Double(t.components.attoseconds) / 1e18)
    }
    for item in (options.flags["--schedule"] ?? "0:\(Int(duration))").split(separator: ",") {
        if item.hasPrefix("p"), let seconds = Double(item.dropFirst()) {
            player.pause()
            print("\(stamp()) pause \(seconds) s")
            try? await Task.sleep(for: .seconds(seconds))
            continue
        }
        let parts = item.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 2 else { fail("Bad step \(item)") }
        await player.seek(to: CMTime(seconds: parts[0], preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        print("\(stamp()) play \(parts[0]) s for \(parts[1]) s")
        try? await Task.sleep(for: .seconds(min(parts[1], duration - parts[0])))
    }
    player.pause()
    print("\(stamp()) done")
}
