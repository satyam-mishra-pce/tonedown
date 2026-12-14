import Foundation

/// Fragmented MP4 (ISO BMFF, CMAF) audio demuxer for MSE byte streams: an init
/// segment (`ftyp` + `moov`) followed by `moof` + `mdat` fragments. YouTube's
/// AAC and Netflix's xHE-AAC audio both arrive this way.
final class MP4Demuxer: MediaDemuxer {
    private struct Track {
        var id: UInt32
        var timescale: Double
        var defaultDuration: UInt32
        var defaultSize: UInt32
        /// Edit-list media time, in track timescale units, presented at time zero.
        var editShift: Int64
        var config: AudioTrackConfig
    }

    private struct Sample {
        var offset: Int64   // absolute position in the byte stream
        var size: Int
        var time: Int64     // decode time + composition offset, track timescale
        var duration: UInt32
    }

    private var buffer: [UInt8] = []
    /// Absolute byte-stream offset of `buffer[0]`.
    private var consumed: Int64 = 0
    private var track: Track?
    private var trackDefaults: [UInt32: (duration: UInt32, size: UInt32)] = [:]
    /// Samples described by a `moof`, waiting for the `mdat` that holds them.
    private var pending: [Sample] = []
    private var nextDecodeTime: Int64 = 0

    func reset() {
        consumed += Int64(buffer.count)
        buffer.removeAll(keepingCapacity: true)
        pending.removeAll()
    }

    func append(_ bytes: [UInt8]) throws -> [DemuxEvent] {
        buffer.append(contentsOf: bytes)
        var events: [DemuxEvent] = []
        var packets: [EncodedPacket] = []
        while buffer.count >= 8 {
            var size = Int(buffer.be32(0))
            let type = buffer.fourCC(4)
            var header = 8
            if size == 1 {
                guard buffer.count >= 16 else { break }
                size = Int(clamping: buffer.be64(8))
                header = 16
            } else if size == 0 {
                throw DemuxError("MP4 box '\(type)' runs to the end of the stream")
            }
            guard size >= header, size < 512 << 20 else { throw DemuxError("Bad MP4 box '\(type)' of \(size) bytes") }
            guard buffer.count >= size else { break }

            switch type {
            case "moov":
                if let config = try parseMoov(header..<size) {
                    if !packets.isEmpty { events.append(.packets(packets)); packets.removeAll() }
                    events.append(.config(config))
                }
            case "moof":
                try parseMoof(header..<size, moofStart: consumed)
            case "mdat":
                packets += extract(payload: (consumed + Int64(header))..<(consumed + Int64(size)), bodyStart: header)
            default:
                break   // ftyp, styp, sidx, emsg, prft, free, skip
            }
            buffer.removeFirst(size)
            consumed += Int64(size)
        }
        if !packets.isEmpty { events.append(.packets(packets)) }
        return events
    }

    // MARK: Boxes

    private struct Box {
        var type: String
        var start: Int
        var body: Range<Int>
    }

    private func boxes(in range: Range<Int>) -> [Box] {
        var out: [Box] = []
        var o = range.lowerBound
        while o + 8 <= range.upperBound {
            var size = Int(buffer.be32(o))
            var header = 8
            if size == 1 {
                guard o + 16 <= range.upperBound else { break }
                size = Int(clamping: buffer.be64(o + 8))
                header = 16
            } else if size == 0 {
                size = range.upperBound - o
            }
            guard size >= header, o + size <= range.upperBound else { break }
            out.append(Box(type: buffer.fourCC(o + 4), start: o, body: (o + header)..<(o + size)))
            o += size
        }
        return out
    }

    private func child(_ type: String, in range: Range<Int>) -> Box? {
        boxes(in: range).first { $0.type == type }
    }

    // MARK: Init segment

    private func parseMoov(_ range: Range<Int>) throws -> AudioTrackConfig? {
        for box in boxes(in: range) where box.type == "mvex" {
            for trex in boxes(in: box.body) where trex.type == "trex" && trex.body.count >= 24 {
                let b = trex.body.lowerBound
                trackDefaults[buffer.be32(b + 4)] = (buffer.be32(b + 12), buffer.be32(b + 16))
            }
        }
        for trak in boxes(in: range) where trak.type == "trak" {
            guard let parsed = parseTrak(trak.body) else { continue }
            var parsedTrack = parsed
            if let defaults = trackDefaults[parsed.id] {
                parsedTrack.defaultDuration = defaults.duration
                parsedTrack.defaultSize = defaults.size
            }
            track = parsedTrack
            pending.removeAll()
            return parsedTrack.config
        }
        return nil
    }

