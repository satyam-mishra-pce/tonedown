import AVFoundation
import CoreMedia
import Foundation
import ToneDownKit

// ToneDown developer tool.
//
//   tonedown-cli simulate <input> [--out file.wav] [--delay 1.8] [--mode beep|silence]
//                                 [--hop 0.3] [--window 2.5] [--strict] [--quiet]
//       Plays <input> through the real delay line + detector in real time
//       (no audio devices involved) and writes what the listener would hear.
//   tonedown-cli check <input> [--strict]
//       Transcribes a file and lists any profanity in it. Run it on a
//       `simulate` output to verify nothing slipped through.
//   tonedown-cli live [--delay 1.8]
//       Runs the live system-audio pipeline from the terminal.
//   tonedown-cli devices
//       Shows the default output device and capture permission.
//   tonedown-cli click [count] [--every 3]
//       Plays short clicks into the default output and prints the host time at
//       which each one was presented to it, plus the latency the device
//       reports. Players show the matching frame at presented + latency. Pair
//       with `open ToneDown.app --args --sync-test report.txt` to check sync.

struct Options {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var switches: Set<String> = []

    init(_ arguments: ArraySlice<String>) {
        var iterator = arguments.makeIterator()
        let valued: Set<String> = ["--out", "--delay", "--mode", "--hop", "--window", "--locale", "--every", "--buffer",
                                   "--chunk", "--speed", "--ahead", "--seek", "--step", "--jobs", "--from", "--to",
                                   "--truth", "--mask", "--scan", "--proc", "--policy", "--fast-hop", "--tail-slack",
                                   "--good-left", "--hold", "--left-guard", "--pad-before", "--pad-after",
                                   "--script", "--script-offset", "--file", "--gain", "--start-at", "--rate", "--seeks", "--noise",
                                   "--other", "--other-gain", "--live-audio", "--seed", "--unrelated", "--min-query", "--min-hint",
                                   "--certain", "--certain-margin", "--verify-every", "--recent", "--audio", "--play", "--preroll",
                                   "--schedule", "--fast-window"]
        while let argument = iterator.next() {
            if valued.contains(argument) { flags[argument] = iterator.next() }
            else if argument.hasPrefix("--") { switches.insert(argument) }
            else { positional.append(argument) }
        }
    }

    func double(_ key: String, _ fallback: Double) -> Double { flags[key].flatMap(Double.init) ?? fallback }

    var settings: ToneDownSettings {
        var settings = ToneDownSettings()
        // A delay on the command line is a manual delay; without one, timing is automatic.
        if let delay = flags["--delay"].flatMap(Double.init) {
            settings.timing = .manual
            settings.delaySeconds = delay
        }
        settings.mode = flags["--mode"].flatMap(CensorMode.init(rawValue:)) ?? settings.mode
        settings.detector.hopSeconds = double("--hop", settings.detector.hopSeconds)
        settings.detector.windowSeconds = double("--window", settings.detector.windowSeconds)
        if let locale = flags["--locale"] { settings.detector.localeIdentifier = locale }
        if switches.contains("--strict") { settings.categories = Set(ProfanityCategory.builtIn) }
        return settings
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

/// Loads any audio file as interleaved stereo Float32 at `rate`.
func loadStereo(_ url: URL, rate: Double) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: source)
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true)!
    let converter = AVAudioConverter(from: file.processingFormat, to: target)!
    if file.processingFormat.channelCount == 1 { converter.channelMap = [0, 0] }
    let capacity = AVAudioFrameCount(Double(source.frameLength) * rate / file.processingFormat.sampleRate) + 4096
    let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)!
    var consumed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if consumed { status.pointee = .endOfStream; return nil }
        consumed = true
        status.pointee = .haveData
        return source
    }
    if let error { throw error }
    return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength) * 2))
}

