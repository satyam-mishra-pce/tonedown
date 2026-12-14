import Foundation

/// Decoded audio placed on a media timeline: mono Float32 at 16 kHz.
public struct PCMChunk: Sendable {
    /// Media time of the first sample, in seconds.
    public var start: Double
    public var samples: [Float]

    public var end: Double { start + Double(samples.count) / PacketDecoder.outputRate }
}

/// One audio SourceBuffer: demuxes what the player appends, decodes it, and
/// places the PCM on the media timeline the video element plays.
public final class AudioTrackPipeline {
    public let mimeType: String
    public private(set) var config: AudioTrackConfig?
    /// Why this track can't be read, if it can't.
    public private(set) var failure: String?

    private let demuxer: MediaDemuxer?
    private var decoder: PacketDecoder?
    /// Media time the next decoded sample belongs to, while a run is open.
    private var runTime: Double?
    /// Presentation time the next packet should have if the run continues.
    private var expectedPacketTime: Double?
    /// Time of the previous packet, for containers that don't give durations.
    private var lastPacketTime: Double?
    /// Whether the decoder has accepted a packet since the last reset. Until it
    /// has, packets go in one at a time so a bad starting point can be skipped.
    private var synced = false
    /// Packets rejected since the decoder last accepted one.
    private var rejected = 0

    /// Gaps or overlaps larger than this start a new run.
    static let continuityTolerance = 0.05
    /// A track that rejects this many packets in a row is given up on.
    static let rejectLimit = 2_000

    public init(mimeType: String) {
        self.mimeType = mimeType
        demuxer = Demuxers.make(mimeType: mimeType)
        if demuxer == nil { failure = "Unsupported container \(mimeType)" }
    }

    /// Feeds bytes from one `appendBuffer` call. `timestampOffset` is the
    /// SourceBuffer's offset at the time of the call.
    public func append(_ bytes: [UInt8], timestampOffset: Double = 0) -> [PCMChunk] {
        guard failure == nil, let demuxer else { return [] }
        var chunks: [PCMChunk] = []
        do {
            for event in try demuxer.append(bytes) {
                switch event {
                case .config(let newConfig):
                    if newConfig != config || decoder == nil {
                        config = newConfig
                        decoder = try PacketDecoder(config: newConfig)
                    }
                    endRun()
                case .packets(let packets):
                    chunks += try decode(packets, offset: timestampOffset)
                }
            }
        } catch {
            failure = String(describing: error)
            decoder = nil
        }
        return chunks
    }

    /// `SourceBuffer.abort()`: the next append starts fresh.
    public func abort() {
        demuxer?.reset()
        endRun()
    }

    private func endRun() {
        decoder?.reset()
        runTime = nil
        expectedPacketTime = nil
        lastPacketTime = nil
        synced = false
    }

    private func decode(_ packets: [EncodedPacket], offset: Double) throws -> [PCMChunk] {
        guard let decoder else { return [] }
        var chunks: [PCMChunk] = []
        var batch: [EncodedPacket] = []

        func emit(_ samples: [Float]) {
            guard !samples.isEmpty, let start = runTime else { return }
            chunks.append(PCMChunk(start: start, samples: samples))
            runTime = start + Double(samples.count) / PacketDecoder.outputRate
        }
        func restart() {
            decoder.reset()
            runTime = nil
            synced = false
        }
        func flushBatch() {
            guard !batch.isEmpty else { return }
            do {
                emit(try decoder.decode(batch))
            } catch {
                // Rare mid-run corruption: drop the batch and resynchronise.
                restart()
            }
            batch.removeAll()
        }

        for packet in packets {
            let time = packet.time + offset
            guard time.isFinite else { continue }
            let continues: Bool
            if packet.duration > 0 {
                continues = expectedPacketTime.map { abs(time - $0) <= Self.continuityTolerance } ?? false
                // Durations are exact; container timestamps may be rounded.
                expectedPacketTime = (continues ? expectedPacketTime! : time) + packet.duration
            } else {
                // No duration (e.g. AAC in WebM): a run continues while packets
                // follow each other closely.
                continues = lastPacketTime.map { time - $0 >= -Self.continuityTolerance && time - $0 <= 0.3 } ?? false
                expectedPacketTime = nil
            }
            lastPacketTime = time
            if !continues {
                flushBatch()
                restart()
            }
            if synced {
                batch.append(packet)
                continue
            }
            // A run must start on a packet the decoder can start from (xHE-AAC
            // needs an independent frame). Try them one at a time.
            if runTime == nil { runTime = time }
            do {
                emit(try decoder.decode([packet]))
                synced = true
                rejected = 0
            } catch {
                restart()
                rejected += 1
                if rejected >= Self.rejectLimit {
                    throw DemuxError("The decoder rejected \(rejected) packets in a row")
                }
            }
        }
        flushBatch()
        return chunks
    }
}
