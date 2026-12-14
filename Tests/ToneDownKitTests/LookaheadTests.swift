import Foundation
import Testing
@testable import ToneDownKit

@Suite struct IntervalSetTests {
    @Test func mergesOverlappingAndTouchingRanges() {
        var set = IntervalSet()
        set.insert(0..<1)
        set.insert(2..<3)
        set.insert(1..<2)
        #expect(set.ranges == [0..<3])
        set.insert(5..<6)
        set.insert(2.5..<5.5)
        #expect(set.ranges == [0..<6])
    }

    @Test func removesAndSubtracts() {
        var set = IntervalSet([0..<10])
        set.remove(2..<3)
        #expect(set.ranges == [0..<2, 3..<10])
        let rest = set.subtracting(IntervalSet([0..<1, 9..<20]))
        #expect(rest.ranges == [1..<2, 3..<9])
        #expect(rest.contains(1.5))
        #expect(!rest.contains(2.5))
    }
}

@Suite struct PCMTimelineTests {
    static func chunk(_ start: Double, seconds: Double, value: Float) -> PCMChunk {
        PCMChunk(start: start, samples: [Float](repeating: value, count: Int(seconds * 16_000)))
    }

    @Test func joinsContiguousChunksIntoOneRun() {
        var timeline = PCMTimeline()
        timeline.insert(Self.chunk(0, seconds: 1, value: 0.1))
        timeline.insert(Self.chunk(1, seconds: 1, value: 0.2))
        timeline.insert(Self.chunk(2.005, seconds: 1, value: 0.3))   // 5 ms gap: joined, filled with silence
        #expect(timeline.runs.count == 1)
        #expect(abs(timeline.runs[0].end - 3.005) < 1e-6)
        #expect(timeline.samples(0.5..<1.5)?.count == 16_000)
    }

    @Test func keepsAudioItAlreadyHas() {
        var timeline = PCMTimeline()
        timeline.insert(Self.chunk(0, seconds: 2, value: 0.1))
        timeline.insert(Self.chunk(1, seconds: 2, value: 0.9))   // overlaps [1, 2)
        #expect(timeline.runs.count == 1)
        #expect(timeline.samples(1.5..<1.6)?.allSatisfy { $0 == 0.1 } == true)
        #expect(timeline.samples(2.5..<2.6)?.allSatisfy { $0 == 0.9 } == true)
    }

    @Test func separateRunsAfterASeekAndEviction() {
        var timeline = PCMTimeline()
        timeline.insert(Self.chunk(0, seconds: 10, value: 0.1))
        timeline.insert(Self.chunk(100, seconds: 10, value: 0.2))
        #expect(timeline.coverage.ranges.count == 2)
        #expect(timeline.samples(9..<101) == nil, "a window can't span a gap")
        timeline.evict(outside: 5..<105)
        #expect(abs(timeline.runs[0].start - 5) < 1e-6)
        #expect(abs(timeline.runs[1].end - 105) < 1e-6)
    }
}

@Suite struct DemuxerTests {
    // MARK: MP4