func writeStereo(_ samples: [Float], rate: Double, to url: URL) throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true)!
    let frames = samples.count / 2
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                                   AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                   AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
    let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: true)
    try file.write(from: buffer)
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [CensorEvent] = []
    private(set) var metrics: [DetectorMetrics] = []
    private(set) var captions: [CaptionWord] = []
    private(set) var errors: [String] = []
    var ready = false

    func handle(_ event: DetectorEvent, verbose: Bool, rate: Double) {
        lock.lock(); defer { lock.unlock() }
        switch event {
        case .ready: ready = true
        case .censored(let e):
            events.append(e)
            if verbose {
                let t = Double(e.range.lowerBound) / rate
                print(String(format: "  ⨯ %-14@ at %6.2fs  lead %+.2fs  latency %.2fs%@",
                             e.masked as NSString, t, e.leadSeconds, e.detectionLatency,
                             e.wasWhole ? "" : String(format: "  MISSED %.2fs", e.missedSeconds)))
            }
        case .captions(let words): captions.append(contentsOf: words)
        case .metrics(let m): metrics.append(m)
        case .error(let message):
            errors.append(message)
            print("  ! \(message)")
        }
    }
}

@MainActor
func simulate(_ options: Options) async {
    guard let path = options.positional.first else { fail("usage: tonedown-cli simulate <input> [--out file.wav]") }
    let settings = options.settings
    let rate = 48_000.0
    let input: [Float]
    do { input = try loadStereo(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let frames = input.count / 2
    print(String(format: "Simulating %@ (%.1fs) — delay %.2fs, window %.2fs, hop %.2fs, mode %@",
                 (path as NSString).lastPathComponent, Double(frames) / rate, settings.effectiveDelay,
                 settings.detector.windowSeconds, settings.detector.hopSeconds, settings.mode.rawValue))

    let core = CensorCore(sampleRate: rate, capacitySeconds: 20)
    core.delaySeconds = settings.effectiveDelay
    core.setMode(settings.mode)
    core.setBeep(frequency: settings.beepFrequency, level: settings.beepVolume)

    let log = EventLog()
    let verbose = !options.switches.contains("--quiet")
    // The policy follows the delay unless one is named.
    let policy = options.flags["--policy"].flatMap(SpeechWindowDetector.Policy.init(rawValue:))
        ?? SpeechWindowDetector.Policy.suited(to: settings.effectiveDelay)
    var tuning = CutoffTracker.Tuning.suited(to: settings.effectiveDelay)
    tuning.hop = options.double("--fast-hop", tuning.hop)
    tuning.window = options.double("--fast-window", tuning.window)
    tuning.tailSlack = options.double("--tail-slack", tuning.tailSlack)
    tuning.goodLeft = options.double("--good-left", tuning.goodLeft)
    tuning.holdExtra = options.double("--hold", tuning.holdExtra)
    let board = MarkBoard(core: core)
    let detector = SpeechWindowDetector(core: core, board: board, configuration: settings.detector, filter: settings.filter,
                                        policy: policy, tuning: tuning) {
        log.handle($0, verbose: verbose, rate: rate)
    }
    let task = Task.detached(priority: .userInitiated) { await detector.run() }
    while !log.ready && log.errors.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
    if !log.errors.isEmpty { fail("Detector failed to start") }

    // Emulate the audio device: 512-frame callbacks paced in real time.
    let delayFrames = Int(settings.effectiveDelay * rate)
    let total = frames + delayFrames + Int(rate * 0.5)
    nonisolated(unsafe) let output = UnsafeMutablePointer<Float>.allocate(capacity: total * 2)
    output.initialize(repeating: 0, count: total * 2)
    defer { output.deallocate() }
    let silence = [Float](repeating: 0, count: 1024)
    let started = ContinuousClock.now
    await Task.detached(priority: .high) {
        var position = 0
        let block = 512
        while position < total {
            let n = min(block, total - position)
            if position + n <= frames {
                input.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress! + position * 2, frames: n, channels: 2) }
            } else {
                silence.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress!, frames: n, channels: 2) }
            }
            core.renderInterleaved(output + position * 2, frames: n, channels: 2)
            position += n
            let due = started + .microseconds(Int64(Double(position) / rate * 1_000_000))
            if due > .now { try? await Task.sleep(until: due, clock: .continuous) }
        }
    }.value
    task.cancel()

    // Drop the startup delay so the output lines up with the input. The block
    // just written is already there to render, so the delay is one block short.
    let aligned = Array(UnsafeBufferPointer(start: output + (delayFrames - 512) * 2, count: frames * 2))
    let events = log.events
    let caught = events.filter(\.wasWhole).count
    let processed = log.metrics.filter { !$0.skippedSilence }
    let avgProcessing = processed.map(\.processingSeconds).reduce(0, +) / Double(max(processed.count, 1))
    let maxProcessing = processed.map(\.processingSeconds).max() ?? 0
    let latencies = events.map(\.detectionLatency).sorted()
    let filter = settings.filter
    print("")
    print("Transcript: " + log.captions.map { caption in
        caption.isBleeped(by: events, filter: filter) ? "[\(ProfanityFilter.masked(caption.text))]" : caption.text
    }.joined(separator: " "))
    print("")
    print("Censored \(events.count) word(s); \(caught) caught before playback.")
    if !latencies.isEmpty {
        print(String(format: "Detection latency: median %.2fs, max %.2fs (budget %.2fs)",
                     latencies[latencies.count / 2], latencies.last!, settings.effectiveDelay))
    }
    print(String(format: "Windows: %d transcribed (avg %.0f ms, max %.0f ms), %d skipped as silence; resyncs %d; policy %@",
                 processed.count, avgProcessing * 1000, maxProcessing * 1000,
                 log.metrics.count - processed.count, core.resyncCount, policy.rawValue))
    let mask = aligned.withUnsafeBufferPointer { bleepMask(input: input, output: $0.baseAddress!, frames: frames, rate: rate) }
    if let maskPath = options.flags["--mask"] { writeMask(mask, to: maskPath) }
    if let truthPath = options.flags["--truth"] {
        let truth = loadTruth(truthPath)
        print("Score, all categories:     " + score(truth, mask: mask, standardOnly: false).line)
        print("Score, default categories: " + score(truth, mask: mask, standardOnly: true).line)
    }

    if let out = options.flags["--out"] {
        do {
            try writeStereo(aligned, rate: rate, to: URL(fileURLWithPath: out))
            print("Wrote \(out)")
        } catch { fail("Can't write \(out): \(error)") }
    }
    if caught < events.count && !options.switches.contains("--no-fail") { exit(2) }
}

