import Foundation

// Demuxers turn the bytes a web player appends to a MediaSource SourceBuffer
// back into codec packets with presentation times. They are streaming parsers:
// appends can split boxes and elements anywhere, and a new init segment can
// arrive at any point (bitrate or codec switches).

/// Codec and timing parameters of an audio track, read from an init segment.
public struct AudioTrackConfig: Sendable, Equatable {
    public enum Codec: Sendable, Equatable {
        /// MPEG-4 audio with its object type: 2 is AAC-LC, 5 HE-AAC, 29 HE-AAC v2, 42 xHE-AAC (USAC).
        case aac(objectType: Int)
        case opus
        case unsupported(String)
    }

    public var codec: Codec
    public var sampleRate: Double
    public var channels: Int
    /// Decoder configuration. For AAC the MPEG-4 AudioSpecificConfig, for Opus the OpusHead.
    public var decoderConfig: Data
    /// Seconds the container shifts presentation earlier (an MP4 edit list's media time).
    public var timeShift: Double
    /// Whether the samples are encrypted (then ToneDown can't read them).
    public var encrypted: Bool

    public init(codec: Codec, sampleRate: Double, channels: Int, decoderConfig: Data,
                timeShift: Double = 0, encrypted: Bool = false) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.decoderConfig = decoderConfig
        self.timeShift = timeShift
        self.encrypted = encrypted
    }

    public var summary: String {
        let name: String
        switch codec {
        case .aac(let type): name = type == 42 ? "xHE-AAC" : type == 5 || type == 29 ? "HE-AAC" : "AAC"
        case .opus: name = "Opus"
        case .unsupported(let id): name = id
        }
        return "\(name) \(Int(sampleRate)) Hz \(channels) ch\(encrypted ? " encrypted" : "")"
    }
}

/// One compressed audio packet (an access unit) and when it plays.
public struct EncodedPacket: Sendable {
    public var data: Data
    /// Presentation time in the track's own timeline, in seconds, before the
    /// SourceBuffer's timestampOffset.
    public var time: Double
    /// Duration in seconds when the container gives it, else 0.
    public var duration: Double

    public init(data: Data, time: Double, duration: Double) {
        self.data = data
        self.time = time
        self.duration = duration
    }
}

public enum DemuxEvent: Sendable {
    /// A new init segment: decoders must be rebuilt.
    case config(AudioTrackConfig)
    case packets([EncodedPacket])
}

public struct DemuxError: Error, CustomStringConvertible {
    public var description: String
    init(_ description: String) { self.description = description }
}

public protocol MediaDemuxer: AnyObject {
    /// Feeds the next bytes of the byte stream, in any chunking. Returns what became available.
    func append(_ bytes: [UInt8]) throws -> [DemuxEvent]
    /// Drops buffered partial data, like `SourceBuffer.abort()`. The last init segment stays.
    func reset()
}

public enum Demuxers {
    /// A demuxer for a SourceBuffer MIME type such as `audio/webm; codecs="opus"`
    /// or `audio/mp4; codecs="mp4a.40.2"`, or nil when the container isn't supported.
    public static func make(mimeType: String) -> MediaDemuxer? {
        let lower = mimeType.lowercased()
        if lower.contains("webm") || lower.contains("matroska") { return WebMDemuxer() }
        if lower.contains("mp4") || lower.contains("m4a") { return MP4Demuxer() }
        return nil
    }
}

// MARK: - Byte helpers

extension Array where Element == UInt8 {
    @inline(__always) func be16(_ o: Int) -> UInt16 { UInt16(self[o]) << 8 | UInt16(self[o + 1]) }
    @inline(__always) func be24(_ o: Int) -> UInt32 { UInt32(self[o]) << 16 | UInt32(self[o + 1]) << 8 | UInt32(self[o + 2]) }
    @inline(__always) func be32(_ o: Int) -> UInt32 {
        UInt32(self[o]) << 24 | UInt32(self[o + 1]) << 16 | UInt32(self[o + 2]) << 8 | UInt32(self[o + 3])
    }
    @inline(__always) func be64(_ o: Int) -> UInt64 { UInt64(be32(o)) << 32 | UInt64(be32(o + 4)) }
    func fourCC(_ o: Int) -> String {
        String(decoding: self[o..<(o + 4)], as: UTF8.self)
    }
}
