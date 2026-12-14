import Foundation

/// What a browser's extension last reported about its media.
public struct BrowserCoverage: Sendable, Equatable {
    public var browser: BrowserBridge.Browser?
    /// Videos the page gates itself (routed through its WebAudio gain).
    public var covered = 0
    /// Silent videos the page could gate as soon as it may route them.
    public var ready = 0
    /// Audible media the page doesn't gate.
    public var uncovered = 0
    /// Gated videos that are playing with sound right now.
    public var playing = 0
    public var lastCovered = Date.distantPast

    public init(browser: BrowserBridge.Browser?) {
        self.browser = browser
    }
}

/// Decides which browsers skip ToneDown's delay.
///
/// A browser comes off the delayed path while ToneDown already hears all of
/// its sound ahead: it has videos the extension gates (or can gate at once)
/// and nothing audible the extension doesn't. Pages may only route a video
/// through their gate while nothing audible is ungated, because Chrome doesn't
/// hold back a routed video's picture for the output latency: through the
/// delay, sound lands 2.03 s behind the picture; off it, 0.05 to 0.08 s
/// (measured). A routed video that's playing when something ungated starts
/// rides the delay out of sync until that sound stops.
public enum BypassPolicy {
    /// How long a browser keeps skipping the delay after its last covered video
    /// goes away, so the next video (YouTube builds a new player) doesn't flap.
    public static let grace: TimeInterval = 4

    public struct Decision: Equatable, Sendable {
        /// Browser processes to take off the delay (with their child processes).
        public var roots: Set<pid_t> = []
        public var routing: [Int: BrowserBridge.Routing] = [:]
        /// Decide again after this long (a grace period is running out).
        public var recheckAfter: TimeInterval?
        /// A browser left the delayed path while its video plays: the delay line
        /// holds sound that would be heard again, so drop it.
        public var flush = false
    }

    /// - Parameters:
    ///   - delaying: whether ToneDown's tap is delaying sound at all.
    ///   - previous: the roots of the last decision.
    public static func decide(_ coverage: [Int: BrowserCoverage], delaying: Bool, now: Date,
                              previous: Set<pid_t> = []) -> Decision {
        var decision = Decision()
        for (connection, report) in coverage {
            let sinceCovered = now.timeIntervalSince(report.lastCovered)
            let covered = report.covered + report.ready > 0 || sinceCovered < grace
            let bypass = delaying && report.browser != nil && report.uncovered == 0 && covered
            if bypass, let pid = report.browser?.pid {
                decision.roots.insert(pid)
                if !previous.contains(pid) && report.playing > 0 { decision.flush = true }
            }
            if bypass && report.covered + report.ready == 0 {
                decision.recheckAfter = min(decision.recheckAfter ?? .infinity, grace - sinceCovered)
            }
            decision.routing[connection] = BrowserBridge.Routing(
                allowed: !delaying || (report.browser != nil && report.uncovered == 0), delayed: delaying && !bypass)
        }
        return decision
    }
}