@MainActor
func check(_ options: Options) async {
    guard let path = options.positional.first else { fail("usage: tonedown-cli check <input>") }
    let settings = options.settings
    let rate = 16_000.0
    let samples: [Float]
    do { samples = try loadStereo(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let frames = samples.count / 2
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: false)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
    buffer.frameLength = AVAudioFrameCount(frames)
    for i in 0..<frames {
        let mono = (samples[2 * i] + samples[2 * i + 1]) / 2
        buffer.int16ChannelData![0][i] = Int16(max(-1, min(1, mono)) * Float(Int16.max))
    }
    do {
        let words = try await SpeechWindowDetector.transcribe(buffer, startTime: .zero, locale: settings.detector.locale)
        let filter = settings.filter
        let matches = filter.matches(in: words.map(\.text))
        let flagged = Set(matches.flatMap { Array($0.words) })
        print(words.enumerated().map { flagged.contains($0.offset) ? "⟦\($0.element.text)⟧" : $0.element.text }
            .joined(separator: " "))
        print("")
        if matches.isEmpty {
            print("Clean: no profanity detected.")
        } else {
            for match in matches {
                let w = words[match.words.lowerBound]
                print(String(format: "  %@ at %.2fs (%@)",
                             ProfanityFilter.masked(words[match.words].map(\.text).joined(separator: " ")),
                             w.start, match.category.title))
            }
            print("Found \(matches.count) profane word(s).")
            exit(3)
        }
    } catch {
        fail("Transcription failed: \(error)")
    }
}

@MainActor
func live(_ options: Options) async {
    print("Capture permission: \(AudioCapturePermission.current)")
    let engine = CensorEngine(settings: options.settings)
    engine.onStatusChange = { print("Status: \($0)") }
    engine.onEvent = { event in
        switch event {
        case .ready: print("Speech model ready")
        case .censored(let e):
            print(String(format: "  ⨯ %@ lead %+.2fs latency %.2fs", e.masked, e.leadSeconds, e.detectionLatency))
        case .captions(let words): print("  " + words.map(\.text).joined(separator: " "))
        case .error(let message): print("  ! \(message)")
        case .metrics: break
        }
    }
    await engine.start()
    // Ctrl-C: hand the default output back before exiting (picture sync makes
    // it ToneDown's silent sync device while running).
    var sources: [DispatchSourceSignal] = []
    for signalNumber in [SIGINT, SIGTERM] {
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated { engine.stop() }
            exit(0)
        }
        source.resume()
        sources.append(source)
    }
    _ = sources
    while true {
        try? await Task.sleep(for: .seconds(5))
        let peaks = engine.takePeaks()
        print(String(format: "  [peaks in %.3f out %.3f, censored %.1fs]", peaks.input, peaks.output, engine.censoredSeconds))
    }
}