    private func parseTrak(_ range: Range<Int>) -> Track? {
        guard let tkhd = child("tkhd", in: range), let mdia = child("mdia", in: range),
              let mdhd = child("mdhd", in: mdia.body), let hdlr = child("hdlr", in: mdia.body),
              hdlr.body.count >= 12, buffer.fourCC(hdlr.body.lowerBound + 8) == "soun",
              let minf = child("minf", in: mdia.body), let stbl = child("stbl", in: minf.body),
              let stsd = child("stsd", in: stbl.body), stsd.body.count >= 8
        else { return nil }

        let t = tkhd.body.lowerBound
        let m = mdhd.body.lowerBound
        guard tkhd.body.count >= (buffer[t] == 1 ? 24 : 16), mdhd.body.count >= (buffer[m] == 1 ? 24 : 16) else { return nil }
        let id = buffer[t] == 1 ? buffer.be32(t + 20) : buffer.be32(t + 12)
        let timescale = Double(buffer[m] == 1 ? buffer.be32(m + 20) : buffer.be32(m + 12))
        guard timescale > 0 else { return nil }

        var editShift: Int64 = 0
        if let edts = child("edts", in: range), let elst = child("elst", in: edts.body), elst.body.count >= 8 {
            let e = elst.body.lowerBound
            let version = buffer[e]
            let count = Int(buffer.be32(e + 4))
            var o = e + 8
            for _ in 0..<count {
                let mediaTime: Int64
                if version == 1 {
                    guard o + 20 <= elst.body.upperBound else { break }
                    mediaTime = Int64(bitPattern: buffer.be64(o + 8))
                    o += 20
                } else {
                    guard o + 12 <= elst.body.upperBound else { break }
                    mediaTime = Int64(Int32(bitPattern: buffer.be32(o + 4)))
                    o += 12
                }
                if mediaTime >= 0 { editShift = mediaTime; break }   // skip empty edits
            }
        }

        guard let entry = boxes(in: (stsd.body.lowerBound + 8)..<stsd.body.upperBound).first,
              entry.body.count >= 28 else { return nil }
        let s = entry.body.lowerBound
        let channels = Int(buffer.be16(s + 16))
        let entryRate = Double(buffer.be32(s + 24) >> 16)
        // QuickTime-style sound descriptions (version 1 and 2) carry extra fields.
        let extra = switch buffer.be16(s + 8) { case 1: 16; case 2: 36; default: 0 }
        let children = boxes(in: min(s + 28 + extra, entry.body.upperBound)..<entry.body.upperBound)
        var format = entry.type
        var encrypted = false
        if format == "enca" || children.contains(where: { $0.type == "sinf" }) {
            encrypted = true
            if let sinf = children.first(where: { $0.type == "sinf" }),
               let frma = child("frma", in: sinf.body), frma.body.count >= 4 {
                format = buffer.fourCC(frma.body.lowerBound)
            }
        }

        let rate = entryRate > 0 ? entryRate : timescale
        var config: AudioTrackConfig
        switch format {
        case "mp4a":
            guard let esds = children.first(where: { $0.type == "esds" }), esds.body.count > 4,
                  let asc = Self.audioSpecificConfig(fromESDS: Array(buffer[(esds.body.lowerBound + 4)..<esds.body.upperBound]))
            else { return nil }
            let info = Self.parseAudioSpecificConfig(asc)
            config = AudioTrackConfig(codec: .aac(objectType: info.objectType), sampleRate: info.sampleRate ?? rate,
                                      channels: info.channels ?? channels, decoderConfig: Data(asc))
        case "Opus":
            guard let dOps = children.first(where: { $0.type == "dOps" }), dOps.body.count >= 11 else { return nil }
            config = AudioTrackConfig(codec: .opus, sampleRate: 48_000, channels: channels,
                                      decoderConfig: Self.opusHead(fromDOps: Array(buffer[dOps.body])))
        default:
            config = AudioTrackConfig(codec: .unsupported(format), sampleRate: rate, channels: channels, decoderConfig: Data())
        }
        config.encrypted = encrypted
        config.timeShift = Double(editShift) / timescale
        return Track(id: id, timescale: timescale, defaultDuration: 0, defaultSize: 0, editShift: editShift, config: config)
    }

