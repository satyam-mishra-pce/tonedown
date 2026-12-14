import Foundation

/// WebM (Matroska) audio demuxer for MSE byte streams: an init segment (EBML
/// header, Segment header, Info, Tracks) followed by Clusters, which can be
/// split across appends anywhere. YouTube's Opus audio arrives this way.
final class WebMDemuxer: MediaDemuxer {
    private enum ID {
        static let ebml: UInt32 = 0x1A45_DFA3
        static let segment: UInt32 = 0x1853_8067
        static let info: UInt32 = 0x1549_A966
        static let tracks: UInt32 = 0x1654_AE6B
        static let cluster: UInt32 = 0x1F43_B675
        static let timecode: UInt32 = 0xE7
        static let simpleBlock: UInt32 = 0xA3
        static let blockGroup: UInt32 = 0xA0
        static let block: UInt32 = 0xA1
        static let timecodeScale: UInt32 = 0x2A_D7B1
        static let trackEntry: UInt32 = 0xAE
        static let trackNumber: UInt32 = 0xD7
        static let trackType: UInt32 = 0x83
        static let codecID: UInt32 = 0x86
        static let codecPrivate: UInt32 = 0x63A2
        static let codecDelay: UInt32 = 0x56AA
        static let audio: UInt32 = 0xE1
        static let samplingFrequency: UInt32 = 0xB5
        static let channels: UInt32 = 0x9F
        static let contentEncodings: UInt32 = 0x6D80
        static let contentEncoding: UInt32 = 0x6240
        static let contentEncryption: UInt32 = 0x5035
        /// Elements that may appear directly inside a Cluster.
        static let clusterChildren: Set<UInt32> = [0xE7, 0x5854, 0xA7, 0xAB, 0xA3, 0xA0, 0xAF, 0xEC, 0xBF]
    }

    private var buffer: [UInt8] = []
    private var inSegment = false
    private var inCluster = false
    /// Bytes left in the current Cluster, or nil when its size is unknown.
    private var clusterRemaining: Int64?
    /// Bytes of a skipped element still to drop.
    private var skipRemaining: Int64 = 0
    private var timecodeScale = 1_000_000.0   // nanoseconds per tick
    private var clusterTime: Int64 = 0
    private var trackNumber: UInt64?
    private var config: AudioTrackConfig?

    func reset() {
        buffer.removeAll(keepingCapacity: true)
        skipRemaining = 0
        inCluster = false
        clusterRemaining = nil
    }

    func append(_ bytes: [UInt8]) throws -> [DemuxEvent] {
        buffer.append(contentsOf: bytes)
        var events: [DemuxEvent] = []
        var packets: [EncodedPacket] = []
        var cursor = 0

        func drop(_ count: Int) {
            cursor += count
            if inCluster, let remaining = clusterRemaining {
                clusterRemaining = remaining - Int64(count)
                if clusterRemaining! <= 0 { inCluster = false; clusterRemaining = nil }
            }
        }

        parsing: while true {
            if skipRemaining > 0 {
                let n = Int(min(skipRemaining, Int64(buffer.count - cursor)))
                drop(n)
                skipRemaining -= Int64(n)
                if skipRemaining > 0 { break parsing }
                continue
            }
            guard let (id, idLength) = try Self.readID(buffer, at: cursor),
                  let (size, sizeLength) = try Self.readSize(buffer, at: cursor + idLength) else { break parsing }
            let header = idLength + sizeLength

            if inCluster, clusterRemaining == nil, !ID.clusterChildren.contains(id) {
                inCluster = false   // an unknown-size Cluster ends where a non-child starts
            }

            switch id {
            case ID.ebml:
                guard let size else { throw DemuxError("WebM EBML header has unknown size") }
                guard cursor + header + Int(size) <= buffer.count else { break parsing }
                // A new init segment follows.
                inSegment = false
                inCluster = false
                drop(header + Int(size))
            case ID.segment:
                // The Segment's size describes a file, not an MSE byte stream: treat it as open-ended.
                inSegment = true
                inCluster = false
                drop(header)
            case ID.cluster:
                inCluster = false
                drop(header)
                inCluster = true
                clusterRemaining = size.map { Int64($0) }
                if clusterRemaining == 0 { inCluster = false; clusterRemaining = nil }
            case ID.info, ID.tracks, ID.timecode, ID.simpleBlock, ID.blockGroup:
                guard let size else { throw DemuxError("WebM element 0x\(String(id, radix: 16)) has unknown size") }
                guard size < 64 << 20 else { throw DemuxError("WebM element too large") }
                let end = cursor + header + Int(size)
                guard end <= buffer.count else { break parsing }
                let body = (cursor + header)..<end
                switch id {
                case ID.info: parseInfo(body)
                case ID.tracks:
                    if let parsed = parseTracks(body) {
                        if !packets.isEmpty { events.append(.packets(packets)); packets.removeAll() }
                        events.append(.config(parsed))
                    }
                case ID.timecode: clusterTime = Int64(Self.uint(buffer, body))
                case ID.simpleBlock: packets += parseBlock(body)
                default:
                    for child in Self.children(buffer, body) where child.id == ID.block { packets += parseBlock(child.body) }
                }
                drop(header + Int(size))
            default:
                guard let size else {
                    if !inSegment || inCluster { throw DemuxError("Unknown-size WebM element 0x\(String(id, radix: 16))") }
                    drop(header)   // an unknown-size level-1 master we don't need: step inside
                    continue
                }
                drop(header)
                skipRemaining = Int64(size)
            }
        }
        buffer.removeFirst(cursor)
        if !packets.isEmpty { events.append(.packets(packets)) }
        return events
    }