/// Plays clicks into the default output device and reports when each was presented.
func click(_ options: Options) async {
    let count = Int(options.positional.first ?? "4") ?? 4
    let interval = options.double("--every", 3.0)
    let device: AudioObjectID
    do { device = try AudioObjectID.defaultOutputDevice() } catch { fail("No output device") }
    let rate = (try? device.nominalSampleRate()) ?? 48_000
    var latencyAddress = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyLatency,
                                                    mScope: kAudioObjectPropertyScopeOutput,
                                                    mElement: kAudioObjectPropertyElementMain)
    var latencyFrames: UInt32 = 0
    var latencySize = UInt32(4)
    AudioObjectGetPropertyData(device, &latencyAddress, 0, nil, &latencySize, &latencyFrames)
    let latency = Int(latencyFrames)
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticksPerFrame = 1e9 * Double(timebase.denom) / Double(timebase.numer) / rate
    print(String(format: "Clicking into %@ (%.0f Hz), which reports %.4f s of latency; timebase %u/%u",
                 device.name(), rate, Double(latency) / rate, timebase.numer, timebase.denom))

    final class State: @unchecked Sendable { var frame: Int64 = 0; var presented: [UInt64] = [] }
    let state = State()
    let starts = (0..<count).map { Int64((Double($0) * interval + 0.5) * rate) }
    let burst = Int64(0.03 * rate)
    var proc: AudioDeviceIOProcID?
    let status = AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, _, _, output, outputTime in
        let list = UnsafeMutableAudioBufferListPointer(output)
        guard let first = list.first, first.mNumberChannels > 0 else { return }
        let frames = Int(first.mDataByteSize) / (4 * Int(first.mNumberChannels))
        for buffer in list {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let channels = Int(buffer.mNumberChannels)
            for i in 0..<frames {
                let f = state.frame + Int64(i)
                var value: Float = 0
                for start in starts where f >= start && f < start + burst {
                    value = Float(0.5 * sin(2 * .pi * 1000 * Double(f - start) / rate))
                    if f == start, buffer.mData == list[0].mData {
                        state.presented.append(outputTime.pointee.mHostTime + UInt64(Double(i) * ticksPerFrame))
                    }
                }
                for c in 0..<channels { data[i * channels + c] = value }
            }
        }
        state.frame += Int64(frames)
    }
    guard status == noErr, let proc else { fail("Couldn't open \(device.name())") }
    if let frames = options.flags["--buffer"].flatMap(UInt32.init) {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyBufferFrameSize,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value = frames
        AudioObjectSetPropertyData(device, &address, 0, nil, 4, &value)
        var actual: UInt32 = 0
        var size = UInt32(4)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &actual)
        print("IO buffer: \(actual) frames")
    }
    AudioDeviceStart(device, proc)
    try? await Task.sleep(for: .seconds(Double(count) * interval + 0.5))
    AudioDeviceStop(device, proc)
    AudioDeviceDestroyIOProcID(device, proc)
    for time in state.presented { print("PRESENTED \(time)") }
}

