import CToneDownDSP
import CoreAudio
import Foundation

/// How censored words are replaced.
public enum CensorMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case beep
    case silence

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .beep: "Beep"
        case .silence: "Silence"
        }
    }
}

/// Swift owner of the real-time C core. Thread-safe: configuration setters are
/// atomic, capture/render must each be called from a single real-time thread,
/// and analysis calls may come from any other thread.
public final class CensorCore: @unchecked Sendable {
    let raw: OpaquePointer
    public let sampleRate: Double

    public init(sampleRate: Double, capacitySeconds: Double = 20) {
        guard let core = td_core_create(sampleRate, capacitySeconds) else {
            fatalError("ToneDown: unable to allocate the audio delay line")
        }
        raw = core
        self.sampleRate = sampleRate
    }

    deinit { td_core_destroy(raw) }

    public var capacityFrames: Int64 { td_core_capacity(raw) }

    // MARK: Configuration

    public var delaySeconds: Double {
        get { Double(td_core_delay_frames(raw)) / sampleRate }
        set { td_core_set_delay_frames(raw, Int64((newValue * sampleRate).rounded())) }
    }

    public func setMode(_ mode: CensorMode) {
        td_core_set_mode(raw, mode == .beep ? TD_MODE_BEEP : TD_MODE_SILENCE)
    }

    public func setBeep(frequency: Double, level: Double) {
        td_core_set_beep(raw, Float(frequency), Float(level))
    }

    public func setCensoringEnabled(_ enabled: Bool) {
        td_core_set_censoring_enabled(raw, enabled)
    }

    /// Linear gain on everything ToneDown plays (ramped), for output devices
    /// without a volume control of their own.
    public func setOutputGain(_ gain: Float) {
        td_core_set_output_gain(raw, gain)
    }

    // MARK: Real-time entry points

    @inline(__always)
    func write(_ list: UnsafePointer<AudioBufferList>, firstBuffer: UInt32) {
        td_core_write(raw, list, firstBuffer)
    }

    @inline(__always)
    func render(_ list: UnsafeMutablePointer<AudioBufferList>) {
        td_core_render(raw, list)
    }

    /// Renders, and mixes buffer `directBuffer` of `input` in without delay.
    @inline(__always)
    func render(_ list: UnsafeMutablePointer<AudioBufferList>, mixing input: UnsafePointer<AudioBufferList>,
                directBuffer: UInt32) {
        td_core_render_mixing(raw, list, input, directBuffer)
    }

    public func writeInterleaved(_ samples: UnsafePointer<Float>, frames: Int, channels: Int) {
        td_core_write_interleaved(raw, samples, UInt32(frames), UInt32(channels))
    }

    public func renderInterleaved(_ samples: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        td_core_render_interleaved(raw, samples, UInt32(frames), UInt32(channels))
    }

    // MARK: Analysis

    public var writePosition: Int64 { td_core_write_position(raw) }
    public var playPosition: Int64 { td_core_play_position(raw) }

    /// Mono downmix of frames starting at `start`. Returns the number of frames
    /// copied, or nil if those frames were already overwritten.
    public func readMono(from start: Int64, into buffer: UnsafeMutablePointer<Float>, count: Int) -> Int? {
        let n = td_core_read_mono(raw, start, buffer, Int64(count))
        return n < 0 ? nil : Int(n)
    }

    /// Flags a frame range for censoring and returns how many of those frames
    /// had already been played.
    @discardableResult
    public func mark(_ range: Range<Int64>) -> Int64 {
        td_core_mark(raw, range.lowerBound, range.upperBound)
    }

    /// Clears censoring for the not-yet-played part of a frame range.
    public func unmark(_ range: Range<Int64>) {
        td_core_unmark(raw, range.lowerBound, range.upperBound)
    }

    /// Drops the captured sound that hasn't played yet; output is silent for
    /// up to one delay. See `td_core_flush`.
    public func flush() {
        td_core_flush(raw)
    }

    // MARK: Meters

    public func takeInputPeak() -> Float { td_core_take_input_peak(raw) }
    public func takeOutputPeak() -> Float { td_core_take_output_peak(raw) }
    public var resyncCount: UInt64 { td_core_resync_count(raw) }
    public var censoredSeconds: Double { Double(td_core_censored_frames(raw)) / sampleRate }
}
