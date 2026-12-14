import AVFoundation
import Speech
import CoreMedia
import Foundation
import ToneDownKit

// Measuring tools for the live detector.
//
//   tonedown-cli truth <audio> --out truth.json
//       What the recognizer finds with the whole recording as context: two
//       offline passes on offset grids. Every category is on.
//   tonedown-cli scan <audio> --out scan.jsonl [--step 0.02] [--window 2.0] [--jobs 4]
//       Transcribes the clip cut off at every step, as if the capture head
//       were at the cut. This is the slow part, done once per clip.
//   tonedown-cli replay <audio> --scan scan.jsonl --truth truth.json [--delay 0.25] [--proc 0.055] ...
//       Replays the scan through the real delay line, mark board and cut-off
//       tracker in virtual time, then scores what a listener would hear.
//   tonedown-cli score --truth truth.json --mask out.mask
//       Scores a bleep mask written by `simulate --mask` or `replay --mask`.

struct Truth: Codable {
    struct Word: Codable { var t: String; var s: Double; var e: Double }
    struct Swear: Codable {
        var s: Double
        var e: Double
        var text: String
        var category: String
        /// Whether the default categories would bleep it.
        var standard: Bool
    }
    var duration: Double
    var words: [Word]
    var swears: [Swear]
}

func loadMono(_ url: URL, rate: Double) throws -> [Float] {
    let stereo = try loadStereo(url, rate: rate)
    var mono = [Float](repeating: 0, count: stereo.count / 2)
    for i in 0..<mono.count { mono[i] = (stereo[2 * i] + stereo[2 * i + 1]) / 2 }
    return mono
}

func transcribeSlice(_ samples: ArraySlice<Float>, locale: Locale) async -> [TimedWord] {
    guard let buffer = LookaheadService.makeBuffer(samples, format: nil) else { return [] }
    return (try? await SpeechWindowDetector.transcribe(buffer, startTime: .zero, locale: locale)) ?? []
}

/// Offline words: `chunk`-second pieces with 2 s of overlap, starting at `offset`.
func offlineWords(_ mono: [Float], rate: Double, chunk: Double, offset: Double, locale: Locale) async -> [TimedWord] {
    var words: [TimedWord] = []
    let total = mono.count
    let step = Int(chunk * rate), overlap = Int(2 * rate)
    var lo = offset > 0 ? Int(offset * rate) - step : 0
    while lo < total {
        let spanLo = max(0, lo), spanHi = min(total, lo + step)
        if spanHi <= spanLo { lo += step; continue }
        let from = max(0, spanLo - overlap), to = min(total, spanHi + overlap)
        let part = await transcribeSlice(mono[from..<to], locale: locale)
        let base = Double(from) / rate
        for word in part {
            let shifted = TimedWord(text: word.text, start: word.start + base, end: word.end + base)
            if shifted.mid >= Double(spanLo) / rate && shifted.mid < Double(spanHi) / rate { words.append(shifted) }
        }
        lo += step
    }
    return words.sorted { $0.start < $1.start }
}