    static func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = UInt32(8 + payload.count)
        return [UInt8(size >> 24), UInt8(size >> 16 & 255), UInt8(size >> 8 & 255), UInt8(size & 255)]
            + Array(type.utf8) + payload
    }

    static func u32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
    static func u16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 255)] }

    /// An init segment for one AAC-LC track (44.1 kHz stereo), timescale 44100.
    static func mp4Init() -> [UInt8] {
        let asc: [UInt8] = [0x12, 0x10]
        let esds = box("esds", [0, 0, 0, 0] + [0x03, 25, 0, 1, 0] + [0x04, 17, 0x40, 0x15] + [UInt8](repeating: 0, count: 11)
                       + [0x05, 2] + asc + [0x06, 1, 2])
        let mp4a = box("mp4a", [0, 0, 0, 0, 0, 0, 0, 1] + [UInt8](repeating: 0, count: 8) + u16(2) + u16(16) + [0, 0, 0, 0]
                       + u32(44_100 << 16) + esds)
        let stsd = box("stsd", [0, 0, 0, 0] + u32(1) + mp4a)
        let stbl = box("stbl", stsd)
        let minf = box("minf", stbl)
        let hdlr = box("hdlr", [0, 0, 0, 0] + u32(0) + Array("soun".utf8) + [UInt8](repeating: 0, count: 13))
        let mdhd = box("mdhd", [0, 0, 0, 0] + u32(0) + u32(0) + u32(44_100) + u32(0) + [0, 0, 0, 0])
        let mdia = box("mdia", mdhd + hdlr + minf)
        let tkhd = box("tkhd", [0, 0, 0, 7] + u32(0) + u32(0) + u32(1) + [UInt8](repeating: 0, count: 68))
        let trak = box("trak", tkhd + mdia)
        let trex = box("trex", [0, 0, 0, 0] + u32(1) + u32(1) + u32(1024) + u32(0) + u32(0))
        let moov = box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + box("mvex", trex) + trak)
        return box("ftyp", Array("iso6".utf8) + u32(0)) + moov
    }

    /// One fragment: `sizes.count` samples of 1024 frames from decode time `start`.
    static func mp4Fragment(start: UInt32, sizes: [Int]) -> [UInt8] {
        let tfhd = box("tfhd", [0, 0x02, 0, 0] + u32(1))                       // default-base-is-moof
        let tfdt = box("tfdt", [0, 0, 0, 0] + u32(start))
        func trun(dataOffset: UInt32) -> [UInt8] {
            box("trun", [0, 0, 0x02, 0x01] + u32(UInt32(sizes.count)) + u32(dataOffset) + sizes.flatMap { u32(UInt32($0)) })
        }
        let trafWithoutOffset = box("traf", tfhd + tfdt + trun(dataOffset: 0))
        let moofSize = 8 + box("mfhd", [0, 0, 0, 0] + u32(1)).count + trafWithoutOffset.count
        let traf = box("traf", tfhd + tfdt + trun(dataOffset: UInt32(moofSize + 8)))
        let moof = box("moof", box("mfhd", [0, 0, 0, 0] + u32(1)) + traf)
        let payload = sizes.enumerated().flatMap { index, size in [UInt8](repeating: UInt8(index + 1), count: size) }
        return moof + box("mdat", payload)
    }

    static func feed(_ demuxer: MediaDemuxer, _ bytes: [UInt8], chunk: Int) throws -> [DemuxEvent] {
        var events: [DemuxEvent] = []
        var offset = 0
        while offset < bytes.count {
            let end = min(bytes.count, offset + chunk)
            events += try demuxer.append(Array(bytes[offset..<end]))
            offset = end
        }
        return events
    }

    @Test(arguments: [1, 7, 100, 100_000])
    func mp4FragmentsSplitAnywhere(chunk: Int) throws {
        let stream = Self.mp4Init() + Self.mp4Fragment(start: 0, sizes: [10, 20, 30])
            + Self.mp4Fragment(start: 3 * 1024, sizes: [5, 6])
        let events = try Self.feed(MP4Demuxer(), stream, chunk: chunk)
        guard case .config(let config) = events.first else { Issue.record("no config first"); return }
        #expect(config.codec == .aac(objectType: 2))
        #expect(config.sampleRate == 44_100)
        #expect(config.channels == 2)
        let packets = events.flatMap { event -> [EncodedPacket] in if case .packets(let p) = event { p } else { [] } }
        #expect(packets.map(\.data.count) == [10, 20, 30, 5, 6])
        #expect(packets.map { $0.data.first } == [1, 2, 3, 1, 2])
        #expect(abs(packets[3].time - 3 * 1024 / 44_100) < 1e-9)
        #expect(abs(packets[1].duration - 1024 / 44_100) < 1e-9)
    }

    // MARK: WebM

    static func element(_ id: [UInt8], _ payload: [UInt8]) -> [UInt8] {
        // 8-byte size, the way muxers often write it.
        let n = UInt64(payload.count)
        var size: [UInt8] = [0x01]
        for shift in stride(from: 48, through: 0, by: -8) { size.append(UInt8(n >> UInt64(shift) & 255)) }
        return id + size + payload
    }

    static func webm(blocks: [(cluster: UInt16, relative: Int16, toc: UInt8)]) -> [UInt8] {
        let ebml = element([0x1A, 0x45, 0xDF, 0xA3], element([0x42, 0x82], Array("webm".utf8)))
        let info = element([0x15, 0x49, 0xA9, 0x66], element([0x2A, 0xD7, 0xB1], [0x0F, 0x42, 0x40]))
        let opusHead: [UInt8] = Array("OpusHead".utf8) + [1, 2, 0x38, 0x01, 0x80, 0xBB, 0, 0, 0, 0, 0]
        let entry = element([0xAE], element([0xD7], [1]) + element([0x83], [2]) + element([0x86], Array("A_OPUS".utf8))
                            + element([0x63, 0xA2], opusHead) + element([0xE1], element([0x9F], [2])))
        let tracks = element([0x16, 0x54, 0xAE, 0x6B], entry)
        var clusters: [UInt8] = []
        var byCluster: [UInt16: [(Int16, UInt8)]] = [:]
        for block in blocks { byCluster[block.cluster, default: []].append((block.relative, block.toc)) }
        for timecode in byCluster.keys.sorted() {
            var body = element([0xE7], [UInt8(timecode >> 8), UInt8(timecode & 255)])
            for (relative, toc) in byCluster[timecode]! {
                let r = UInt16(bitPattern: relative)
                body += element([0xA3], [0x81, UInt8(r >> 8), UInt8(r & 255), 0x80, toc, 0xAA, 0xBB])
            }
            clusters += element([0x1F, 0x43, 0xB6, 0x75], body)
        }
        // Segment with unknown size, as live and MSE streams use.
        return ebml + [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + info + tracks + clusters
    }

    @Test(arguments: [1, 5, 64, 100_000])
    func webmClustersSplitAnywhere(chunk: Int) throws {
        // TOC 0xFC: CELT, 20 ms, stereo, one frame.
        let stream = Self.webm(blocks: [(1000, 0, 0xFC), (1000, 20, 0xFC), (2000, 0, 0xFC)])
        let events = try Self.feed(WebMDemuxer(), stream, chunk: chunk)
        guard case .config(let config) = events.first else { Issue.record("no config first"); return }
        #expect(config.codec == .opus)
        #expect(config.channels == 2)
        let packets = events.flatMap { event -> [EncodedPacket] in if case .packets(let p) = event { p } else { [] } }
        #expect(packets.map(\.time) == [1.0, 1.02, 2.0])
        #expect(packets.allSatisfy { abs($0.duration - 0.02) < 1e-9 })
        #expect(packets.allSatisfy { $0.data == Data([0xFC, 0xAA, 0xBB]) })
    }

    @Test func opusDurationsFromTheTOC() {
        #expect(abs(WebMDemuxer.opusDuration(Data([0xFC])) - 0.02) < 1e-9)        // config 31: CELT 20 ms, one frame
        #expect(abs(WebMDemuxer.opusDuration(Data([0x19, 0])) - 0.12) < 1e-9)     // config 3: SILK 60 ms, two frames
        #expect(abs(WebMDemuxer.opusDuration(Data([0xFB, 0x03])) - 0.06) < 1e-9)  // config 31, code 3, three frames
        #expect(abs(WebMDemuxer.opusDuration(Data([0xF3, 0x03])) - 0.03) < 1e-9)  // config 30: CELT 10 ms, three frames
    }
}

