import Foundation
import Synchronization

/// Runs script following on the live detector's passes: keeps one follower
/// per candidate text, places their marks in the delay line, and reports the
/// swears bleeped that way.
///
/// Several texts can be on offer at once (two video tabs, say). Each is
/// followed separately; only one that matches what is heard produces marks.
public final class ScriptSession: Sendable {
    public struct Status: Sendable, Equatable {
        public var title: String
        public var kind: Script.Kind
    }

    public enum Event: Sendable {
        /// The text being followed changed (nil: none matches what is heard).
        case following(Status?)
        case censored(CensorEvent)
    }

    private struct Candidate {
        var follower: ScriptFollower
        /// Swears already reported, and the ones seen ahead of playback.
        var reported = Set<Int>()
        var seenAhead = Set<Int>()
    }

    private struct State {
        var candidates: [Candidate] = []
        var filter: ProfanityFilter
        var status: Status?
    }

    private let core: CensorCore
    private let board: MarkBoard
    private let onEvent: @Sendable (Event) -> Void
    private let state: Mutex<State>
    static let maxScripts = 4

    public init(core: CensorCore, board: MarkBoard, filter: ProfanityFilter, onEvent: @escaping @Sendable (Event) -> Void) {
        self.core = core
        self.board = board
        self.onEvent = onEvent
        state = Mutex(State(filter: filter))
    }

    /// Replaces the texts on offer. Ones already being followed keep their place.
    public func setScripts(_ scripts: [Script]) {
        let cleared: Bool = state.withLock { state in
            var kept: [Candidate] = []
            for script in scripts.prefix(Self.maxScripts) {
                if let existing = state.candidates.first(where: { $0.follower.script == script }) {
                    kept.append(existing)
                } else {
                    kept.append(Candidate(follower: ScriptFollower(script: script, filter: state.filter)))
                }
            }
            state.candidates = kept
            if let status = state.status, !kept.contains(where: { $0.follower.script.title == status.title }) {
                state.status = nil
                return true
            }
            return false
        }
        if cleared {
            board.clear(source: .script)
            onEvent(.following(nil))
        }
    }

    public var hasScripts: Bool { state.withLock { !$0.candidates.isEmpty } }

    public func update(filter: ProfanityFilter) {
        state.withLock { state in
            state.filter = filter
            for index in state.candidates.indices { state.candidates[index].follower.update(filter: filter) }
        }
    }

    /// One pass of the live recognizer. Called on the detector's task.
    public func ingest(_ window: DetectorWindow, padBefore: Double, padAfter: Double, hold: Double) {
        let rate = window.sourceRate
        let playFrame = core.playPosition
        let played = Double(playFrame - window.origin) / rate
        var events: [Event] = []
        var ranges: [Range<Int64>] = []
        var zone: Range<Int64>?
        state.withLock { state in
            guard !state.candidates.isEmpty else { return }
            var following: Status?
            for index in state.candidates.indices {
                let decision = state.candidates[index].follower.ingest(
                    window.words, start: window.start, cut: window.cut, played: played,
                    padBefore: padBefore, padAfter: padAfter, hold: hold)
                zone = window.frame(at: decision.zone.lowerBound) ..< window.frame(at: decision.zone.upperBound)
                let follower = state.candidates[index].follower
                guard follower.isFollowing(at: window.cut) else { continue }
                if following == nil { following = Status(title: follower.script.title, kind: follower.script.kind) }
                for mark in decision.marks {
                    let frames = window.frame(at: mark.range.lowerBound) ..< window.frame(at: mark.range.upperBound)
                    ranges.append(frames)
                    if frames.lowerBound > playFrame {
                        state.candidates[index].seenAhead.insert(mark.swear)
                    } else if !state.candidates[index].reported.contains(mark.swear) {
                        // Its first frame has played: report it, once.
                        state.candidates[index].reported.insert(mark.swear)
                        let inTime = state.candidates[index].seenAhead.contains(mark.swear)
                        let swear = follower.swears[mark.swear]
                        events.append(.censored(CensorEvent(
                            id: UUID(), text: swear.masked, category: swear.category, range: frames,
                            leadSeconds: inTime ? 0.1 : -0.1, missedSeconds: inTime ? 0 : 0.1,
                            detectionLatency: 0, detectedAt: Date())))
                    }
                }
            }
            if following != state.status {
                state.status = following
                events.append(.following(following))
            }
        }
        if let zone { board.replace(ranges, in: zone, source: .script) }
        for event in events { onEvent(event) }
    }
}