    // MARK: Elements

    private func parseInfo(_ range: Range<Int>) {
        for child in Self.children(buffer, range) where child.id == ID.timecodeScale {
            let scale = Self.uint(buffer, child.body)
            if scale > 0 { timecodeScale = Double(scale) }
        }
    }

    private func parseTracks(_ range: Range<Int>) -> AudioTrackConfig? {
        for entry in Self.children(buffer, range) where entry.id == ID.trackEntry {
            var number: UInt64 = 0, type: UInt64 = 0
            var codecID = "", codecPrivate = Data()
            var rate = 0.0, channels = 0
            var encrypted = false
            for field in Self.children(buffer, entry.body) {
                switch field.id {
                case ID.trackNumber: number = Self.uint(buffer, field.body)
                case ID.trackType: type = Self.uint(buffer, field.body)
                case ID.codecID: codecID = String(decoding: buffer[field.body], as: UTF8.self)
                case ID.codecPrivate: codecPrivate = Data(buffer[field.body])
                case ID.codecDelay: break
                case ID.audio:
                    for audio in Self.children(buffer, field.body) {
                        if audio.id == ID.samplingFrequency { rate = Self.float(buffer, audio.body) }
                        if audio.id == ID.channels { channels = Int(Self.uint(buffer, audio.body)) }
                    }
                case ID.contentEncodings:
                    for encoding in Self.children(buffer, field.body) where encoding.id == ID.contentEncoding {
                        if Self.children(buffer, encoding.body).contains(where: { $0.id == ID.contentEncryption }) {
                            encrypted = true
                        }
                    }
                default: break
                }
            }
            guard type == 2 else { continue }   // audio
            trackNumber = number
            var parsed: AudioTrackConfig
            switch codecID {
            case "A_OPUS":
                parsed = AudioTrackConfig(codec: .opus, sampleRate: 48_000, channels: max(channels, 1),
                                          decoderConfig: codecPrivate)
            case "A_AAC":
                let info = MP4Demuxer.parseAudioSpecificConfig(Array(codecPrivate))
                parsed = AudioTrackConfig(codec: .aac(objectType: info.objectType), sampleRate: info.sampleRate ?? rate,
                                          channels: info.channels ?? channels, decoderConfig: codecPrivate)
            default:
                parsed = AudioTrackConfig(codec: .unsupported(codecID), sampleRate: rate, channels: channels,
                                          decoderConfig: codecPrivate)
            }
            parsed.encrypted = encrypted
            config = parsed
            return parsed
        }
        return nil
    }

