import Foundation

/// Asks other apps questions with Apple Events, through `osascript`.
///
/// Running the script in a child process keeps ToneDown responsive while
/// macOS shows its "ToneDown wants to control…" prompt the first time, and
/// lets a question that gets no answer be abandoned.
public enum AppleEvents {
    public enum Failure: Error, Equatable {
        /// The user said no (or hasn't been asked yet and the prompt timed out).
        case notAllowed
        case timedOut
        case failed(String)
    }

    /// Runs a JavaScript for Automation script and returns what it printed.
    public static func run(javaScript source: String, timeout: Double = 5) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-l", "JavaScript", "-e", source]
            let output = Pipe(), errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            let finished = Finished()
            process.terminationHandler = { process in
                guard finished.claim() else { return }
                let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                let problem = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                if process.terminationStatus == 0 {
                    continuation.resume(returning: text.trimmingCharacters(in: .whitespacesAndNewlines))
                } else if problem.contains("-1743") || problem.contains("Not authorized") {
                    continuation.resume(throwing: Failure.notAllowed)
                } else {
                    continuation.resume(throwing: Failure.failed(problem.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
            do {
                try process.run()
            } catch {
                if finished.claim() { continuation.resume(throwing: Failure.failed(error.localizedDescription)) }
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning, finished.claim() else { return }
                process.terminate()
                continuation.resume(throwing: Failure.timedOut)
            }
        }
    }

    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }
}