/// Feeds a DASH audio file (WebM or fragmented MP4) through the look-ahead
/// demux and decode path in appends of `--chunk` bytes, like a web player
/// would, and writes the 16 kHz mono result placed on the media timeline.
func decode(_ options: Options) {
    guard let path = options.positional.first else { fail("usage: tonedown-cli decode <file.webm|m4a> [--out x.wav]") }
    guard let data = FileManager.default.contents(atPath: path) else { fail("Can't read \(path)") }
    let mime = path.hasSuffix(".webm") ? "audio/webm; codecs=\"opus\"" : "audio/mp4; codecs=\"mp4a.40.2\""
    let chunkSize = Int(options.double("--chunk", 65_536))
    let pipeline = AudioTrackPipeline(mimeType: mime)
    let bytes = [UInt8](data)
    let started = ContinuousClock.now
    var chunks: [PCMChunk] = []
    var offset = 0
    while offset < bytes.count {
        let end = min(bytes.count, offset + chunkSize)
        chunks += pipeline.append(Array(bytes[offset..<end]))
        offset = end
    }
    let took = ContinuousClock.now - started
    if let failure = pipeline.failure { fail("Failed: \(failure)") }
    let rate = 16_000.0
    let total = Int(((chunks.map(\.end).max() ?? 0) * rate).rounded())
    var mono = [Float](repeating: 0, count: total)
    for chunk in chunks {
        let base = Int((chunk.start * rate).rounded())
        for (i, sample) in chunk.samples.enumerated() where base + i >= 0 && base + i < total { mono[base + i] = sample }
    }
    print(String(format: "%@: %d chunks, %.2f s of audio, decoded in %.0f ms", pipeline.config?.summary ?? "?",
                 chunks.count, Double(total) / rate,
                 Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000))
    for chunk in chunks.prefix(3) { print(String(format: "  chunk at %.4f s, %d samples", chunk.start, chunk.samples.count)) }
    if let out = options.flags["--out"] {
        var stereo = [Float](repeating: 0, count: total * 2)
        for i in 0..<total { stereo[2 * i] = mono[i]; stereo[2 * i + 1] = mono[i] }
        do { try writeStereo(stereo, rate: rate, to: URL(fileURLWithPath: out)) } catch { fail("Can't write \(out): \(error)") }
        print("Wrote \(out)")
    }
}

