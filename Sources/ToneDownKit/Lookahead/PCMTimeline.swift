import Foundation

/// A set of half-open time intervals in seconds, kept sorted and disjoint.
public struct IntervalSet: Sendable, Equatable, Codable {
    public private(set) var ranges: [Range<Double>] = []

    public init(_ ranges: [Range<Double>] = []) {
        for range in ranges { insert(range) }
    }

    public var isEmpty: Bool { ranges.isEmpty }

    public mutating func insert(_ range: Range<Double>) {
        guard !range.isEmpty else { return }
        var lo = range.lowerBound, hi = range.upperBound
        var kept: [Range<Double>] = []
        kept.reserveCapacity(ranges.count + 1)
        var placed = false
        for r in ranges {
            if r.upperBound < lo {
                kept.append(r)
            } else if r.lowerBound > hi {
                if !placed { kept.append(lo..<hi); placed = true }
                kept.append(r)
            } else {
                lo = min(lo, r.lowerBound)
                hi = max(hi, r.upperBound)
            }
        }
        if !placed { kept.append(lo..<hi) }
        ranges = kept
    }

    public mutating func remove(_ range: Range<Double>) {
        guard !range.isEmpty else { return }
        var kept: [Range<Double>] = []
        for r in ranges {
            if r.upperBound <= range.lowerBound || r.lowerBound >= range.upperBound {
                kept.append(r)
                continue
            }
            if r.lowerBound < range.lowerBound { kept.append(r.lowerBound..<range.lowerBound) }
            if r.upperBound > range.upperBound { kept.append(range.upperBound..<r.upperBound) }
        }
        ranges = kept
    }

    public func contains(_ t: Double) -> Bool {
        ranges.contains { $0.contains(t) }
    }

    /// The interval holding `t`, if any.
    public func interval(containing t: Double) -> Range<Double>? {
        ranges.first { $0.contains(t) }
    }

    /// The parts of `self` not covered by `other`.
    public func subtracting(_ other: IntervalSet) -> IntervalSet {
        var result = self
        for r in other.ranges { result.remove(r) }
        return result
    }
}

/// Decoded audio on a media timeline, mono at 16 kHz, held as contiguous runs.
/// A player appends overlapping data now and then (bitrate switches, re-buffering
/// after eviction); audio already held wins, since it decodes to the same sound.
struct PCMTimeline {
    struct Run {
        var start: Double
        var samples: [Float]
        var end: Double { start + Double(samples.count) / PCMTimeline.rate }
    }

    static let rate = PacketDecoder.outputRate
    /// Neighbouring runs closer than this are joined (the gap is filled with silence).
    static let joinGap = 0.012

    private(set) var runs: [Run] = []

    var coverage: IntervalSet { IntervalSet(runs.map { $0.start..<$0.end }) }
    var totalSeconds: Double { runs.reduce(0) { $0 + $1.end - $1.start } }

    mutating func insert(_ chunk: PCMChunk) {
        guard !chunk.samples.isEmpty else { return }
        // Cut the chunk down to the parts no run holds yet.
        var pieces: [(start: Double, samples: ArraySlice<Float>)] = [(chunk.start, chunk.samples[...])]
        for run in runs where run.end > chunk.start && run.start < chunk.end {
            pieces = pieces.flatMap { piece -> [(start: Double, samples: ArraySlice<Float>)] in
                let pieceEnd = piece.start + Double(piece.samples.count) / Self.rate
                guard run.end > piece.start, run.start < pieceEnd else { return [piece] }
                var out: [(start: Double, samples: ArraySlice<Float>)] = []
                let before = Int(((run.start - piece.start) * Self.rate).rounded())
                if before > 0 {
                    out.append((piece.start, piece.samples.prefix(before)))
                }
                let after = Int(((pieceEnd - run.end) * Self.rate).rounded())
                if after > 0 {
                    out.append((run.end, piece.samples.suffix(after)))
                }
                return out
            }
        }
        for piece in pieces where !piece.samples.isEmpty {
            add(Run(start: piece.start, samples: Array(piece.samples)))
        }
    }

    private mutating func add(_ run: Run) {
        var run = run
        var index = runs.firstIndex { $0.start > run.start } ?? runs.count
        // Join with the run before.
        if index > 0, run.start - runs[index - 1].end < Self.joinGap {
            let gap = max(0, Int(((run.start - runs[index - 1].end) * Self.rate).rounded()))
            runs[index - 1].samples.append(contentsOf: repeatElement(0, count: gap))
            runs[index - 1].samples.append(contentsOf: run.samples)
            index -= 1
            run = runs[index]
            runs.remove(at: index)
        }
        // Join with the run after.
        if index < runs.count, runs[index].start - run.end < Self.joinGap {
            let gap = max(0, Int(((runs[index].start - run.end) * Self.rate).rounded()))
            run.samples.append(contentsOf: repeatElement(0, count: gap))
            run.samples.append(contentsOf: runs[index].samples)
            runs.remove(at: index)
        }
        runs.insert(run, at: index)
    }

    /// The run holding `t`, as an index range of seconds.
    func run(containing t: Double) -> Range<Double>? {
        runs.first { $0.start <= t && t < $0.end }.map { $0.start..<$0.end }
    }

    /// Samples for `range`, which must lie inside one run.
    func samples(_ range: Range<Double>) -> ArraySlice<Float>? {
        guard let run = runs.first(where: { $0.start <= range.lowerBound + 1e-6 && range.upperBound <= $0.end + 1e-6 })
        else { return nil }
        let lo = max(0, Int(((range.lowerBound - run.start) * Self.rate).rounded()))
        let hi = min(run.samples.count, Int(((range.upperBound - run.start) * Self.rate).rounded()))
        return lo < hi ? run.samples[lo..<hi] : nil
    }

    /// Drops audio outside `keep`, which bounds memory on long titles.
    mutating func evict(outside keep: Range<Double>) {
        var kept: [Run] = []
        for run in runs {
            guard run.end > keep.lowerBound, run.start < keep.upperBound else { continue }
            var trimmed = run
            if run.start < keep.lowerBound {
                let drop = Int(((keep.lowerBound - run.start) * Self.rate).rounded())
                trimmed.samples.removeFirst(min(drop, trimmed.samples.count))
                trimmed.start = run.start + Double(drop) / Self.rate
            }
            if trimmed.end > keep.upperBound {
                let keepCount = Int(((keep.upperBound - trimmed.start) * Self.rate).rounded())
                trimmed.samples.removeLast(max(0, trimmed.samples.count - keepCount))
            }
            if !trimmed.samples.isEmpty { kept.append(trimmed) }
        }
        runs = kept
    }
}
