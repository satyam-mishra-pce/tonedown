import AppKit
import AudioToolbox
import AVFoundation
import CoreAudio

/// Plays a short sample of the bleep tone from the settings window.
/// ToneDown's own output is excluded from its tap, so the preview is
/// heard immediately rather than after the delay. It always plays on the real
/// output device: while ToneDown keeps the picture in sync, the default output
/// is its sync device, which doesn't make a sound.
@MainActor
final class BeepPreview {
    static let shared = BeepPreview()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private var stopTask: Task<Void, Never>?

    private init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
    }

    func play(frequency: Double, level: Double, duration: Double = 0.6, device: AudioObjectID? = nil) {
        let frames = AVAudioFrameCount(format.sampleRate * duration)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        let ramp = Int(format.sampleRate * 0.005)
        for i in 0..<Int(frames) {
            let envelope = min(1, Double(min(i, Int(frames) - 1 - i)) / Double(ramp))
            let sample = Float(sin(2 * .pi * frequency * Double(i) / format.sampleRate) * level * envelope)
            buffer.floatChannelData![0][i] = sample
            buffer.floatChannelData![1][i] = sample
        }
        do {
            if !engine.isRunning {
                if var device, let unit = engine.outputNode.audioUnit {
                    AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                         &device, UInt32(MemoryLayout<AudioObjectID>.size))
                }
                try engine.start()
            }
            player.stop()
            player.scheduleBuffer(buffer)
            player.play()
            // Release the output device once the sample has played.
            stopTask?.cancel()
            stopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(duration + 0.3))
                guard !Task.isCancelled else { return }
                self?.player.stop()
                self?.engine.stop()
            }
        } catch {
            NSSound.beep()
        }
    }
}