/// Plays a DASH audio file through the look-ahead service the way a web
/// player would: it appends audio up to `--ahead` seconds past a playhead that
/// moves at `--speed` times real time, optionally seeking. Reports when each
/// mark became known relative to when it plays.
@MainActor
func lookahead(_ options: Options) async {
    guard let path = options.positional.first else { fail("usage: tonedown-cli lookahead <file.webm|m4a> [--speed 1] [--ahead 30] [--seek t]") }
    guard let data = FileManager.default.contents(atPath: path) else { fail("Can't read \(path)") }
    let mime = path.hasSuffix(".webm") ? "audio/webm; codecs=\"opus\"" : "audio/mp4; codecs=\"mp4a.40.2\""
    let speed = options.double("--speed", 1)
    let ahead = options.double("--ahead", 30)
    let seekTo = options.flags["--seek"].flatMap(Double.init)
    let settings = options.settings

    // Learn the duration and where the media starts with a throwaway decode.
    let probe = AudioTrackPipeline(mimeType: mime)
    let probeChunks = probe.append([UInt8](data))
    guard probe.failure == nil, let duration = probeChunks.map(\.end).max() else { fail("Can't decode: \(probe.failure ?? "?")") }
    print(String(format: "%@, %.1f s, playing at %.1fx with %.0f s appended ahead", probe.config?.summary ?? "?", duration, speed, ahead))

    final class Log: @unchecked Sendable {
        let lock = NSLock()
        var firstSeen: [String: (mark: LookaheadMark, playhead: Double)] = [:]
        var windows: [LookaheadService.WindowStats] = []
        var playhead = 0.0
        var failure: String?
    }
    let log = Log()
    let service = LookaheadService(filter: settings.filter, configuration: settings.detector)
    do { try await service.prepare() } catch { fail("Speech model: \(error)") }
    await service.setWindowObserver { stats in log.lock.withLock { log.windows.append(stats) } }
    let key = LookaheadKey(connection: 0, media: "sim")
    await service.open(key) { update in
        log.lock.withLock {
            if let failure = update.failure { log.failure = failure }
            for mark in update.marks {
                let id = String(format: "%.1f", mark.start)
                if log.firstSeen[id] == nil { log.firstSeen[id] = (mark, log.playhead) }
            }
        }
    }
    await service.addTrack(key, track: "a", mimeType: mime)
    let runner = Task.detached { await service.run() }

    // Media segments start at each Cluster (WebM) or moof (MP4). Byte position
    // stands in for time when deciding how far ahead to append.
    let bytes = [UInt8](data)
    var boundaries: [Int] = []
    var i = 4
    while i + 4 <= bytes.count {
        if (bytes[i] == 0x1F && bytes[i + 1] == 0x43 && bytes[i + 2] == 0xB6 && bytes[i + 3] == 0x75)
            || (bytes[i] == 0x6D && bytes[i + 1] == 0x6F && bytes[i + 2] == 0x6F && bytes[i + 3] == 0x66) {
            boundaries.append(mime.contains("webm") ? i : i - 4)
        }
        i += 1
    }
    guard let initEnd = boundaries.first else { fail("No media segments found") }
    let piece = 16_384
    var playhead = seekTo ?? 0
    let tick = 0.05
    var lastState = -1.0
    // Pages report the playhead before the player starts appending.
    await service.updatePlayhead(key, time: playhead, rate: speed, paused: false, duration: duration)
    await service.append(key, track: "a", bytes: Array(bytes[0..<initEnd]), timestampOffset: 0)
    var sent = initEnd
    if let seekTo {
        // A seek: the player starts appending at the segment holding the target.
        let target = Double(bytes.count) * seekTo / duration
        sent = boundaries.last { Double($0) <= target } ?? initEnd
    }
    let started = ContinuousClock.now
    while playhead < duration {
        while sent < bytes.count, Double(sent) / Double(bytes.count) * duration < playhead + ahead {
            let end = min(bytes.count, sent + piece)
            await service.append(key, track: "a", bytes: Array(bytes[sent..<end]), timestampOffset: 0)
            sent = end
        }
        if playhead - lastState >= 1 || lastState < 0 {
            await service.updatePlayhead(key, time: playhead, rate: speed, paused: false, duration: duration)
            lastState = playhead
        }
        try? await Task.sleep(for: .milliseconds(Int(tick * 1000)))
        let elapsed = ContinuousClock.now - started
        playhead = (seekTo ?? 0) + (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18) * speed
        log.lock.withLock { log.playhead = playhead }
    }
    runner.cancel()

    let (seen, windows, failure) = log.lock.withLock { (log.firstSeen, log.windows, log.failure) }
    if let failure { print("Failed: \(failure)") }
    let marks = seen.values.sorted { $0.mark.start < $1.mark.start }
    var late = 0
    for (mark, at) in marks {
        let lead = mark.start - at
        if lead < 0 && mark.start >= (seekTo ?? 0) { late += 1 }
        print(String(format: "  %7.2f to %7.2f  %-14@ %-10@ known %6.1f s ahead%@", mark.start, mark.end, mark.masked as NSString,
                     mark.category.rawValue as NSString, lead, lead < 0 ? "  LATE" : ""))
    }
    let times = windows.map(\.processingSeconds).sorted()
    let audio = windows.map(\.audioSeconds).reduce(0, +)
    print(String(format: "%d marks, %d late. %d windows, %.0f s of audio transcribed in %.1f s (median window %.0f ms, max %.0f ms)",
                 marks.count, late, windows.count, audio, times.reduce(0, +),
                 (times.isEmpty ? 0 : times[times.count / 2]) * 1000, (times.last ?? 0) * 1000))
    if let first = windows.first {
        print(String(format: "First window: %.2f to %.2f, %.0f ms", first.core.lowerBound, first.core.upperBound, first.processingSeconds * 1000))
    }

    guard options.switches.contains("--reference") else { return }
    // Offline reference: the whole decoded file in 60 s chunks with 2 s of overlap.
    let rate = 16_000.0
    let total = Int(duration * rate)
    var mono = [Float](repeating: 0, count: total)
    for chunk in probeChunks {
        let base = Int((chunk.start * rate).rounded())
        for (i, s) in chunk.samples.enumerated() where base + i >= 0 && base + i < total { mono[base + i] = s }
    }
    var words: [TimedWord] = []
    var lo = 0
    let step = Int(60 * rate), overlap = Int(2 * rate)
    while lo < total {
        let hi = min(total, lo + step + overlap)
        let from = max(0, lo - overlap)
        guard let buffer = LookaheadService.makeBuffer(mono[from..<hi], format: nil) else { break }
        let part = (try? await SpeechWindowDetector.transcribe(buffer, startTime: .zero, locale: settings.detector.locale)) ?? []
        let base = Double(from) / rate
        let spanStart = Double(lo) / rate, spanEnd = Double(lo + step) / rate
        for word in part {
            let shifted = TimedWord(text: word.text, start: word.start + base, end: word.end + base)
            if shifted.start >= spanStart && (shifted.start < spanEnd || hi == total) { words.append(shifted) }
        }
        lo += step
    }
    var reference: [(start: Double, text: String)] = []
    for match in settings.filter.matches(in: words.map(\.text)) {
        let start = words[match.words.lowerBound].start
        let text = words[match.words].map(\.text).joined(separator: " ")
        if start >= (seekTo ?? 0) { reference.append((start, ProfanityFilter.masked(text))) }
    }
    let ours = marks.map(\.mark)
    let found = reference.filter { ref in ours.contains { abs($0.start + settings.detector.padBeforeSeconds - ref.start) < 0.6 } }
    let extra = ours.filter { mark in !reference.contains { abs(mark.start + settings.detector.padBeforeSeconds - $0.start) < 0.6 } }
    print("Reference (60 s chunks): \(reference.count) swears; look-ahead found \(found.count); look-ahead only: \(extra.count)")
    for ref in reference where !found.contains(where: { $0.start == ref.start }) {
        print(String(format: "  missed %@ at %.2f", ref.text, ref.start))
    }
    for mark in extra { print(String(format: "  extra %@ at %.2f", mark.masked, mark.start)) }
}