    // MARK: Fragments

    private func parseMoof(_ range: Range<Int>, moofStart: Int64) throws {
        guard let track else { return }
        var samples: [Sample] = []
        for traf in boxes(in: range) where traf.type == "traf" {
            guard let tfhd = child("tfhd", in: traf.body), tfhd.body.count >= 8 else { continue }
            let h = tfhd.body.lowerBound
            let flags = buffer.be24(h + 1)
            guard buffer.be32(h + 4) == track.id else { continue }
            let optional = (flags & 0x1 != 0 ? 8 : 0) + (flags & 0x2 != 0 ? 4 : 0) + (flags & 0x8 != 0 ? 4 : 0)
                + (flags & 0x10 != 0 ? 4 : 0) + (flags & 0x20 != 0 ? 4 : 0)
            guard tfhd.body.count >= 8 + optional else { throw DemuxError("Truncated MP4 tfhd") }
            // (In a fragment muxing several tracks, a later traf without a base
            // offset starts where the previous one's data ended. MSE audio
            // buffers carry one track, so the moof start is used.)
            var o = h + 8
            var base = moofStart
            if flags & 0x1 != 0 { base = Int64(bitPattern: buffer.be64(o)); o += 8 }
            if flags & 0x2 != 0 { o += 4 }
            var defaultDuration = track.defaultDuration
            var defaultSize = track.defaultSize
            if flags & 0x8 != 0 { defaultDuration = buffer.be32(o); o += 4 }
            if flags & 0x10 != 0 { defaultSize = buffer.be32(o); o += 4 }

            var decodeTime = nextDecodeTime
            if let tfdt = child("tfdt", in: traf.body), tfdt.body.count >= (buffer[tfdt.body.lowerBound] == 1 ? 12 : 8) {
                let d = tfdt.body.lowerBound
                decodeTime = buffer[d] == 1 ? Int64(bitPattern: buffer.be64(d + 4)) : Int64(buffer.be32(d + 4))
            }
            if child("senc", in: traf.body) != nil, !track.config.encrypted {
                self.track?.config.encrypted = true
            }

            var dataCursor = base
            for trun in boxes(in: traf.body) where trun.type == "trun" {
                let r = trun.body.lowerBound
                guard trun.body.count >= 8 else { continue }
                let version = buffer[r]
                let runFlags = buffer.be24(r + 1)
                let count = Int(buffer.be32(r + 4))
                guard trun.body.count >= 8 + (runFlags & 0x1 != 0 ? 4 : 0) + (runFlags & 0x4 != 0 ? 4 : 0) else {
                    throw DemuxError("Truncated MP4 trun")
                }
                var p = r + 8
                if runFlags & 0x1 != 0 { dataCursor = base + Int64(Int32(bitPattern: buffer.be32(p))); p += 4 }
                if runFlags & 0x4 != 0 { p += 4 }
                let perSample = (runFlags & 0x100 != 0 ? 4 : 0) + (runFlags & 0x200 != 0 ? 4 : 0)
                    + (runFlags & 0x400 != 0 ? 4 : 0) + (runFlags & 0x800 != 0 ? 4 : 0)
                guard count >= 0, p + count * perSample <= trun.body.upperBound else {
                    throw DemuxError("Truncated MP4 trun")
                }
                for _ in 0..<count {
                    var duration = defaultDuration, size = defaultSize
                    var compositionOffset: Int64 = 0
                    if runFlags & 0x100 != 0 { duration = buffer.be32(p); p += 4 }
                    if runFlags & 0x200 != 0 { size = buffer.be32(p); p += 4 }
                    if runFlags & 0x400 != 0 { p += 4 }
                    if runFlags & 0x800 != 0 {
                        let raw = buffer.be32(p)
                        compositionOffset = version == 0 ? Int64(raw) : Int64(Int32(bitPattern: raw))
                        p += 4
                    }
                    samples.append(Sample(offset: dataCursor, size: Int(size), time: decodeTime + compositionOffset,
                                          duration: duration))
                    dataCursor += Int64(size)
                    decodeTime += Int64(duration)
                }
            }
            nextDecodeTime = decodeTime
        }
        pending += samples
    }