@Suite struct LookaheadSchedulingTests {
    static func session(audio: Range<Double>, playhead: Double) -> Session {
        let session = Session(key: LookaheadKey(connection: 1, media: "m"), sink: { _ in })
        session.timeline.insert(PCMChunk(start: audio.lowerBound,
                                         samples: [Float](repeating: 0.1, count: Int((audio.upperBound - audio.lowerBound) * 16_000))))
        session.playhead = Playhead(time: playhead, rate: 1, paused: false, at: .now)
        return session
    }

    @Test func startsAtThePlayheadWithASmallWindow() throws {
        let session = Self.session(audio: 0..<60, playhead: 30)
        let job = try #require(session.nextJob(now: session.playhead.at))
        #expect(abs(job.core.lowerBound - 29.5) < 1e-6, "just behind the playhead")
        #expect(job.core.upperBound - job.core.lowerBound <= LookaheadService.urgentCore + 1e-6)
        #expect(job.window.lowerBound < job.core.lowerBound, "with context on the left")
        #expect(job.pass == 1)
    }

    @Test func waitsForMoreAudioBeforeBulkWindows() throws {
        // Far ahead of the playhead, a short stretch at the end of the audio waits for more.
        let session = Self.session(audio: 0..<30, playhead: 0)
        session.scanned.insert(0..<24)
        #expect(session.nextJob(now: session.playhead.at)?.pass != 1)
    }

    @Test func secondPassFollowsTheFirst() throws {
        let session = Self.session(audio: 0..<120, playhead: 0)
        session.scanned.insert(0..<100)
        let job = try #require(session.nextJob(now: session.playhead.at))
        #expect(job.pass == 1, "first pass still has audio to decide")
        session.scanned.insert(100..<120)
        session.duration = 120
        let second = try #require(session.nextJob(now: session.playhead.at))
        #expect(second.pass == 2)
        #expect(second.core.upperBound - second.core.lowerBound <= LookaheadService.secondPassCore + 1e-6)
    }