@MainActor
func truth(_ options: Options) async {
    guard let path = options.positional.first, let out = options.flags["--out"] else {
        fail("usage: tonedown-cli truth <audio> --out truth.json")
    }
    let rate = 16_000.0
    let mono: [Float]
    do { mono = try loadMono(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let locale = Locale(identifier: options.flags["--locale"] ?? "en_US")
    try? await SpeechWindowDetector.prewarm(locale: locale)
    let first = await offlineWords(mono, rate: rate, chunk: 60, offset: 0, locale: locale)
    let second = await offlineWords(mono, rate: rate, chunk: 60, offset: 27, locale: locale)

    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    let all = settings.filter
    let standard = ToneDownSettings().filter
    func swears(in words: [TimedWord]) -> [Truth.Swear] {
        let texts = words.map(\.text)
        let standardWords = Set(standard.matches(in: texts).flatMap { Array($0.words) })
        return all.matches(in: texts).map { match in
            let first = words[match.words.lowerBound], last = words[match.words.upperBound]
            let text = words[match.words].map(\.text).joined(separator: " ")
            let end = max(first.start + 0.1, min(last.end, first.start + 0.2 + 0.085 * Double(max(text.filter(\.isLetter).count, 2))))
            return Truth.Swear(s: first.start, e: end, text: text, category: match.category.rawValue,
                               standard: match.words.contains { standardWords.contains($0) })
        }
    }
    var found = swears(in: first)
    for other in swears(in: second) where !found.contains(where: { min($0.e, other.e) - max($0.s, other.s) > 0 }) {
        found.append(other)
    }
    found.sort { $0.s < $1.s }
    let result = Truth(duration: Double(mono.count) / rate,
                       words: first.map { Truth.Word(t: $0.text, s: $0.start, e: $0.end) }, swears: found)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    do { try encoder.encode(result).write(to: URL(fileURLWithPath: out)) } catch { fail("Can't write \(out): \(error)") }
    print(String(format: "%@: %.0f s, %d words, %d swears (%d under the default categories)",
                 (path as NSString).lastPathComponent, result.duration, first.count, found.count,
                 found.filter(\.standard).count))
}

struct ScanEntry: Codable {
    var cut: Double
    var ms: Double
    /// [text, start, end]
    var w: [[String]]

    var words: [TimedWord] {
        w.compactMap { fields in
            guard fields.count == 3, let s = Double(fields[1]), let e = Double(fields[2]) else { return nil }
            return TimedWord(text: fields[0], start: s, end: e)
        }
    }
}

@MainActor
func scan(_ options: Options) async {
    guard let path = options.positional.first, let out = options.flags["--out"] else {
        fail("usage: tonedown-cli scan <audio> --out scan.jsonl [--step 0.02] [--window 2.0] [--jobs 4]")
    }
    let rate = 16_000.0
    let mono: [Float]
    do { mono = try loadMono(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let step = options.double("--step", 0.02), window = options.double("--window", 2.0)
    let jobs = max(1, Int(options.double("--jobs", 4)))
    let from = options.double("--from", 0), to = min(options.double("--to", .infinity), Double(mono.count) / rate)
    let locale = Locale(identifier: options.flags["--locale"] ?? "en_US")
    try? await SpeechWindowDetector.prewarm(locale: locale)

    var cuts: [Double] = []
    var cut = max(0.3, from)
    while cut <= to { cuts.append(cut); cut += step }
    let started = ContinuousClock.now
    FileManager.default.createFile(atPath: out, contents: nil)
    guard let handle = FileHandle(forWritingAtPath: out) else { fail("Can't write \(out)") }
    let encoder = JSONEncoder()
    var index = 0
    let source = mono
    while index < cuts.count {
        let batch = Array(cuts[index..<min(cuts.count, index + jobs)])
        let entries = await withTaskGroup(of: ScanEntry.self) { group -> [ScanEntry] in
            for cut in batch {
                group.addTask {
                    let hi = Int((cut * rate).rounded()), lo = max(0, hi - Int(window * rate))
                    let slice = source[lo..<hi]
                    var peak: Float = 0
                    for sample in slice { peak = max(peak, abs(sample)) }
                    guard peak >= 0.002 else { return ScanEntry(cut: cut, ms: 0, w: []) }
                    let clock = ContinuousClock.now
                    let words = await transcribeSlice(slice, locale: locale)
                    let took = ContinuousClock.now - clock
                    let base = Double(lo) / rate
                    return ScanEntry(cut: cut, ms: Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000,
                                     w: words.map { [$0.text, String(format: "%.3f", $0.start + base), String(format: "%.3f", $0.end + base)] })
                }
            }
            var results: [ScanEntry] = []
            for await entry in group { results.append(entry) }
            return results.sorted { $0.cut < $1.cut }
        }
        for entry in entries {
            if let data = try? encoder.encode(entry) {
                handle.write(data)
                handle.write(Data("\n".utf8))
            }
        }
        index += batch.count
    }
    try? handle.close()
    let took = ContinuousClock.now - started
    print(String(format: "%@: %d windows in %.0f s", (path as NSString).lastPathComponent, cuts.count,
                 Double(took.components.seconds)))
}

func loadScan(_ path: String) -> [ScanEntry] {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { fail("Can't read \(path)") }
    let decoder = JSONDecoder()
    return text.split(separator: "\n").compactMap { try? decoder.decode(ScanEntry.self, from: Data($0.utf8)) }
}

/// Where the output differs from the input, in 5 ms slots: the bleeps.
func bleepMask(input: [Float], output: UnsafePointer<Float>, frames: Int, rate: Double) -> [Bool] {
    let step = Int(rate * 0.005)
    var mask: [Bool] = []
    mask.reserveCapacity(frames / step)
    var i = 0
    while i + step <= frames {
        var diff: Float = 0
        for k in i..<(i + step) { diff += abs(output[k * 2] - input[k * 2]) }
        mask.append(diff / Float(step) > 0.002)
        i += step
    }
    return mask
}

struct Score {
    var total = 0
    var touched = 0
    var whole = 0
    var early = 0
    var leaks: [Double] = []
    var outside = 0.0
    var bleeped = 0.0

    var medianLeak: Double { leaks.isEmpty ? 0 : leaks.sorted()[leaks.count / 2] }
    func percentileLeak(_ p: Double) -> Double {
        leaks.isEmpty ? 0 : leaks.sorted()[min(leaks.count - 1, Int(Double(leaks.count) * p))]
    }

    var line: String {
        String(format: "%2d swears | touched %2d | whole %2d | early %2d | leak median %3.0f ms, p75 %3.0f ms, p90 %3.0f ms | bleeped %.1f s, %.1f s outside",
               total, touched, whole, early, medianLeak * 1000, percentileLeak(0.75) * 1000,
               percentileLeak(0.9) * 1000, bleeped, outside)
    }
}

/// Scores a bleep mask against the truth.
/// - touched: some of the word was bleeped.
/// - whole: at most 20 ms of the word played before the bleep, and the bleep held to its end.
/// - early: the bleep began within 80 ms of the word's start.
/// - leak: how much of the word played before the bleep began (the whole word if untouched).
func score(_ truth: Truth, mask: [Bool], standardOnly: Bool) -> Score {
    let slot = 0.005
    var result = Score()
    var claimed = [Bool](repeating: false, count: mask.count)
    for swear in truth.swears where !standardOnly || swear.standard {
        result.total += 1
        let lo = max(0, Int((swear.s / slot).rounded())), hi = min(mask.count, Int((swear.e / slot).rounded()))
        guard lo < hi else { continue }
        for i in max(0, lo - 40)..<min(mask.count, hi + 40) { claimed[i] = true }
        guard let first = (lo..<hi).first(where: { mask[$0] }) else {
            result.leaks.append(swear.e - swear.s)
            continue
        }
        result.touched += 1
        let leak = Double(first - lo) * slot
        result.leaks.append(leak)
        if leak <= 0.08 { result.early += 1 }
        let covered = (first..<hi).filter { mask[$0] }.count
        if leak <= 0.02 && Double(covered) >= 0.9 * Double(hi - first) { result.whole += 1 }
    }
    for i in 0..<mask.count where mask[i] {
        result.bleeped += slot
        if !claimed[i] { result.outside += slot }
    }
    return result
}

func loadTruth(_ path: String) -> Truth {
    guard let data = FileManager.default.contents(atPath: path),
          let truth = try? JSONDecoder().decode(Truth.self, from: data) else { fail("Can't read truth \(path)") }
    return truth
}

func writeMask(_ mask: [Bool], to path: String) {
    try? String(mask.map { $0 ? "1" : "0" }.joined()).write(toFile: path, atomically: true, encoding: .utf8)
}

func scoreCommand(_ options: Options) {
    guard let truthPath = options.flags["--truth"], let maskPath = options.flags["--mask"],
          let text = try? String(contentsOfFile: maskPath, encoding: .utf8) else {
        fail("usage: tonedown-cli score --truth truth.json --mask out.mask")
    }
    let truth = loadTruth(truthPath)
    let mask = text.map { $0 == "1" }
    print("all categories:     " + score(truth, mask: mask, standardOnly: false).line)
    print("default categories: " + score(truth, mask: mask, standardOnly: true).line)
}

/// Runs a scan through the real delay line and the cut-off tracker in
/// virtual time. Each pass is cut at the capture head and takes `--proc`
/// seconds (or the time recorded in the scan) before its decision lands.
@MainActor
func replay(_ options: Options) async {
    guard let path = options.positional.first, let scanPath = options.flags["--scan"] else {
        fail("usage: tonedown-cli replay <audio> --scan scan.jsonl [--truth truth.json] [--delay 0.25] [--proc 0.055]")
    }
    let rate = 48_000.0
    let input: [Float]
    do { input = try loadStereo(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let frames = input.count / 2
    let entries = loadScan(scanPath)
    guard entries.count > 1 else { fail("Empty scan") }
    let scanStep = entries[1].cut - entries[0].cut
    let delay = options.double("--delay", 0.25)
    let fixedProc = options.flags["--proc"].flatMap(Double.init)
    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    if options.switches.contains("--standard") { settings.categories = ProfanityCategory.defaultEnabled }
    let filter = settings.filter
    var tuning = CutoffTracker.Tuning()
    tuning.hop = options.double("--fast-hop", tuning.hop)
    tuning.window = options.double("--fast-window", tuning.window)   // must match the scan's windows
    tuning.tailSlack = options.double("--tail-slack", tuning.tailSlack)
    tuning.goodLeft = options.double("--good-left", tuning.goodLeft)
    tuning.holdExtra = options.double("--hold", tuning.holdExtra)
    tuning.leftGuard = options.double("--left-guard", tuning.leftGuard)
    let padBefore = options.double("--pad-before", settings.detector.padBeforeSeconds)
    let padAfter = options.double("--pad-after", settings.detector.padAfterSeconds)

    let core = CensorCore(sampleRate: rate, capacitySeconds: 20)
    core.delaySeconds = delay
    core.setMode(.beep)
    core.setBeep(frequency: 1000, level: 0.25)
    let board = MarkBoard(core: core)
    var tracker = CutoffTracker(tuning: tuning)
    // Text known ahead of time, if given: captions (.json3, .srt, .vtt) or lyrics (.lrc).
    var follower: ScriptFollower?
    if let scriptPath = options.flags["--script"] {
        guard let script = loadScript(scriptPath) else { fail("Can't read script \(scriptPath)") }
        follower = ScriptFollower(script: script, filter: filter)
    }
    let liveMarks = !options.switches.contains("--script-only")
    var followedPasses = 0

    let delayFrames = Int(delay * rate)
    let total = frames + delayFrames + Int(rate * 0.5)
    let output = UnsafeMutablePointer<Float>.allocate(capacity: total * 2)
    output.initialize(repeating: 0, count: total * 2)
    defer { output.deallocate() }
    let silence = [Float](repeating: 0, count: 1024)

    // Peak per 10 ms of input, for the quiet-span skip.
    let peakStep = Int(rate * 0.01)
    var peaks = [Float](repeating: 0, count: frames / peakStep + 1)
    for i in 0..<frames { peaks[i / peakStep] = max(peaks[i / peakStep], abs(input[2 * i]) + abs(input[2 * i + 1])) }
    func quiet(_ range: Range<Double>) -> Bool {
        let lo = max(0, Int(range.lowerBound * 100)), hi = min(peaks.count, Int(range.upperBound * 100))
        guard lo < hi else { return true }
        return !(lo..<hi).contains { peaks[$0] / 2 >= 0.002 }
    }

    struct Pending { var entry: ScanEntry; var due: Double }
    var pending: Pending?
    var lastCut = 0.0
    var position = 0
    var passes = 0, skipped = 0
    var events: [CutoffTracker.Confirmed] = []
    func frame(_ t: Double) -> Int64 { Int64((t * rate).rounded()) }
    while position < total {
        let n = min(512, total - position)
        if position + n <= frames {
            input.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress! + position * 2, frames: n, channels: 2) }
        } else {
            silence.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress!, frames: n, channels: 2) }
        }
        core.renderInterleaved(output + position * 2, frames: n, channels: 2)
        position += n
        let now = Double(position) / rate

        if let job = pending, now >= job.due {
            pending = nil
            let cut = job.entry.cut
            let start = max(0, cut - tuning.window)
            let decision = tracker.ingest(CutoffTracker.Window(start: start, cut: cut, atStreamStart: start == 0,
                                                               words: job.entry.words),
                                          filter: filter, padBefore: padBefore, padAfter: padAfter,
                                          played: Double(core.playPosition) / rate)
            if liveMarks {
                board.replace(decision.ranges.map { frame($0.lowerBound)..<frame($0.upperBound) },
                              in: frame(decision.zone.lowerBound)..<frame(decision.zone.upperBound), source: .live)
            }
            events.append(contentsOf: decision.confirmed)
            passes += 1
            if follower != nil {
                let scripted = follower!.ingest(job.entry.words, start: start, cut: cut, played: Double(core.playPosition) / rate,
                                                padBefore: padBefore, padAfter: padAfter, hold: tuning.hold)
                board.replace(scripted.marks.map { frame($0.range.lowerBound)..<frame($0.range.upperBound) },
                              in: frame(scripted.zone.lowerBound)..<frame(scripted.zone.upperBound), source: .script)
                if follower!.isFollowing(at: cut) { followedPasses += 1 }
                if options.switches.contains("--trace") {
                    for mark in scripted.marks {
                        print(String(format: "    cut %.2f: script mark %d %.2f to %.2f (%.0f ms)%@", cut, mark.swear, mark.range.lowerBound,
                                     mark.range.upperBound, (mark.range.upperBound - mark.range.lowerBound) * 1000,
                                     follower!.place?.offset.map { String(format: " offset %.2f", $0) } ?? " no offset"))
                    }
                }
            }
        }
        if pending == nil, now - lastCut >= tuning.hop, now >= 0.3, now <= Double(frames) / rate + 0.5 {
            // The newest scan cut at or before the capture head.
            let index = min(entries.count - 1, max(0, Int(((now - entries[0].cut) / scanStep).rounded(.down))))
            let entry = entries[index]
            guard entry.cut <= now + 1e-6 else { continue }
            lastCut = now
            if !tracker.hasOpenTail, quiet((entry.cut - SpeechWindowReplay.quietSpan)..<entry.cut) {
                skipped += 1
                continue
            }
            pending = Pending(entry: entry, due: now + (fixedProc ?? entry.ms / 1000))
        }
    }

    // The block just written is already there to render, so the delay is one block short.
    let aligned = UnsafePointer(output + (delayFrames - 512) * 2)
    let mask = bleepMask(input: input, output: aligned, frames: frames, rate: rate)
    if let maskPath = options.flags["--mask"] { writeMask(mask, to: maskPath) }
    if let out = options.flags["--out"] {
        try? writeStereo(Array(UnsafeBufferPointer(start: aligned, count: frames * 2)), rate: rate, to: URL(fileURLWithPath: out))
    }
    let label = String(format: "%@ delay %.2f", ((path as NSString).lastPathComponent as NSString).deletingPathExtension, delay)
    if let truthPath = options.flags["--truth"] {
        let truth = loadTruth(truthPath)
        let result = score(truth, mask: mask, standardOnly: options.switches.contains("--standard"))
        var audible = ""
        if options.switches.contains("--audible") {
            let heard = await stillAudible(UnsafeBufferPointer(start: aligned, count: frames * 2), rate: rate, truth: truth)
            audible = " | still audible \(heard.count) of \(truth.swears.count)"
            if options.switches.contains("--verbose") {
                for swear in heard { print(String(format: "  still audible: %7.2f %@", swear.s, swear.text)) }
            }
        }
        let followed = follower == nil ? "" : String(format: ", following %.0f%%", 100 * Double(followedPasses) / Double(max(passes, 1)))
        print("\(label): \(result.line)\(audible) | \(passes) passes, \(skipped) skipped\(followed)")
        if options.switches.contains("--verbose") {
            let slot = 0.005
            for swear in truth.swears {
                let lo = max(0, Int((swear.s / slot).rounded())), hi = min(mask.count, Int((swear.e / slot).rounded()))
                let first = (lo..<hi).first { mask[$0] }
                print(String(format: "  %7.2f %-16@ %@", swear.s, swear.text as NSString,
                             first.map { String(format: "leak %3.0f ms", Double($0 - lo) * slot * 1000) } ?? "MISSED"))
            }
        }
    } else {
        print("\(label): \(events.count) confirmed, \(passes) passes, \(skipped) skipped")
    }
}

/// Truth swears a listener could still make out: the recognizer, given the
/// whole output as context, still finds a swear at the same place.
func stillAudible(_ stereo: UnsafeBufferPointer<Float>, rate: Double, truth: Truth) async -> [Truth.Swear] {
    // Down to 16 kHz mono for the recognizer.
    let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true)!
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)!
    let frames = stereo.count / 2
    guard let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(frames)),
          let converter = AVAudioConverter(from: source, to: target),
          let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(frames) * 16_000 / rate) + 4096)
    else { return [] }
    input.frameLength = AVAudioFrameCount(frames)
    input.floatChannelData![0].update(from: stereo.baseAddress!, count: stereo.count)
    var consumed = false
    var error: NSError?
    converter.convert(to: output, error: &error) { _, status in
        if consumed { status.pointee = .endOfStream; return nil }
        consumed = true
        status.pointee = .haveData
        return input
    }
    let mono = Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    let locale = Locale(identifier: "en_US")
    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    let filter = settings.filter
    var found: [Double] = []
    for offset in [0.0, 27.0] {
        let words = await offlineWords(mono, rate: 16_000, chunk: 60, offset: offset, locale: locale)
        for match in filter.matches(in: words.map(\.text)) { found.append(words[match.words.lowerBound].start) }
    }
    return truth.swears.filter { swear in found.contains { $0 > swear.s - 0.35 && $0 < swear.e + 0.35 } }
}

