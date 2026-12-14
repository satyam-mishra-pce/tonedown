import AVFoundation
import AppKit
import ToneDownKit

/// Hidden checks of the parts of "what's playing" that depend on how the app
/// is signed: macOS's Apple Events consent and Shazam's App ID check. Both
/// have to run from the signed app, started with `open` so that macOS treats
/// ToneDown as the app asking:
///
///     open build/ToneDown.app --args --test-shazam song.wav report.txt [--at seconds]
///     open build/ToneDown.app --args --test-apple-events report.txt com.apple.Safari com.apple.Music
///
/// Each writes what it found to the report, logs it, and quits.
@MainActor
enum LookupTest {
    private static let log = Log("selftest")

    static var shazamArguments: (input: String, report: String)? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--test-shazam"), args.count > index + 2 else { return nil }
        return (args[index + 1], args[index + 2])
    }

    static var appleEventsArguments: (report: String, apps: [String])? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--test-apple-events"), args.count > index + 2 else { return nil }
        return (args[index + 1], Array(args[(index + 2)...]).filter { !$0.hasPrefix("-") })
    }

    static var isRunning: Bool { shazamArguments != nil || appleEventsArguments != nil }

    static func run() async {
        var report: [String] = []
        func note(_ line: String) {
            report.append(line)
            log.info("\(line, privacy: .public)")
        }
        let path = shazamArguments?.report ?? appleEventsArguments?.report ?? "/dev/null"
        defer {
            try? report.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
            NSApp.terminate(nil)
        }
        if let (input, _) = shazamArguments {
            await shazam(input, note: note)
        }
        if let (_, apps) = appleEventsArguments {
            await appleEvents(apps, note: note)
        }
    }

    /// Matches 8 seconds of the file, as ToneDown does with what is playing.
    private static func shazam(_ input: String, note: (String) -> Void) async {
        let args = CommandLine.arguments
        var at = 30.0
        if let index = args.firstIndex(of: "--at"), index + 1 < args.count, let value = Double(args[index + 1]) { at = value }
        let samples: [Float], rate: Double
        do {
            let file = try AVAudioFile(forReading: URL(fileURLWithPath: input))
            rate = file.processingFormat.sampleRate
            let frames = AVAudioFrameCount(8 * rate)
            file.framePosition = min(AVAudioFramePosition(at * rate), max(0, file.length - AVAudioFramePosition(frames)))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
                note("shazam: couldn't make a buffer"); return
            }
            try file.read(into: buffer, frameCount: frames)
            let channels = Int(file.processingFormat.channelCount)
            samples = (0..<Int(buffer.frameLength)).map { frame in
                (0..<channels).reduce(Float(0)) { $0 + buffer.floatChannelData![$1][frame] } / Float(channels)
            }
        } catch {
            note("shazam: couldn't read \(input): \(error.localizedDescription)")
            return
        }
        note(String(format: "shazam: matching %.1f s of %@ from %.1f s, %.0f Hz", Double(samples.count) / rate, input, at, rate))
        switch await MusicIdentifier().identify(samples, rate: rate) {
        case .song(let song):
            note(String(format: "shazam: MATCH \"%@\" by %@ at %.1f s, explicit %@", song.title, song.artist, song.offset, song.isExplicit ? "yes" : "no"))
        case .noMatch:
            note("shazam: NO MATCH")
        case .unavailable(let reason):
            note("shazam: FAILED \(reason)")
        }
    }

    /// Reads video tabs from browsers and the current track from music apps.
    /// Waits up to a minute for each answer, so there is time to answer the prompt.
    private static func appleEvents(_ apps: [String], note: (String) -> Void) async {
        for app in apps {
            do {
                if BrowserTabs.families[app] != nil {
                    let tabs = try await BrowserTabs.videoTabs(of: app, timeout: 60)
                    note("\(app): \(tabs.count) video tab(s)")
                    for tab in tabs { note("\(app): \(tab.active ? "front" : "tab") \"\(tab.title)\" \(tab.url)") }
                } else if let track = try await WhatsPlaying.track(of: app, timeout: 60) {
                    note("\(app): playing \"\(track.title)\" by \(track.artist), album \"\(track.album)\", \(Int(track.duration)) s")
                } else {
                    note("\(app): not playing")
                }
            } catch {
                note("\(app): FAILED \(error)")
            }
        }
    }
}