    private func extract(payload: Range<Int64>, bodyStart: Int) -> [EncodedPacket] {
        guard let track, !pending.isEmpty else { return [] }
        var packets: [EncodedPacket] = []
        var leftover: [Sample] = []
        for sample in pending {
            let end = sample.offset + Int64(sample.size)
            guard sample.offset >= payload.lowerBound, end <= payload.upperBound else {
                // Belongs to a later mdat (rare), or describes bytes we never saw.
                if sample.offset >= payload.upperBound { leftover.append(sample) }
                continue
            }
            let lo = bodyStart + Int(sample.offset - payload.lowerBound)
            packets.append(EncodedPacket(data: Data(buffer[lo..<(lo + sample.size)]),
                                         time: Double(sample.time - track.editShift) / track.timescale,
                                         duration: Double(sample.duration) / track.timescale))
        }
        pending = leftover
        return packets
    }

    // MARK: Codec configuration

    /// The DecoderSpecificInfo (AudioSpecificConfig) inside an `esds` ES_Descriptor.
    static func audioSpecificConfig(fromESDS d: [UInt8]) -> [UInt8]? {
        var o = 0
        func descriptor() -> (tag: UInt8, body: Range<Int>)? {
            guard o < d.count else { return nil }
            let tag = d[o]
            o += 1
            var length = 0
            for _ in 0..<4 {
                guard o < d.count else { return nil }
                let b = d[o]
                o += 1
                length = length << 7 | Int(b & 0x7f)
                if b & 0x80 == 0 { break }
            }
            guard o + length <= d.count else { return nil }
            return (tag, o..<(o + length))
        }
        guard let es = descriptor(), es.tag == 0x03 else { return nil }
        o = es.body.lowerBound + 2
        guard o < d.count else { return nil }
        let flags = d[o]
        o += 1
        if flags & 0x80 != 0 { o += 2 }
        if flags & 0x40 != 0, o < d.count { o += 1 + Int(d[o]) }
        if flags & 0x20 != 0 { o += 2 }
        guard let dcd = descriptor(), dcd.tag == 0x04 else { return nil }
        o = dcd.body.lowerBound + 13
        guard let dsi = descriptor(), dsi.tag == 0x05, !dsi.body.isEmpty else { return nil }
        return Array(d[dsi.body])
    }

    /// Object type, sample rate and channel count from an AudioSpecificConfig.
    static func parseAudioSpecificConfig(_ asc: [UInt8]) -> (objectType: Int, sampleRate: Double?, channels: Int?) {
        var bits = BitReader(asc)
        func objectType() -> Int {
            let t = bits.read(5)
            return t == 31 ? 32 + bits.read(6) : t
        }
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        func rate() -> Double? {
            let index = bits.read(4)
            if index == 15 { return Double(bits.read(24)) }
            return index < rates.count ? rates[index] : nil
        }
        var type = objectType()
        var sampleRate = rate()
        let channelConfig = bits.read(4)
        if type == 5 || type == 29 {
            // Explicit SBR signalling: the output runs at the extension rate.
            sampleRate = rate() ?? sampleRate
            _ = objectType()
            type = type == 29 ? 29 : 5
        }
        let channels: Int? = switch channelConfig {
        case 1...6: channelConfig
        case 7: 8
        default: nil
        }
        return (type, sampleRate, channels)
    }

    /// An Ogg-style OpusHead (what AudioToolbox and WebM use) from an MP4 `dOps` box body.
    static func opusHead(fromDOps d: [UInt8]) -> Data {
        var head = Array("OpusHead".utf8)
        head.append(1)                           // version
        head.append(d[1])                        // channels
        head.append(d[3]); head.append(d[2])     // pre-skip, little-endian
        head.append(d[7]); head.append(d[6]); head.append(d[5]); head.append(d[4])
        head.append(d[9]); head.append(d[8])     // output gain
        head.append(d[10])                       // mapping family
        if d.count > 11 { head.append(contentsOf: d[11...]) }
        return Data(head)
    }
}

struct BitReader {
    private let bytes: [UInt8]
    private var position = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }

    mutating func read(_ count: Int) -> Int {
        var value = 0
        for _ in 0..<count {
            let byte = position / 8
            let bit = byte < bytes.count ? Int(bytes[byte] >> (7 - UInt8(position % 8))) & 1 : 0
            value = value << 1 | bit
            position += 1
        }
        return value
    }
}
