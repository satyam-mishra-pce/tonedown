import AppKit
import CoreAudio
import ToneDownKit

/// Hidden end-to-end check of the live audio path:
///
///     open build/ToneDown.app --args --self-test in.wav out.wav
///
/// Turns filtering on, plays `in.wav` with `afplay` (as any app would), records
/// ToneDown's own output (what the listener hears), writes it to `out.wav`
/// plus a `.txt` report, then quits. Transcribe the result with
/// `tonedown-cli check out.wav` to confirm nothing leaked.
@MainActor
enum SelfTest {
    private static let log = Log("selftest")

    static var arguments: (input: String, output: String)? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--self-test"), args.count > index + 2 else { return nil }
        return (args[index + 1], args[index + 2])
    }

    /// `--sync-test report.txt`: measures how well the latency ToneDown reports
    /// to players matches when their sound is actually heard.
    static var syncReport: String? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--sync-test"), args.count > index + 1 else { return nil }
        return args[index + 1]
    }

    static var isRunning: Bool { arguments != nil || syncReport != nil }

    /// `--with-bridge`: also serve the browser extension during a test, so the
    /// browser can be taken off the delay the way it is in normal use.
    static var wantsBridge: Bool { CommandLine.arguments.contains("--with-bridge") }

    /// Runs ToneDown with the sync device for a while and records when loud
    /// clicks leave for the speaker (host ticks), alongside the latency it
    /// reports to players. Pair it with `tonedown-cli click`, which plays clicks
    /// into the sync device and prints when it presented each one: a player
    /// shows the matching frame at presented + reported latency, and the
    /// listener hears it at left-for-speaker + the device's own latency.
    static func runSync(model: AppModel, report path: String) async {
        var report: [String] = []
        func note(_ line: String) {
            report.append(line)
            log.info("\(line, privacy: .public)")
            try? report.joined(separator: "\n").write(toFile: path + ".partial", atomically: true, encoding: .utf8)
        }
        defer {
            try? report.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(atPath: path + ".partial")
            NSApp.terminate(nil)
        }

        note("permission: \(AudioCapturePermission.current)")
        note("driver loaded: \(SyncOutput.isInstalled), version \(SyncOutput.driverVersion.map(String.init) ?? "-")")
        if !model.settings.syncPicture { model.settings.syncPicture = true }
        // `--delay s` for the test only; the user's setting is put back afterwards.
        let savedDelay = model.settings.delaySeconds, savedTiming = model.settings.timing
        let args = CommandLine.arguments
        if let index = args.firstIndex(of: "--delay"), index + 1 < args.count, let delay = Double(args[index + 1]) {
            model.settings.timing = .manual
            model.settings.delaySeconds = delay
        } else {
            model.settings.timing = .automatic
        }
        defer {
            model.settings.delaySeconds = savedDelay
            model.settings.timing = savedTiming
        }
        await model.enable()
        for _ in 0..<200 where !(model.phase == .running && model.detectorReady && model.syncState != .off) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        note("phase \(model.phase), sync \(model.syncState), output \(model.deviceInfo?.outputDeviceName ?? "?"), delay \(model.settings.effectiveDelay) s")
        guard model.syncState == .active else {
            note("sync is not active; nothing to measure")
            return
        }
        // `--exclude bundleID`: take one running app off the delayed path for the test.
        if let index = args.firstIndex(of: "--exclude"), index + 1 < args.count {
            let pids = NSRunningApplication.runningApplications(withBundleIdentifier: args[index + 1]).map(\.processIdentifier)
            model.engine.setBypass(Set(pids))
            note("bypassing the delay for \(args[index + 1]) (pid \(pids.map(String.init).joined(separator: ", ")))")
        }
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        note(String(format: "reported %.4f s; output device latency %.4f s; timebase %u/%u",
                    SyncOutput.reportedLatency() ?? .nan, model.engine.outputDeviceLatency, timebase.numer, timebase.denom))
        model.engine.setOutputProbe(true)
        note(String(format: "CLOCK wall=%.6f ticks=%llu", Date().timeIntervalSince1970, mach_absolute_time()))
        note("READY")
        var seconds = 25.0
        if let index = args.firstIndex(of: "--seconds"), index + 1 < args.count, let value = Double(args[index + 1]) {
            seconds = value
        }
        try? await Task.sleep(for: .seconds(seconds))
        for click in model.engine.outputProbeClicks { note("OUT \(click)") }
        if let cycle = model.engine.outputProbeCycle {
            note("CYCLE now \(cycle.now) in \(cycle.input) out \(cycle.output) flags \(String(cycle.flags, radix: 16)) gap \(model.engine.ioGapSeconds)")
        }
        model.engine.setOutputProbe(false)
        if args.contains("--restart") {
            // A restart (device change, wake, settings) must settle back into sync, not loop.
            model.engine.restart()
            try? await Task.sleep(for: .seconds(8))
            let isDefault = SyncOutput.device().map { (try? AudioObjectID.defaultOutputDevice()) == $0 } ?? false
            note("after restart: phase \(model.phase), sync \(model.syncState), sync device is the default: \(isDefault)")
        }
        model.disable()
    }


    static func run(model: AppModel, input: String, output: String) async {
        var report: [String] = []
        func note(_ line: String) {
            report.append(line)
            log.info("\(line, privacy: .public)")
        }
        defer {
            try? report.joined(separator: "\n").write(toFile: output + ".txt", atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }

        note("permission: \(AudioCapturePermission.current)")
        // Options for this run only; the user's settings are put back afterwards.
        //   --no-read-ahead      don't read the played file ahead (listening only)
        //   --script-url URL     treat this YouTube address as what is playing, and look its captions up
        //   --delay s            a manual delay instead of automatic timing
        let saved = model.settings
        defer { model.settings = saved }
        let args = CommandLine.arguments
        if args.contains("--no-read-ahead") { model.settings.readAheadFiles = false }
        if let index = args.firstIndex(of: "--delay"), index + 1 < args.count, let delay = Double(args[index + 1]) {
            model.settings.timing = .manual
            model.settings.delaySeconds = delay
        } else {
            model.settings.timing = .automatic
        }
        if let index = args.firstIndex(of: "--script-url"), index + 1 < args.count {
            model.settings.lookUpOnline = true
            await model.engine.whatsPlaying.force(addresses: [args[index + 1]])
        } else {
            model.settings.lookUpOnline = false
        }
        await model.enable()
        for _ in 0..<200 where !(model.phase == .running && model.detectorReady) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard model.phase == .running, model.detectorReady else {
            note("engine did not start: \(model.phase) \(model.lastError ?? "")")
            return
        }
        note("engine running on \(model.deviceInfo?.outputDeviceName ?? "?") delay \(model.currentDelay)s, timing \(model.settings.timing.rawValue), read-ahead \(model.settings.readAheadFiles), lookups \(model.settings.lookUpOnline)")

        let recorder: ProcessRecorder
        do {
            recorder = try ProcessRecorder(pid: getpid(), maxSeconds: 300, clockDevice: model.realOutputDevice)
            try recorder.start()
        } catch {
            note("recorder failed: \(error.localizedDescription)")
            return
        }

        try? await Task.sleep(for: .seconds(0.5))
        // `--player CLI --schedule S` plays the file with AVPlayer instead,
        // through `tonedown-cli play`, with seeks and pauses.
        let player = Process()
        if let index = args.firstIndex(of: "--player"), index + 1 < args.count {
            player.executableURL = URL(fileURLWithPath: args[index + 1])
            player.arguments = ["play", input]
            if let index = args.firstIndex(of: "--schedule"), index + 1 < args.count {
                player.arguments! += ["--schedule", args[index + 1]]
            }
            note("playing with AVPlayer: \(player.arguments!.joined(separator: " "))")
        } else {
            player.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            player.arguments = [input]
        }
        do { try player.run() } catch {
            note("the player failed to start: \(error.localizedDescription)")
            return
        }
        // Note how ToneDown's method and delay change while the file plays.
        let began = ContinuousClock.now
        let cpuBefore = Self.cpuSeconds()
        var lastMethod: CensorEngine.Method?
        var lastDelay = -1.0
        while player.isRunning {
            if model.method != lastMethod || model.currentDelay != lastDelay {
                lastMethod = model.method
                lastDelay = model.currentDelay
                let at = ContinuousClock.now - began
                note(String(format: "  +%.1f s: %@, delay %.2f s", Double(at.components.seconds) + Double(at.components.attoseconds) / 1e18,
                            String(describing: model.method), model.currentDelay))
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let played = ContinuousClock.now - began
        let playedSeconds = Double(played.components.seconds) + Double(played.components.attoseconds) / 1e18
        note(String(format: "ToneDown used %.0f%% of one core while it played; recognizer pass %.0f ms on average",
                    (Self.cpuSeconds() - cpuBefore) / max(playedSeconds, 1) * 100, model.averageProcessing * 1000))
        try? await Task.sleep(for: .seconds(model.currentDelay + 1.0))
        recorder.stop()

        do {
            try recorder.write(to: URL(fileURLWithPath: output))
            note(String(format: "recorded %.1fs to %@", recorder.recordedSeconds, output))
        } catch {
            note("write failed: \(error.localizedDescription)")
        }
        let whole = model.events.filter(\.wasWhole).count
        note("censored \(model.censoredCount), whole \(whole), by the end of the first sound \(model.caughtInTimeCount), bleeped audio \(String(format: "%.2f", model.engine.censoredSeconds))s")
        for event in model.events.reversed() {
            note(String(format: "  %@ lead %+.2fs, %.2fs of it played first", event.masked, event.leadSeconds, event.missedSeconds))
        }
        model.disable()
    }

    /// CPU time this process has used so far, user and system.
    static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
