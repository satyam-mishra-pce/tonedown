import Foundation

/// Status of the "System Audio Recording" privacy permission that Core Audio
/// process taps require.
///
/// macOS has no public API to query or request this permission, so this uses
/// the TCC SPI when present (resolved dynamically; nothing breaks if it's
/// missing). Without permission a tap still "works" but only delivers silence,
/// which is why ToneDown checks up front.
public enum AudioCapturePermission: Sendable, Equatable {
    case authorized
    case denied
    case notDetermined
    case unknown

    private typealias PreflightFn = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFn = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static var service: CFString { "kTCCServiceAudioCapture" as CFString }

    private nonisolated(unsafe) static let handle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    public static var current: AudioCapturePermission {
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unknown }
        let preflight = unsafeBitCast(symbol, to: PreflightFn.self)
        switch preflight(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .notDetermined
        }
    }

    /// Shows the system prompt if the user hasn't decided yet.
    public static func request() async -> AudioCapturePermission {
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else { return .unknown }
        let request = unsafeBitCast(symbol, to: RequestFn.self)
        let granted = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            request(service, nil) { continuation.resume(returning: $0) }
        }
        return granted ? .authorized : .denied
    }

    /// Opens System Settings at Privacy & Security → Screen & System Audio Recording.
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
}