enum SpeechWindowReplay {
    /// Mirrors `SpeechWindowDetector.quietSpan`.
    static let quietSpan = 0.5
}

/// Experiment: how soon after a swear starts does each recognizer variant name it?
/// For every truth swear, transcribes the 2 s up to cuts at start + 60...420 ms.
@MainActor
func probeTail(_ options: Options) async {
    guard let path = options.positional.first, let truthPath = options.flags["--truth"] else {
        fail("usage: tonedown-cli probe-tail <audio> --truth truth.json")
    }
    let rate = 16_000.0
    let mono: [Float]
    do { mono = try loadMono(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let truth = loadTruth(truthPath)
    let locale = Locale(identifier: "en_US")
    try? await SpeechWindowDetector.prewarm(locale: locale)
    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    let filter = settings.filter
    let roots = ["fuck", "fucking", "fucked", "fucker", "motherfucker", "shit", "shitty", "bullshit", "bitch", "bitches",
                 "asshole", "ass", "damn", "goddamn", "dick", "cock", "cunt", "bastard", "piss", "pissed", "prick", "twat",
                 "bollocks", "wanker", "arse", "crap", "hell", "pussy", "slut", "whore"]
    var variants: [(String, SpeechWindowDetector.Variant)] = [("baseline", .init())]
    var v = SpeechWindowDetector.Variant(); v.contextualStrings = roots; variants.append(("context", v))
    v = SpeechWindowDetector.Variant(); v.alternatives = true; variants.append(("alternatives", v))
    v = SpeechWindowDetector.Variant(); v.alternatives = true; v.contextualStrings = roots; variants.append(("context+alt", v))
    v = SpeechWindowDetector.Variant(); v.dictation = true; variants.append(("dictation", v))
    v = SpeechWindowDetector.Variant(); v.dictation = true; v.contextualStrings = roots; variants.append(("dictation+context", v))
    v = SpeechWindowDetector.Variant(); v.fastResults = true; variants.append(("fastResults", v))
    if let only = options.flags["--policy"] { variants = variants.filter { $0.0 == only || $0.0 == "baseline" } }
    let offsets = stride(from: 0.06, through: 0.42, by: 0.04).map { $0 }
    for (name, variant) in variants {
        var firstNamed: [Double?] = []
        var times: [Double] = []
        for swear in truth.swears {
            var named: Double?
            for offset in offsets {
                let cut = swear.s + offset
                let hi = min(mono.count, Int((cut * rate).rounded())), lo = max(0, hi - Int(2.0 * rate))
                guard hi > lo, let buffer = LookaheadService.makeBuffer(mono[lo..<hi], format: nil) else { continue }
                let clock = ContinuousClock.now
                guard let result = try? await SpeechWindowDetector.transcribe(buffer, startTime: .zero, locale: locale, variant: variant)
                else { continue }
                let took = ContinuousClock.now - clock
                times.append(Double(took.components.attoseconds) / 1e15 + Double(took.components.seconds) * 1000)
                let base = Double(lo) / rate
                var hit = false
                for reading in [result.primary] + result.alternatives {
                    for match in filter.matches(in: reading.map(\.text)) {
                        let last = reading[match.words.upperBound]
                        if last.end + base > swear.s - 0.05 { hit = true }
                    }
                }
                if hit { named = offset; break }
            }
            firstNamed.append(named)
        }
        let got = firstNamed.compactMap { $0 }.sorted()
        func by(_ t: Double) -> Int { got.filter { $0 <= t + 1e-9 }.count }
        times.sort()
        print(String(format: "%-18@ named by +100 ms: %2d, +140: %2d, +180: %2d, +220: %2d, +260: %2d, +300: %2d, +420: %2d of %d | median %@ | %.0f ms per pass",
                     name as NSString, by(0.10), by(0.14), by(0.18), by(0.22), by(0.26), by(0.30), by(0.42), truth.swears.count,
                     got.isEmpty ? "-" : String(format: "+%.0f ms", got[got.count / 2] * 1000),
                     times.isEmpty ? 0 : times[times.count / 2]))
    }
}

/// Loads captions or lyrics by file extension.
func loadScript(_ path: String) -> Script? {
    guard let data = FileManager.default.contents(atPath: path) else { return nil }
    let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
    switch (path as NSString).pathExtension.lowercased() {
    case "json3", "json": return Script.youTube(json3: data, title: title)
    case "lrc": return String(data: data, encoding: .utf8).flatMap { Script.lrc($0, title: title) }
    case "yaml", "yml": return String(data: data, encoding: .utf8).flatMap { Script.lyricsFile($0, title: title) }
    default: return String(data: data, encoding: .utf8).flatMap { Script.subtitles($0, title: title) }
    }
}

/// Experiment: how many of the truth's swears does each extra offline pass
/// find, and how fast does the union grow? `tonedown-cli passes <audio> --truth truth.json`
@MainActor
func passesCommand(_ options: Options) async {
    guard let path = options.positional.first, let truthPath = options.flags["--truth"] else {
        fail("usage: tonedown-cli passes <audio> --truth truth.json")
    }
    let rate = 16_000.0
    let mono: [Float]
    do { mono = try loadMono(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let truth = loadTruth(truthPath)
    let locale = Locale(identifier: "en_US")
    try? await SpeechWindowDetector.prewarm(locale: locale)
    var settings = ToneDownSettings()
    settings.categories = Set(ProfanityCategory.builtIn)
    let filter = settings.filter
    var union = Set<Int>()
    var extra = 0
    for (chunk, offset) in [(20.0, 0.0), (11.0, 3.0), (47.0, 0.0), (61.0, 7.0), (29.0, 5.0), (19.0, 9.0), (37.0, 11.0), (83.0, 13.0)] {
        let clock = ContinuousClock.now
        let words = await offlineWords(mono, rate: rate, chunk: chunk, offset: offset, locale: locale)
        let took = ContinuousClock.now - clock
        let starts = filter.matches(in: words.map(\.text)).map { words[$0.words.lowerBound].start }
        var found = Set<Int>()
        for (index, swear) in truth.swears.enumerated() where starts.contains(where: { $0 > swear.s - 0.4 && $0 < swear.e + 0.3 }) {
            found.insert(index)
        }
        let unmatched = starts.filter { start in !truth.swears.contains { start > $0.s - 0.4 && start < $0.e + 0.3 } }.count
        extra += unmatched
        union.formUnion(found)
        print(String(format: "%2.0f s windows: finds %2d of %d, union so far %2d, %d not in the truth, %.1f s",
                     chunk, found.count, truth.swears.count, union.count, unmatched,
                     Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18))
    }
}

/// Experiment: where does a pass's time go? `tonedown-cli bench-pass <audio> [--window 2] [--from 20] [--to 60]`
@MainActor
func benchPass(_ options: Options) async {
    guard let path = options.positional.first else { fail("usage: tonedown-cli bench-pass <audio>") }
    let rate = 16_000.0
    let mono: [Float]
    do { mono = try loadMono(URL(fileURLWithPath: path), rate: rate) } catch { fail("Can't read \(path): \(error)") }
    let window = options.double("--window", 2.0), from = options.double("--from", 20), to = options.double("--to", 60)
    let locale = Locale(identifier: "en_US")
    try? await SpeechWindowDetector.prewarm(locale: locale)
    func seconds(_ d: Duration) -> Double { Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15 }
    struct Variant { var name: String; var options: SpeechAnalyzer.Options; var prepared: Bool }
    var variants = [
        Variant(name: "fresh, userInitiated", options: .init(priority: .userInitiated, modelRetention: .processLifetime), prepared: false),
        Variant(name: "prepared ahead", options: .init(priority: .userInitiated, modelRetention: .processLifetime), prepared: true),
        Variant(name: "fresh, high", options: .init(priority: .high, modelRetention: .processLifetime), prepared: false),
    ]
    if #available(macOS 27, *) {
        variants.append(Variant(name: "prepared, no limits, high", options: .init(priority: .high, modelRetention: .processLifetime, ignoresResourceLimits: true), prepared: true))
        variants.append(Variant(name: "fresh, no limits, high", options: .init(priority: .high, modelRetention: .processLifetime, ignoresResourceLimits: true), prepared: false))
    }
    let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [SpeechWindowDetector.makeTranscriber(locale: locale)])
    print("analyzer format: \(bestFormat.map { "\($0)" } ?? "none")")
    for variant in variants {
        print("variant \(variant.name)")
        var times: [Double] = [], setups: [Double] = []
        var cut = from
        while cut <= to {
            defer { cut += 0.25 }
            let hi = Int(cut * rate), lo = max(0, hi - Int(window * rate))
            guard let buffer = LookaheadService.makeBuffer(mono[lo..<hi], format: nil) else { continue }
            let setupClock = ContinuousClock.now
            let transcriber = SpeechWindowDetector.makeTranscriber(locale: locale)
            let analyzer = SpeechAnalyzer(modules: [transcriber], options: variant.options)
            if variant.prepared { try? await analyzer.prepareToAnalyze(in: bestFormat) }
            let setup = seconds(ContinuousClock.now - setupClock)
            let clock = ContinuousClock.now
            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            continuation.yield(AnalyzerInput(buffer: buffer, bufferStartTime: .zero))
            continuation.finish()
            async let collected: Int = {
                var count = 0
                for try await result in transcriber.results where result.isFinal { count += result.text.characters.count }
                return count
            }()
            do {
                try await analyzer.start(inputSequence: stream)
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            } catch { await analyzer.cancelAndFinishNow() }
            _ = try? await collected
            times.append(seconds(ContinuousClock.now - clock) + (variant.prepared ? 0 : setup))
            setups.append(setup)
        }
        times.sort(); setups.sort()
        print(String(format: "%@ pass median %3.0f ms, p90 %3.0f ms (setup median %3.0f ms)",
                     variant.name.padding(toLength: 28, withPad: " ", startingAt: 0),
                     times[times.count / 2], times[Int(Double(times.count) * 0.9)], setups[setups.count / 2]))
    }
}
