import Accelerate
import Foundation

/// A compact description of how audio sounds over time, for finding where
/// live sound sits inside audio ToneDown has already read.
///
/// One vector every 10 ms from 16 kHz mono audio: the shape of the spectrum
/// in 19 bands with the level removed, plus how fast the level is rising or
/// falling. The level itself is kept beside each vector, so a match can lean
/// on the loud frames (speech) and ignore near-silence, where noise or another
/// app's sound would dominate. Volume changes don't affect a match.
public struct AudioFeatures: Sendable {
    public static let sampleRate = 16_000.0
    public static let hop = 160
    public static let frameLength = 512
    public static let bands = 19
    public static let dims = bands + 1
    public static let framesPerSecond = sampleRate / Double(hop)

    /// Frames quieter than this (mean square) are digital silence.
    static let silence: Float = 1e-11
    static let deltaWeight: Float = 1.5

    /// `dims` values per frame.
    public private(set) var values: [Float] = []
    /// Squared length of each frame's vector.
    public private(set) var energies: [Float] = []
    /// Mean square of each frame's samples.
    public private(set) var levels: [Float] = []
    public var count: Int { levels.count }

    public init() {}

    public mutating func reserve(frames: Int) {
        values.reserveCapacity(frames * Self.dims)
        energies.reserveCapacity(frames)
        levels.reserveCapacity(frames)
    }

    mutating func append(_ vector: UnsafeBufferPointer<Float>, level: Float) {
        values.append(contentsOf: vector)
        var sum: Float = 0
        vDSP_svesq(vector.baseAddress!, 1, &sum, vDSP_Length(Self.dims))
        energies.append(sum)
        levels.append(level)
    }

    /// Drops the oldest frames, keeping the last `keep`.
    mutating func trim(keeping keep: Int) {
        guard count > keep else { return }
        let drop = count - keep
        values.removeFirst(drop * Self.dims)
        energies.removeFirst(drop)
        levels.removeFirst(drop)
    }

    /// Appends another track's frames (decoding a file in pieces).
    public mutating func append(contentsOf other: AudioFeatures) {
        values.append(contentsOf: other.values)
        energies.append(contentsOf: other.energies)
        levels.append(contentsOf: other.levels)
    }

    /// The loudest frame in a range.
    func peakLevel(from start: Int, length: Int) -> Float {
        guard length > 0 else { return 0 }
        var peak: Float = 0
        levels.withUnsafeBufferPointer { vDSP_maxv($0.baseAddress! + start, 1, &peak, vDSP_Length(length)) }
        return peak
    }
}

/// A stretch of live frames prepared for matching: each frame scaled by how
/// loud it is next to the loudest frame of the stretch.
struct FeatureQuery {
    /// Weight squared times the frame's vector, `dims` values per frame.
    var weighted: [Float]
    /// Weight squared per frame.
    var weights: [Float]
    /// Length of the weighted query.
    var norm: Float
    var length: Int
    /// Frames loud enough to carry real information.
    var effectiveFrames: Int

    /// Frames this far below the stretch's loudest frame are ignored (35 dB).
    static let floor: Float = 3e-4
    static let power: Float = 0.35

    init?(_ live: AudioFeatures, from start: Int, length: Int) {
        guard start >= 0, length > 0, start + length <= live.count else { return nil }
        let peak = live.peakLevel(from: start, length: length)
        guard peak > AudioFeatures.silence else { return nil }
        let dims = AudioFeatures.dims
        var weighted = [Float](repeating: 0, count: length * dims)
        var weights = [Float](repeating: 0, count: length)
        var total: Float = 0
        var effective = 0
        live.values.withUnsafeBufferPointer { source in
            for i in 0..<length {
                let relative = live.levels[start + i] / peak
                guard relative >= Self.floor else { continue }
                let weight = pow(relative, Self.power)
                let squared = weight * weight
                weights[i] = squared
                if weight >= 0.35 { effective += 1 }
                var scale = squared
                vDSP_vsmul(source.baseAddress! + (start + i) * dims, 1, &scale, &weighted[i * dims], 1, vDSP_Length(dims))
                total += squared * live.energies[start + i]
            }
        }
        guard total > 1e-9 else { return nil }
        self.weighted = weighted
        self.weights = weights
        self.norm = total.squareRoot()
        self.length = length
        self.effectiveFrames = effective
    }

    /// How alike this stretch is to `reference` from frame `index`: 1 is identical.
    func score(_ reference: AudioFeatures, at index: Int) -> Float {
        guard index >= 0, index + length <= reference.count else { return -1 }
        var dot: Float = 0
        var other: Float = 0
        reference.values.withUnsafeBufferPointer { values in
            vDSP_dotpr(weighted, 1, values.baseAddress! + index * AudioFeatures.dims, 1, &dot,
                       vDSP_Length(length * AudioFeatures.dims))
        }
        reference.energies.withUnsafeBufferPointer { energies in
            vDSP_dotpr(weights, 1, energies.baseAddress! + index, 1, &other, vDSP_Length(length))
        }
        guard other > 1e-9 else { return 0 }
        return dot / (norm * other.squareRoot())
    }
}

