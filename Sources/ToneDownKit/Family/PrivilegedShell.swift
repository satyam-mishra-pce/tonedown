import Foundation
import Security

/// Runs shell commands as root through `osascript` "with administrator
/// privileges", the same way the audio driver installer always has. macOS
/// shows its own administrator prompt every time; ToneDown never sees the
/// name or password typed into it, and nothing is kept for later.
///
/// The AppleScript goes to osascript on standard input, never on the command
/// line, so a long command doesn't show up in `ps`.
public enum PrivilegedShell {
    private static let log = Log("privileged")

    public struct Failure: LocalizedError {
        public let message: String
        public var cancelled = false
        public var errorDescription: String? { message }
    }

    /// Whether an error from `run` means the person cancelled the password prompt.
    public static func isCancellation(_ error: Error) -> Bool {
        (error as? Failure)?.cancelled == true
    }

    /// Runs `command` with `/bin/sh` as root, after macOS's administrator
    /// prompt with `prompt` in it, which says what is being approved.
    public static func run(_ command: String, prompt: String, action: String) async throws {
        let script = appleScript(command: command, prompt: prompt)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = []
        let input = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardError = errors
        process.standardOutput = Pipe()
        // Drain stderr while osascript runs, so a long error can't fill the
        // pipe and block it.
        let errorText = Task.detached { errors.fileHandleForReading.readDataToEndOfFile() }
        let status: Int32 = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
                input.fileHandleForWriting.write(Data(script.utf8))
                try? input.fileHandleForWriting.close()
            } catch {
                process.terminationHandler = nil
                try? errors.fileHandleForWriting.close()
                continuation.resume(throwing: error)
            }
        }
        if status != 0 {
            let text = String(decoding: await errorText.value, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let cancelled = text.contains("-128")
            let refused = text.contains("-60005") || text.contains("-60007")
            let message = cancelled ? "\(action) was cancelled."
                : refused ? "\(action) needs an administrator's name and password."
                : "\(action) failed: \(text)"
            throw Failure(message: message, cancelled: cancelled)
        }
        log.info("Privileged command finished (\(action, privacy: .public))")
    }

    /// The AppleScript for `run`, exposed for tests.
    static func appleScript(command: String, prompt: String) -> String {
        "do shell script \(literal(command)) with administrator privileges with prompt \(literal(prompt))"
    }

    /// An AppleScript string literal.
    static func literal(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// A shell single-quoted word.
    public static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Asks macOS to check that an administrator is here, with its own
/// administrator prompt. ToneDown never sees the name or password.
///
/// It asks for `system.privilege.admin`, whose rule needs a member of the
/// admin group to authenticate, so a standard account's own password is
/// refused. The right isn't shared with the login session and is destroyed
/// straight away, so an approval leaves nothing other processes could use.
public enum AdminAuthorization {
    public static let right = "system.privilege.admin"

    public enum Outcome: Equatable, Sendable {
        /// An administrator approved. The name is the one macOS reports, if it does.
        case approved(by: String?)
        /// The prompt was cancelled. macOS keeps a wrong password in the
        /// prompt (it shakes), so this is also how a refused attempt ends.
        case cancelled
        /// macOS refused without the prompt being cancelled.
        case refused
        /// macOS couldn't show the prompt.
        case failed(OSStatus)
    }

    /// Shows the prompt with `prompt` in it and waits for it. Blocks the
    /// calling thread, so call it off the main actor.
    public static func request(prompt: String) -> Outcome {
        var reference: AuthorizationRef?
        let created = AuthorizationCreate(nil, nil, [], &reference)
        guard created == errAuthorizationSuccess, let reference else { return .failed(created) }
        defer { AuthorizationFree(reference, [.destroyRights]) }

        let status: OSStatus = prompt.withCString { promptPointer in
            kAuthorizationEnvironmentPrompt.withCString { promptKey in
                right.withCString { rightName in
                    var promptItem = AuthorizationItem(name: promptKey, valueLength: strlen(promptPointer),
                                                       value: UnsafeMutableRawPointer(mutating: promptPointer), flags: 0)
                    var rightItem = AuthorizationItem(name: rightName, valueLength: 0, value: nil, flags: 0)
                    return withUnsafeMutablePointer(to: &promptItem) { promptItemPointer in
                        var environment = AuthorizationEnvironment(count: 1, items: promptItemPointer)
                        return withUnsafeMutablePointer(to: &rightItem) { rightPointer in
                            var rights = AuthorizationRights(count: 1, items: rightPointer)
                            return AuthorizationCopyRights(reference, &rights, &environment,
                                                           [.interactionAllowed, .extendRights], nil)
                        }
                    }
                }
            }
        }
        let result = outcome(for: status)
        if case .approved = result { return .approved(by: approver(reference)) }
        return result
    }

    /// What an `AuthorizationCopyRights` status means here.
    static func outcome(for status: OSStatus) -> Outcome {
        switch status {
        case errAuthorizationSuccess: return .approved(by: nil)
        case errAuthorizationCanceled: return .cancelled
        case errAuthorizationDenied, errAuthorizationInteractionNotAllowed: return .refused
        default: return .failed(status)
        }
    }

    /// The short name of the administrator who approved, if macOS says.
    private static func approver(_ reference: AuthorizationRef) -> String? {
        var info: UnsafeMutablePointer<AuthorizationItemSet>?
        guard AuthorizationCopyInfo(reference, kAuthorizationEnvironmentUsername, &info) == errAuthorizationSuccess,
              let info else { return nil }
        defer { AuthorizationFreeItemSet(info) }
        guard let items = info.pointee.items else { return nil }
        for index in 0..<Int(info.pointee.count) {
            let item = items[index]
            guard String(cString: item.name) == kAuthorizationEnvironmentUsername,
                  let value = item.value, item.valueLength > 0 else { continue }
            let name = String(decoding: UnsafeRawBufferPointer(start: value, count: item.valueLength), as: UTF8.self)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespaces))
            return name.isEmpty ? nil : name
        }
        return nil
    }
}