/// Runs the browser bridge in the terminal, without the app, and logs what
/// the extension sends and what ToneDown finds.
@MainActor
func serve(_ options: Options) async {
    setvbuf(stdout, nil, _IOLBF, 0)
    let settings = options.settings
    let service = LookaheadService(filter: settings.filter, configuration: settings.detector)
    print("Loading the speech model...")
    do { try await service.prepare() } catch { fail("Speech model: \(error)") }
    let verbose = options.switches.contains("--verbose")
    await service.setWindowObserver { stats in
        guard verbose else { return }
        print(String(format: "  window %@ %.2f to %.2f (%.1f s audio) in %.0f ms, %.1f s ahead of the playhead",
                     stats.key.description, stats.core.lowerBound, stats.core.upperBound, stats.audioSeconds,
                     stats.processingSeconds * 1000, stats.lead))
    }
    let bridge = BrowserBridge(service: service, settings: .init(enabled: true, mode: settings.mode,
                                                                  beepFrequency: settings.beepFrequency,
                                                                  beepVolume: settings.beepVolume))
    bridge.onEvent = { event in
        switch event {
        case .connected(let id, let browser):
            print("Connected: \(browser.map { "\($0.name) (\($0.bundleID ?? "?"), pid \($0.pid))" } ?? "unknown browser") (connection \(id))")
        case .coverage(let id, _, let covered, let ready, let uncovered, let playing):
            print("Coverage on connection \(id): \(covered) covered (\(playing) playing), \(ready) ready, \(uncovered) uncovered")
        case .disconnected(let id): print("Disconnected: connection \(id)")
        case .videosChanged(let videos):
            for video in videos {
                print("Video \(video.connection)/\(video.media): \(video.title) \(video.url)\(video.failure.map { " FAILED: \($0)" } ?? "")")
            }
        case .bleeped(let mark, let video, let late):
            print(String(format: "  bleeped %@ at %.2f in \"%@\"%@", mark.masked, mark.start, video.title, late ? " (late)" : ""))
        }
    }
    do { try bridge.start() } catch { fail("\(error.localizedDescription)") }
    print("Serving the browser extension on \(BrowserBridge.socketURL.path)")
    let runner = Task.detached { await service.run() }
    var sources: [DispatchSourceSignal] = []
    for signalNumber in [SIGINT, SIGTERM] {
        signal(signalNumber, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
        source.setEventHandler {
            bridge.stop()
            exit(0)
        }
        source.resume()
        sources.append(source)
    }
    _ = sources
    _ = runner
    while true { try? await Task.sleep(for: .seconds(3600)) }
}

func devices() {
    do {
        let device = try AudioObjectID.defaultOutputDevice()
        print("Default output: \(device.name()) (\((try? device.deviceUID()) ?? "?")) @ \((try? device.nominalSampleRate()) ?? 0) Hz")
    } catch { print("No output device: \(error.localizedDescription)") }
    print("Capture permission: \(AudioCapturePermission.current)")
}

let options = Options(CommandLine.arguments.dropFirst(2))
switch CommandLine.arguments.dropFirst().first {
case "simulate": await simulate(options)
case "check": await check(options)
case "live": await live(options)
case "devices": devices()
case "click": await click(options)
case "decode": decode(options)
case "lookahead": await lookahead(options)
case "serve": await serve(options)
case "truth": await truth(options)
case "scan": await scan(options)
case "replay": await replay(options)
case "score": scoreCommand(options)
case "probe-tail": await probeTail(options)
case "passes": await passesCommand(options)
case "bench-pass": await benchPass(options)
case "play": await play(options)
case "lock-test": await lockTest(options)
case "simulate-file": await simulateFile(options)
case "playing":
    let playing = AudioProcesses.playing()
    if playing.isEmpty { print("Nothing is playing.") }
    for process in playing { print("\(process.pid)  \(process.bundleID)") }
case "lookup": await lookupCommand(options)
case "tabs": await tabsCommand(options)
case "family-script": familyScript(Array(CommandLine.arguments.dropFirst(2)))
case "licence": await licenceCommand(Array(CommandLine.arguments.dropFirst(2)))
default:
    print("""
    usage:
      tonedown-cli simulate <input> [--out file.wav] [--delay s] [--mode beep|silence] [--hop s] [--window s] [--strict]
      tonedown-cli check <input> [--strict]
      tonedown-cli live [--delay s]
      tonedown-cli devices
      tonedown-cli click [count] [--every s]
    """)
}
