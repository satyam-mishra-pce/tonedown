import AVFoundation
import CoreMedia
import Foundation

/// Reads the sound of a local video or audio file as 16 kHz mono, the form
/// the recognizer and the waveform lock work in.
public final class MediaFileAudio: LookaheadAudioSource, @unchecked Sendable {
    public enum Failure: LocalizedError {
        case noAudio
        case unreadable(String)

        public var errorDescription: String? {
            switch self {
            case .noAudio: "The file has no sound track ToneDown can read."
            case .unreadable(let why): why
            }
        }
    }

    public let url: URL
    public let duration: Double
    private let asset: AVURLAsset
    private let track: AVAssetTrack

    public static let sampleRate = PCMTimeline.rate

    private static var outputSettings: [String: Any] { [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ] }

    /// Opens the file and picks its sound track: the first one the file marks as enabled.
    public init(url: URL) async throws {
        self.url = url
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks: [AVAssetTrack]
        do {
            tracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            throw Failure.unreadable(error.localizedDescription)
        }
        var chosen: AVAssetTrack?
        for candidate in tracks {
            if (try? await candidate.load(.isEnabled)) == true, (try? await candidate.load(.isDecodable)) != false {
                chosen = candidate
                break
            }
        }
        guard let track = chosen ?? tracks.first else { throw Failure.noAudio }
        let range = try await track.load(.timeRange)
        guard range.duration.seconds.isFinite, range.duration.seconds > 0.2 else { throw Failure.noAudio }
        self.asset = asset
        self.track = track
        duration = range.duration.seconds
    }

    /// Decodes `range` (seconds) and returns its samples. Sound outside the
    /// file comes back as silence, so the result is always the length asked for.
    public func samples(_ range: Range<Double>) async -> [Float]? {
        let count = Int(((range.upperBound - range.lowerBound) * Self.sampleRate).rounded())
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        do {
            try read(range) { start, chunk in
                let base = Int(((start - range.lowerBound) * Self.sampleRate).rounded())
                for (i, sample) in chunk.enumerated() where base + i >= 0 && base + i < count { output[base + i] = sample }
                return true
            }
        } catch {
            return nil
        }
        return output
    }

    /// Decodes the whole track in order. `chunk` gets consecutive stretches
    /// with their start time and returns false to stop early.
    public func decodeAll(_ chunk: (_ start: Double, _ samples: UnsafeBufferPointer<Float>) -> Bool) throws {
        try read(0..<duration, chunk)
    }

    private func read(_ range: Range<Double>, _ chunk: (_ start: Double, _ samples: UnsafeBufferPointer<Float>) -> Bool) throws {
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw Failure.unreadable(error.localizedDescription) }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: Self.outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.unreadable("The sound track can't be decoded.") }
        reader.add(output)
        let start = max(0, range.lowerBound)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                       duration: CMTime(seconds: max(0.01, range.upperBound - start), preferredTimescale: 48_000))
        guard reader.startReading() else {
            throw Failure.unreadable(reader.error?.localizedDescription ?? "The file can't be read.")
        }
        defer { reader.cancelReading() }
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let time = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            guard time.isFinite else { continue }   // a buffer with no usable timestamp can't be placed
            var length = 0, contiguous = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguous, totalLengthOut: &length,
                                              dataPointerOut: &pointer) == kCMBlockBufferNoErr, let pointer else { continue }
            let frames = length / MemoryLayout<Float>.size
            let keepGoing: Bool
            if contiguous == length {
                keepGoing = pointer.withMemoryRebound(to: Float.self, capacity: frames) {
                    chunk(time, UnsafeBufferPointer(start: $0, count: frames))
                }
            } else {
                // The buffer is in pieces: copy it out first.
                var copy = [Float](repeating: 0, count: frames)
                let status = copy.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: frames * MemoryLayout<Float>.size,
                                               destination: $0.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { continue }
                keepGoing = copy.withUnsafeBufferPointer { chunk(time, $0) }
            }
            if !keepGoing { return }
        }
        if reader.status == .failed {
            throw Failure.unreadable(reader.error?.localizedDescription ?? "The file can't be read.")
        }
    }
}
