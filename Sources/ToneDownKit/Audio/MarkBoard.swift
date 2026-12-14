import Foundation

/// A sorted set of disjoint frame ranges.
public struct FrameRanges: Sendable, Equatable {
    public private(set) var ranges: [Range<Int64>] = []

    public init(_ ranges: [Range<Int64>] = []) {
        for range in ranges { insert(range) }
    }

    public var isEmpty: Bool { ranges.isEmpty }

    public mutating func insert(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        var lo = range.lowerBound, hi = range.upperBound
        var kept: [Range<Int64>] = []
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

    public mutating func remove(_ range: Range<Int64>) {
        guard !range.isEmpty, !ranges.isEmpty else { return }
        var kept: [Range<Int64>] = []
        kept.reserveCapacity(ranges.count + 1)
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

    /// The parts of this set inside `range`.
    public func clipped(to range: Range<Int64>) -> [Range<Int64>] {
        var out: [Range<Int64>] = []
        for r in ranges {
            let lo = max(r.lowerBound, range.lowerBound), hi = min(r.upperBound, range.upperBound)
            if lo < hi { out.append(lo..<hi) }
        }
        return out
    }

    public func contains(_ frame: Int64) -> Bool {
        ranges.contains { $0.contains(frame) }
    }

    /// Forgets everything before `frame`.
    public mutating func prune(before frame: Int64) {
        guard let first = ranges.first, first.lowerBound < frame else { return }
        remove(Int64.min..<frame)
    }
}

/// Owns the delay line's censor mask on behalf of several detectors.
///
/// The live detector takes marks back when a later window changes its mind,
/// while read-ahead and script marks are placed on their own schedule. Each
/// source keeps its own list here, and a frame stays censored for as long as
/// any source wants it. All mask writes go through this lock, which also
/// satisfies the core's rule that marking and unmarking never race.
public final class MarkBoard: @unchecked Sendable {
    public enum Source: Int, CaseIterable, Sendable {
        /// Heard live by the recognizer.
        case live
        /// Predicted from text known ahead (captions, lyrics).
        case script
        /// Found by listening to the same audio ahead of time (a local file).
        case readAhead
    }

    private let core: CensorCore
    private let lock = NSLock()
    private var wanted: [FrameRanges]

    public init(core: CensorCore) {
        self.core = core
        wanted = Array(repeating: FrameRanges(), count: Source.allCases.count)
    }

    /// Censors `range` for `source`. Returns how many of those frames had
    /// already played.
    @discardableResult
    public func mark(_ range: Range<Int64>, source: Source) -> Int64 {
        guard !range.isEmpty else { return 0 }
        lock.lock(); defer { lock.unlock() }
        wanted[source.rawValue].insert(range)
        return core.mark(range)
    }

    /// Withdraws `source`'s claim on `range`. Frames another source still
    /// wants stay censored.
    public func unmark(_ range: Range<Int64>, source: Source) {
        guard !range.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        release(range, source: source)
    }

    /// Makes `ranges` the whole of what `source` wants inside `zone`: frames
    /// it wanted there before and doesn't now are released, the rest marked.
    public func replace(_ ranges: [Range<Int64>], in zone: Range<Int64>, source: Source) {
        guard !zone.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        var fresh = FrameRanges()
        for range in ranges {
            let lo = max(range.lowerBound, zone.lowerBound), hi = min(range.upperBound, zone.upperBound)
            if lo < hi { fresh.insert(lo..<hi) }
        }
        var stale = FrameRanges(wanted[source.rawValue].clipped(to: zone))
        for range in fresh.ranges { stale.remove(range) }
        for range in stale.ranges { release(range, source: source) }
        for range in fresh.ranges {
            wanted[source.rawValue].insert(range)
            core.mark(range)
        }
    }

    /// Withdraws everything `source` wants from `frame` on (say, when a lock
    /// on the playing file is lost and its predictions no longer apply).
    public func clear(source: Source, from frame: Int64 = Int64.min) {
        lock.lock(); defer { lock.unlock() }
        for range in wanted[source.rawValue].clipped(to: frame..<Int64.max) { release(range, source: source) }
    }

    /// What `source` currently wants censored.
    public func ranges(of source: Source) -> [Range<Int64>] {
        lock.lock(); defer { lock.unlock() }
        return wanted[source.rawValue].ranges
    }

    /// Whether any source wants `frame` censored.
    public func isMarked(_ frame: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return wanted.contains { $0.contains(frame) }
    }

    /// Forgets ranges that have already played. Call now and then.
    public func prune() {
        let played = core.playPosition
        lock.lock(); defer { lock.unlock() }
        for index in wanted.indices { wanted[index].prune(before: played) }
    }

    /// Caller holds the lock.
    private func release(_ range: Range<Int64>, source: Source) {
        let mine = wanted[source.rawValue].clipped(to: range)
        guard !mine.isEmpty else { return }
        wanted[source.rawValue].remove(range)
        var free = FrameRanges(mine)
        for (index, other) in wanted.enumerated() where index != source.rawValue {
            for kept in other.clipped(to: range) { free.remove(kept) }
        }
        for piece in free.ranges { core.unmark(piece) }
    }
}
