import CoreAudio
import Foundation

/// Error thrown by Core Audio wrappers, carrying the failing call and OSStatus.
public struct CoreAudioError: LocalizedError, Sendable, Equatable {
    public let operation: String
    public let status: OSStatus

    public init(_ operation: String, _ status: OSStatus) {
        self.operation = operation
        self.status = status
    }

    public var errorDescription: String? {
        "\(operation) failed (\(Self.describe(status)))"
    }

    static func describe(_ status: OSStatus) -> String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian) { Array($0) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return "'\(String(decoding: bytes, as: UTF8.self))'"
        }
        return "\(status)"
    }
}

@inline(__always)
func check(_ status: OSStatus, _ operation: @autoclosure () -> String) throws {
    guard status == noErr else { throw CoreAudioError(operation(), status) }
}

extension AudioObjectPropertyAddress {
    init(_ selector: AudioObjectPropertySelector,
         _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
         _ element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) {
        self.init(mSelector: selector, mScope: scope, mElement: element)
    }
}

extension AudioObjectID {
    public static let system = AudioObjectID(kAudioObjectSystemObject)
    public static let unknown = AudioObjectID(kAudioObjectUnknown)

    public var isValid: Bool { self != .unknown }

    func read<T>(_ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 default value: T) throws -> T {
        var address = AudioObjectPropertyAddress(selector, scope)
        var result = value
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to: &result) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        try check(status, "Reading \(fourCC(selector)) of object \(self)")
        return result
    }

    func readString(_ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws -> String {
        var address = AudioObjectPropertyAddress(selector, scope)
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        try check(status, "Reading \(fourCC(selector)) of object \(self)")
        guard let value else { return "" }
        return value.takeRetainedValue() as String
    }

    func readArray<T>(_ selector: AudioObjectPropertySelector,
                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                      of type: T.Type) throws -> [T] {
        var address = AudioObjectPropertyAddress(selector, scope)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size),
                  "Sizing \(fourCC(selector)) of object \(self)")
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<T>.alignment)
        defer { pointer.deallocate() }
        try check(AudioObjectGetPropertyData(self, &address, 0, nil, &size, pointer),
                  "Reading \(fourCC(selector)) of object \(self)")
        let typed = pointer.bindMemory(to: T.self, capacity: count)
        return Array(UnsafeBufferPointer(start: typed, count: Int(size) / MemoryLayout<T>.stride))
    }

    func hasProperty(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        var address = AudioObjectPropertyAddress(selector, scope)
        return AudioObjectHasProperty(self, &address)
    }

    // MARK: Devices

    public static func defaultOutputDevice() throws -> AudioObjectID {
        try AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice, default: AudioObjectID.unknown)
    }

    public func deviceUID() throws -> String { try readString(kAudioDevicePropertyDeviceUID) }

    public func name() -> String { (try? readString(kAudioObjectPropertyName)) ?? "Unknown device" }

    public func nominalSampleRate() throws -> Double {
        try read(kAudioDevicePropertyNominalSampleRate, default: Float64(0))
    }

    public func streams(scope: AudioObjectPropertyScope) throws -> [AudioObjectID] {
        try readArray(kAudioDevicePropertyStreams, scope: scope, of: AudioObjectID.self)
    }

    public func streamVirtualFormat() throws -> AudioStreamBasicDescription {
        try read(kAudioStreamPropertyVirtualFormat, default: AudioStreamBasicDescription())
    }

    public func isAlive() -> Bool {
        ((try? read(kAudioDevicePropertyDeviceIsAlive, default: UInt32(0))) ?? 0) != 0
    }

    public func transportType() -> UInt32 {
        (try? read(kAudioDevicePropertyTransportType, default: UInt32(0))) ?? 0
    }

    /// Process object for a PID (the PID must currently be registered with Core Audio).
    public static func processObject(for pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var qualifier = pid
        var result = AudioObjectID.unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try check(AudioObjectGetPropertyData(.system, &address,
                                             UInt32(MemoryLayout<pid_t>.size), &qualifier,
                                             &size, &result),
                  "Translating PID \(pid) to a process object")
        return result
    }

    public static func processObjects() -> [AudioObjectID] {
        (try? AudioObjectID.system.readArray(kAudioHardwarePropertyProcessObjectList, of: AudioObjectID.self)) ?? []
    }

    /// Whether this process object is capturing audio (e.g. a call app using the mic).
    public var isRunningInput: Bool {
        ((try? read(kAudioProcessPropertyIsRunningInput, default: UInt32(0))) ?? 0) != 0
    }

    /// Whether this process object is playing audio.
    public var isRunningOutput: Bool {
        ((try? read(kAudioProcessPropertyIsRunningOutput, default: UInt32(0))) ?? 0) != 0
    }

    /// Devices with at least one output stream.
    public static func outputDevices() -> [AudioObjectID] {
        let devices = (try? AudioObjectID.system.readArray(kAudioHardwarePropertyDevices, of: AudioObjectID.self)) ?? []
        return devices.filter { !((try? $0.streams(scope: kAudioObjectPropertyScopeOutput)) ?? []).isEmpty }
    }
}

func fourCC(_ value: UInt32) -> String {
    let bytes = withUnsafeBytes(of: value.bigEndian) { Array($0) }
    if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
        return "'" + String(decoding: bytes, as: UTF8.self) + "'"
    }
    return String(value)
}

extension AudioStreamBasicDescription {
    var isFloat32: Bool {
        mFormatID == kAudioFormatLinearPCM
            && (mFormatFlags & kAudioFormatFlagIsFloat) != 0
            && mBitsPerChannel == 32
    }

    var summary: String {
        let interleaved = (mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0 ? "interleaved" : "planar"
        let kind = (mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "float" : "int"
        return "\(Int(mSampleRate)) Hz, \(mChannelsPerFrame) ch, \(mBitsPerChannel)-bit \(kind), \(interleaved)"
    }
}

/// Owns a Core Audio property listener and removes it on deinit.
final class PropertyListener: @unchecked Sendable {
    private let object: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let queue: DispatchQueue
    private let block: AudioObjectPropertyListenerBlock

    init?(object: AudioObjectID, selector: AudioObjectPropertySelector,
          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          queue: DispatchQueue = .main, handler: @escaping @Sendable () -> Void) {
        self.object = object
        self.address = AudioObjectPropertyAddress(selector, scope)
        self.queue = queue
        self.block = { _, _ in handler() }
        let status = AudioObjectAddPropertyListenerBlock(object, &address, queue, block)
        if status != noErr { return nil }
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(object, &address, queue, block)
    }
}

/// Which apps are making sound right now, for tools and diagnostics.
public enum AudioProcesses {
    public static func playing() -> [(pid: pid_t, bundleID: String)] {
        AudioObjectID.processObjects().compactMap { process in
            guard process.isRunningOutput, let pid = try? process.read(kAudioProcessPropertyPID, default: pid_t(0)), pid > 0 else { return nil }
            return (pid, (try? process.readString(kAudioProcessPropertyBundleID)) ?? "")
        }
    }
}
