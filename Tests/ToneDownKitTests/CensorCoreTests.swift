import CoreAudio
import Foundation
import Testing
@testable import ToneDownKit

/// Drives the real-time core the way the audio device would: write a block of
/// captured audio, then render a block of output. Because the block just
/// captured is already available when rendering, output frame `i` carries
/// input frame `i - (delay - block)`.
private struct Harness {
    static let block = 512
    let core: CensorCore
    let rate: Double
    var input: [Float] = []   // interleaved stereo, everything written so far
    var output: [Float] = []  // interleaved stereo, everything rendered so far

    init(rate: Double = 48_000, delay: Double = 0.5, mode: CensorMode = .silence) {
        self.rate = rate
        core = CensorCore(sampleRate: rate, capacitySeconds: 4)
        core.delaySeconds = delay
        core.setMode(mode)
    }

    /// Feeds `frames` of a ramp signal (each sample unique) and renders the same amount.
    mutating func run(frames: Int, block: Int = Harness.block) {
        var done = 0
        while done < frames {
            let n = min(block, frames - done)
            var chunk = [Float](repeating: 0, count: n * 2)
            for i in 0..<n {
                let value = Float((input.count / 2 + i) % 10_000 + 1) / 20_000
                chunk[2 * i] = value
                chunk[2 * i + 1] = -value
            }
            input += chunk
            chunk.withUnsafeBufferPointer { core.writeInterleaved($0.baseAddress!, frames: n, channels: 2) }
            var rendered = [Float](repeating: 0, count: n * 2)
            rendered.withUnsafeMutableBufferPointer { core.renderInterleaved($0.baseAddress!, frames: n, channels: 2) }
            output += rendered
            done += n
        }
    }

    func outputFrame(_ i: Int) -> Float { output[2 * i] }
    /// Output index at which input frame `i` is heard.
    func heard(_ i: Int) -> Int { i + Int(core.delaySeconds * rate) - Harness.block }
    func inputFrame(_ i: Int) -> Float { input[2 * i] }
}

@Suite struct CensorCoreTests {
    @Test func delaysAudioByTheConfiguredAmount() {
        var h = Harness(delay: 0.5)
        h.run(frames: 48_000)
        #expect(h.outputFrame(1000) == 0, "nothing plays before the buffer fills")
        // After the fade-in, output is the input shifted by exactly the delay.
        for i in stride(from: 2_000, to: 24_000, by: 997) {
            #expect(h.outputFrame(h.heard(i)) == h.inputFrame(i))
        }
        #expect(h.core.playPosition == Int64(48_000 - 24_000 + Harness.block))
    }

    @Test func silencesMarkedFramesBeforeTheyPlay() {
        var h = Harness(delay: 0.5)
        h.run(frames: 30_000)
        // Frames 10_000..<12_000 were captured but not yet played (playhead ≈ 6_000).
        let missed = h.core.mark(10_000..<12_000)
        #expect(missed == 0)
        h.run(frames: 18_000)
        // Fully muted inside the range (after the 4 ms ramp)…
        for i in stride(from: 10_000 + 200, to: 12_000, by: 50) {
            #expect(h.outputFrame(h.heard(i)) == 0)
        }
        // …and untouched well outside it.
        #expect(h.outputFrame(h.heard(9_000)) == h.inputFrame(9_000))
        #expect(h.outputFrame(h.heard(12_500)) == h.inputFrame(12_500))
    }

    @Test func beepsOverMarkedFrames() {
        var h = Harness(delay: 0.5, mode: .beep)
        h.core.setBeep(frequency: 1000, level: 0.5)
        h.run(frames: 30_000)
        h.core.mark(10_000..<14_800)
        h.run(frames: 18_000)
        let start = h.heard(10_000) + 400
        let beep = (start..<(start + 4_000)).map { h.outputFrame($0) }
        let peak = beep.map(abs).max() ?? 0
        #expect(peak > 0.45 && peak <= 0.5001, "beep at the configured level")
        // The original programme isn't mixed under the beep: L and R are identical.
        #expect((start..<(start + 4_000)).allSatisfy { h.output[2 * $0] == h.output[2 * $0 + 1] })
    }

    @Test func reportsFramesThatAlreadyPlayed() {
        var h = Harness(delay: 0.5)
        h.run(frames: 40_000)
        let playhead = h.core.playPosition   // 16_512
        let missed = h.core.mark((playhead - 1_000)..<(playhead + 1_000))
        #expect(missed == 1_000)
    }