    @Test func marksFromBothPassesMerge() {
        let session = Self.session(audio: 0..<10, playhead: 0)
        session.apply(words: [TimedWord(text: "well", start: 1, end: 1.3), TimedWord(text: "shit", start: 1.4, end: 1.7)],
                      core: 0..<10, pass: 1)
        session.apply(words: [TimedWord(text: "shit", start: 1.42, end: 1.72), TimedWord(text: "fuck", start: 5, end: 5.3)],
                      core: 0..<10, pass: 2)
        session.rebuildMarks(filter: ProfanityFilter(), configuration: DetectorConfiguration())
        #expect(session.marks.count == 2)
        #expect(session.marks[0].start < 1.4 && session.marks[0].end > 1.72)
        #expect(session.marks[1].masked == "f***")
    }
}

@Suite struct BypassPolicyTests {
    static let chrome = BrowserBridge.Browser(pid: 4242, bundleID: "com.google.Chrome", name: "Google Chrome")
    let now = Date(timeIntervalSince1970: 1_000_000)

    func coverage(_ browser: BrowserBridge.Browser?, covered: Int, uncovered: Int, coveredAgo: TimeInterval? = nil) -> BrowserCoverage {
        var report = BrowserCoverage(browser: browser)
        report.covered = covered
        report.uncovered = uncovered
        if covered > 0 { report.lastCovered = now } else if let ago = coveredAgo { report.lastCovered = now.addingTimeInterval(-ago) }
        return report
    }

    @Test func coveredBrowserSkipsTheDelay() {
        let decision = BypassPolicy.decide([1: coverage(Self.chrome, covered: 1, uncovered: 0)], delaying: true, now: now)
        #expect(decision.roots == [4242])
        #expect(decision.routing[1] == .init(allowed: true, delayed: false))
    }

    @Test func anythingUncoveredKeepsTheDelayAndStopsRouting() {
        // e.g. an encrypted video in another tab: routing a new video now would
        // put it through the delay, 2 s out of sync.
        let decision = BypassPolicy.decide([1: coverage(Self.chrome, covered: 2, uncovered: 1)], delaying: true, now: now)
        #expect(decision.roots.isEmpty)
        #expect(decision.routing[1] == .init(allowed: false, delayed: true))
    }

    @Test func aReadyVideoLetsTheBrowserSkipTheDelayBeforeRouting() {
        var report = BrowserCoverage(browser: Self.chrome)
        report.ready = 1
        let decision = BypassPolicy.decide([1: report], delaying: true, now: now)
        #expect(decision.roots == [4242])
        #expect(decision.routing[1] == .init(allowed: true, delayed: false))
    }

    @Test func graceAfterTheLastVideoCloses() {
        let soon = BypassPolicy.decide([1: coverage(Self.chrome, covered: 0, uncovered: 0, coveredAgo: 3)], delaying: true, now: now)
        #expect(soon.roots == [4242])
        #expect(abs((soon.recheckAfter ?? 0) - (BypassPolicy.grace - 3)) < 1e-9)
        let later = BypassPolicy.decide([1: coverage(Self.chrome, covered: 0, uncovered: 0, coveredAgo: 5)], delaying: true, now: now)
        #expect(later.roots.isEmpty)
        #expect(later.recheckAfter == nil)
    }

    @Test func leavingTheDelayMidPlaybackDropsWhatsBuffered() {
        var playing = coverage(Self.chrome, covered: 1, uncovered: 0)
        playing.playing = 1
        #expect(BypassPolicy.decide([1: playing], delaying: true, now: now).flush)
        #expect(!BypassPolicy.decide([1: playing], delaying: true, now: now, previous: [4242]).flush, "only on the way in")
        #expect(!BypassPolicy.decide([1: coverage(Self.chrome, covered: 1, uncovered: 0)], delaying: true, now: now).flush,
                "routed before playing: nothing buffered to drop")
    }

    @Test func unknownBrowserMayNotRouteWhileDelaying() {
        let decision = BypassPolicy.decide([1: coverage(nil, covered: 1, uncovered: 0)], delaying: true, now: now)
        #expect(decision.roots.isEmpty)
        #expect(decision.routing[1] == .init(allowed: false, delayed: true))
    }

    @Test func nothingToBypassWithoutTheTap() {
        let decision = BypassPolicy.decide([1: coverage(nil, covered: 0, uncovered: 3)], delaying: false, now: now)
        #expect(decision.roots.isEmpty)
        #expect(decision.routing[1] == .init(allowed: true, delayed: false))
    }
}