    private func parseBlock(_ range: Range<Int>) -> [EncodedPacket] {
        guard let trackNumber, let config, let (track, length) = Self.readVint(buffer, at: range.lowerBound),
              track == trackNumber else { return [] }
        var o = range.lowerBound + length
        guard o + 3 <= range.upperBound else { return [] }
        let relative = Int64(Int16(bitPattern: buffer.be16(o)))
        let flags = buffer[o + 2]
        o += 3
        let time = Double(clusterTime + relative) * timecodeScale / 1e9

        var frames: [Range<Int>] = []
        let lacing = (flags >> 1) & 3
        if lacing == 0 {
            frames = [o..<range.upperBound]
        } else {
            guard o < range.upperBound else { return [] }
            let count = Int(buffer[o]) + 1
            o += 1
            var sizes: [Int] = []
            switch lacing {
            case 1:   // Xiph
                for _ in 0..<(count - 1) {
                    var size = 0
                    while o < range.upperBound {
                        let b = Int(buffer[o]); o += 1
                        size += b
                        if b != 255 { break }
                    }
                    sizes.append(size)
                }
            case 3:   // EBML
                if count > 1 {
                    guard let (first, firstLength) = Self.readVint(buffer, at: o) else { return [] }
                    o += firstLength
                    sizes.append(Int(first))
                    for _ in 0..<(count - 2) {
                        guard let (raw, rawLength) = Self.readVint(buffer, at: o) else { return [] }
                        o += rawLength
                        let bias = (Int64(1) << (7 * Int64(rawLength) - 1)) - 1
                        sizes.append(sizes.last! + Int(Int64(raw) - bias))
                    }
                }
            default:  // fixed
                let each = (range.upperBound - o) / count
                sizes = Array(repeating: each, count: count - 1)
            }
            for size in sizes {
                guard size >= 0, o + size <= range.upperBound else { return [] }
                frames.append(o..<(o + size))
                o += size
            }
            frames.append(o..<range.upperBound)
        }

        var packets: [EncodedPacket] = []
        var t = time
        for frame in frames where !frame.isEmpty {
            let data = Data(buffer[frame])
            let duration = config.codec == .opus ? Self.opusDuration(data) : 0
            packets.append(EncodedPacket(data: data, time: t, duration: duration))
            t += duration
        }
        return packets
    }

    // MARK: EBML primitives

    /// An element ID, with its length marker kept (as Matroska IDs are written).
    /// Nil when more bytes are needed.
    static func readID(_ b: [UInt8], at o: Int) throws -> (UInt32, Int)? {
        guard o < b.count else { return nil }
        let first = b[o]
        let length = first.leadingZeroBitCount + 1
        guard length <= 4 else { throw DemuxError("Corrupt WebM element ID") }
        guard o + length <= b.count else { return nil }
        var value = UInt32(first)
        for i in 1..<length { value = value << 8 | UInt32(b[o + i]) }
        return (value, length)
    }

    /// A data size; a nil value means "unknown" (all ones). Nil when more bytes are needed.
    static func readSize(_ b: [UInt8], at o: Int) throws -> (UInt64?, Int)? {
        guard o < b.count else { return nil }
        guard b[o] != 0 else { throw DemuxError("Corrupt WebM element size") }
        guard let (value, length) = readVint(b, at: o) else { return nil }
        let allOnes = (UInt64(1) << (7 * UInt64(length))) - 1
        return (value == allOnes ? nil : value, length)
    }

    static func readVint(_ b: [UInt8], at o: Int) -> (UInt64, Int)? {
        guard o < b.count, b[o] != 0 else { return nil }
        let first = b[o]
        let length = first.leadingZeroBitCount + 1
        guard o + length <= b.count else { return nil }
        var value = UInt64(first & (0xFF >> length))
        for i in 1..<length { value = value << 8 | UInt64(b[o + i]) }
        return (value, length)
    }

    static func children(_ b: [UInt8], _ range: Range<Int>) -> [(id: UInt32, body: Range<Int>)] {
        var out: [(UInt32, Range<Int>)] = []
        var o = range.lowerBound
        while o < range.upperBound {
            guard let (id, idLength) = try? readID(b, at: o),
                  let (size, sizeLength) = try? readSize(b, at: o + idLength) else { break }
            let start = o + idLength + sizeLength
            let end = size.map { start + Int($0) } ?? range.upperBound
            guard end <= range.upperBound else { break }
            out.append((id, start..<end))
            o = end
        }
        return out
    }

    static func uint(_ b: [UInt8], _ range: Range<Int>) -> UInt64 {
        range.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64(b[$1]) }
    }

    static func float(_ b: [UInt8], _ range: Range<Int>) -> Double {
        switch range.count {
        case 4: Double(Float(bitPattern: UInt32(uint(b, range))))
        case 8: Double(bitPattern: uint(b, range))
        default: 0
        }
    }

    /// Duration of an Opus packet from its TOC byte (RFC 6716, section 3.1).
    static func opusDuration(_ packet: Data) -> Double {
        guard let toc = packet.first else { return 0 }
        let config = Int(toc >> 3)
        let frame: Double
        switch config {
        case 0...11: frame = [0.010, 0.020, 0.040, 0.060][config % 4]
        case 12...15: frame = [0.010, 0.020][config % 2]
        default: frame = [0.0025, 0.005, 0.010, 0.020][config % 4]
        }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default: count = packet.count > 1 ? Int(packet[packet.startIndex + 1] & 0x3F) : 0
        }
        return frame * Double(count)
    }
}