/// Turns a stream of 16 kHz mono samples into feature frames.
public final class FeatureExtractor {
    private let setup: FFTSetup
    private let log2n = vDSP_Length(9)
    private var window = [Float](repeating: 0, count: AudioFeatures.frameLength)
    private var pending: [Float] = []
    private var real = [Float](repeating: 0, count: AudioFeatures.frameLength / 2)
    private var imag = [Float](repeating: 0, count: AudioFeatures.frameLength / 2)
    private var windowed = [Float](repeating: 0, count: AudioFeatures.frameLength)
    private var power = [Float](repeating: 0, count: AudioFeatures.frameLength / 2)
    private var vector = [Float](repeating: 0, count: AudioFeatures.dims)
    private let edges: [Int]
    private var lastLevel: Float?

    public init() {
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        vDSP_hann_window(&window, vDSP_Length(AudioFeatures.frameLength), Int32(vDSP_HANN_NORM))
        // Band edges spaced evenly in log frequency from 125 Hz to 6 kHz.
        let binWidth = AudioFeatures.sampleRate / Double(AudioFeatures.frameLength)
        var edges: [Int] = []
        for k in 0...AudioFeatures.bands {
            let frequency = 125.0 * pow(6000.0 / 125.0, Double(k) / Double(AudioFeatures.bands))
            var bin = Int((frequency / binWidth).rounded())
            if let last = edges.last, bin <= last { bin = last + 1 }
            edges.append(bin)
        }
        self.edges = edges
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Forgets buffered samples (the stream jumped).
    public func reset() {
        pending.removeAll(keepingCapacity: true)
        lastLevel = nil
    }

    /// Feeds samples and appends every frame they complete to `track`.
    /// Returns the number of frames appended.
    @discardableResult
    public func process(_ samples: UnsafeBufferPointer<Float>, into track: inout AudioFeatures) -> Int {
        pending.append(contentsOf: samples)
        var offset = 0
        var produced = 0
        while pending.count - offset >= AudioFeatures.frameLength {
            let level = pending.withUnsafeBufferPointer { frame($0.baseAddress! + offset) }
            vector.withUnsafeBufferPointer { track.append($0, level: level) }
            offset += AudioFeatures.hop
            produced += 1
        }
        if offset > 0 { pending.removeFirst(offset) }
        return produced
    }

    /// Fills `vector` for one frame and returns the frame's level.
    private func frame(_ samples: UnsafePointer<Float>) -> Float {
        let n = AudioFeatures.frameLength
        var level: Float = 0
        vDSP_measqv(samples, 1, &level, vDSP_Length(n))
        defer { lastLevel = level }
        guard level > AudioFeatures.silence else {
            for i in 0..<AudioFeatures.dims { vector[i] = 0 }
            return level
        }
        // How fast the level moves, measured against the louder of the two frames.
        let previous = lastLevel ?? level
        let floor = max(level, previous) * 1e-3
        let delta = max(-2, min(2, log(level + floor) - log(previous + floor)))

        windowed.withUnsafeMutableBufferPointer { buffer in
            vDSP_vmul(samples, 1, window, 1, buffer.baseAddress!, 1, vDSP_Length(n))
        }
        real.withUnsafeMutableBufferPointer { realPointer in
            imag.withUnsafeMutableBufferPointer { imagPointer in
                var split = DSPSplitComplex(realp: realPointer.baseAddress!, imagp: imagPointer.baseAddress!)
                windowed.withUnsafeBufferPointer { buffer in
                    buffer.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                power.withUnsafeMutableBufferPointer { bins in
                    vDSP_zvmags(&split, 1, bins.baseAddress!, 1, vDSP_Length(n / 2))
                }
            }
        }
        var mean: Float = 0
        power.withUnsafeBufferPointer { bins in
            for band in 0..<AudioFeatures.bands {
                var sum: Float = 0
                let lo = edges[band], hi = min(edges[band + 1], n / 2)
                if lo < hi { vDSP_sve(bins.baseAddress! + lo, 1, &sum, vDSP_Length(hi - lo)) }
                vector[band] = sum
                mean += sum
            }
        }
        mean /= Float(AudioFeatures.bands)
        // A floor relative to the frame's own level keeps the quietest bands
        // (codec noise, a different resampler) from dominating the shape.
        let relativeFloor = max(mean * 3e-3, 1e-24)
        var logMean: Float = 0
        for band in 0..<AudioFeatures.bands {
            vector[band] = log(vector[band] + relativeFloor)
            logMean += vector[band]
        }
        logMean /= Float(AudioFeatures.bands)
        for band in 0..<AudioFeatures.bands { vector[band] -= logMean }
        vector[AudioFeatures.bands] = delta * AudioFeatures.deltaWeight
        return level
    }

    /// Features for a whole clip of 16 kHz mono samples.
    public static func features(of samples: UnsafeBufferPointer<Float>) -> AudioFeatures {
        var track = AudioFeatures()
        track.reserve(frames: samples.count / AudioFeatures.hop + 1)
        let extractor = FeatureExtractor()
        extractor.process(samples, into: &track)
        return track
    }
}