    @Test func increasingDelayInsertsSilenceInsteadOfReplaying() {
        var h = Harness(delay: 0.5)
        h.run(frames: 48_000)
        h.core.delaySeconds = 1.0
        h.run(frames: 48_000)
        #expect(h.core.resyncCount == 1)
        // After the jump the playhead re-renders positions it already played; those must be silent.
        let afterJump = 48_000
        #expect((afterJump + 100 ..< afterJump + 20_000).allSatisfy { h.outputFrame($0) == 0 })
        // Once past the previously played region, audio resumes 1 s behind.
        let later = 96_000 - 1_000
        #expect(h.outputFrame(later) == h.inputFrame(later - 48_000 + Harness.block))
    }

    @Test func flushDropsBufferedSoundInsteadOfPlayingIt() {
        var h = Harness(delay: 0.5)
        h.run(frames: 48_000)
        let flushedAt = Int(h.core.writePosition)   // 48_000 captured, about 24_000 of them unplayed
        h.core.flush()
        h.run(frames: 48_000)
        // What was captured before the flush never plays…
        let silentUntil = h.heard(flushedAt)
        #expect((48_000 + 300 ..< silentUntil - 300).allSatisfy { h.outputFrame($0) == 0 })
        // …and sound captured after it plays on time.
        let later = flushedAt + 5_000
        #expect(h.outputFrame(h.heard(later)) == h.inputFrame(later))
        #expect(h.core.resyncCount == 0, "a flush isn't a re-alignment")
    }

    @Test func readsMonoDownmixForAnalysis() {
        var h = Harness(delay: 0.5)
        h.run(frames: 4_096)
        var buffer = [Float](repeating: 1, count: 1_000)
        let read = buffer.withUnsafeMutableBufferPointer { h.core.readMono(from: 100, into: $0.baseAddress!, count: 1_000) }
        #expect(read == 1_000)
        #expect(buffer.allSatisfy { $0 == 0 }, "L and R cancel in the test signal")
        let tail = buffer.withUnsafeMutableBufferPointer { h.core.readMono(from: 4_000, into: $0.baseAddress!, count: 1_000) }
        #expect(tail == 96, "can't read past the write head")
    }

    @Test func mixesPassThroughAudioWithoutDelay() {
        // Excluded apps (calls) arrive on a second tap and must play immediately,
        // on top of the delayed programme, even before the delay line fills.
        let core = CensorCore(sampleRate: 48_000, capacitySeconds: 4)
        core.delaySeconds = 0.5
        let frames = 512
        let input = AudioBufferList.allocate(maximumBuffers: 2)
        let output = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(input.unsafeMutablePointer); free(output.unsafeMutablePointer) }
        var programme = [Float](repeating: 0.1, count: frames * 2)
        var direct = [Float](repeating: 0.25, count: frames * 2)
        var rendered = [Float](repeating: 9, count: frames * 2)
        programme.withUnsafeMutableBytes { tapA in
            direct.withUnsafeMutableBytes { tapB in
                rendered.withUnsafeMutableBytes { out in
                    input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(tapA.count), mData: tapA.baseAddress)
                    input[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(tapB.count), mData: tapB.baseAddress)
                    output[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(out.count), mData: out.baseAddress)
                    core.write(input.unsafePointer, firstBuffer: 0)
                    core.render(output.unsafeMutablePointer, mixing: input.unsafePointer, directBuffer: 1)
                }
            }
        }
        // The delayed programme hasn't started yet; the pass-through audio has.
        #expect(rendered.allSatisfy { $0 == 0.25 })
    }

    @Test func outputGainScalesWhatPlays() {
        // Output devices without a volume control get the volume in software.
        var h = Harness(delay: 0.25)
        h.core.setOutputGain(0.5)
        h.run(frames: 30_000)
        for i in stride(from: 4_000, to: 18_000, by: 701) {
            #expect(abs(h.outputFrame(h.heard(i)) - 0.5 * h.inputFrame(i)) < 1e-6)
        }
        h.core.setOutputGain(1)
        h.run(frames: 12_000)
        let i = 30_000
        #expect(h.outputFrame(h.heard(i)) == h.inputFrame(i), "back to unity after the ramp")
    }

    @Test func staleMarksFromAnEarlierLapAreIgnored() {
        // Capacity rounds up to 2^18 = 262_144 frames at 48 kHz × 4 s.
        var h = Harness(delay: 0.25)
        h.run(frames: 20_000)
        h.core.mark(15_000..<16_000)
        let lap = Int(h.core.capacityFrames)
        h.run(frames: lap + 20_000)
        // The same ring slots one lap later must not be censored.
        let i = lap + 15_500
        #expect(h.outputFrame(h.heard(i)) == h.inputFrame(i))
    }
}
