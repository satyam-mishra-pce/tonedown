import AudioToolbox
import CoreAudio
import Foundation

/// Keeps video in sync with ToneDown's delayed sound.
///
/// Every video player on macOS (Safari, Chrome, Firefox, QuickTime, TV, IINA)
/// asks the output device how much latency it has and holds the picture back
/// by that much. That is how video stays in sync with AirPlay speakers (about
/// 2 s) and Bluetooth headphones. ToneDown's driver publishes a virtual output
/// device, "ToneDown", that reports ToneDown's delay as its latency. While
/// filtering is on it is the default output: apps play into it (it discards
/// the sound), ToneDown hears them through its process tap, and plays the
/// delayed, censored copy on the real output device at the moment the players
/// expect, so the picture matches.
///
/// The device only exists while ToneDown sends heartbeats. If ToneDown quits or
/// crashes, it disappears within a few seconds and macOS falls back to the real
/// output device.
public final class SyncOutput: @unchecked Sendable {
    public static let driverBundleID = "dev.tonedown.driver"
    public static let deviceUID = "dev.tonedown.sync"
    /// Driver protocol this build expects (the driver reports its own).
    public static let expectedDriverVersion = 1
    static let configSelector: AudioObjectPropertySelector = 0x7464_6366  // 'tdcf'
    static let heartbeatTimeout = 5.0
    static let supportedRates: [Double] = [44_100, 48_000, 88_200, 96_000]

    private static let log = Log("sync")

    // MARK: Driver discovery

    /// The driver's plug-in object, if the driver is installed and loaded.
    public static func plugIn() -> AudioObjectID? {
        let id = AudioObjectID.translate(kAudioHardwarePropertyTranslateBundleIDToPlugIn, driverBundleID)
        return id.isValid ? id : nil
    }

    public static var isInstalled: Bool { plugIn() != nil }

    /// Whether the loaded driver speaks the protocol this build expects. An
    /// older driver is left alone until the user updates it from Settings.
    public static var isCompatible: Bool { driverVersion == expectedDriverVersion }

    /// Version of the loaded driver, or nil if it isn't loaded.
    public static var driverVersion: Int? {
        guard let plugIn = plugIn() else { return nil }
        return (readConfig(plugIn)?["version"] as? NSNumber)?.intValue
    }

    /// The published virtual device. Its object ID can change whenever the
    /// device is re-published, so always look it up by UID.
    public static func device() -> AudioObjectID? {
        let id = AudioObjectID.translate(kAudioHardwarePropertyTranslateUIDToDevice, deviceUID)
        return id.isValid ? id : nil
    }

    public static func isSyncDevice(_ device: AudioObjectID) -> Bool {
        device.isValid && (try? device.deviceUID()) == deviceUID
    }

    static func readConfig(_ plugIn: AudioObjectID) -> [String: Any]? {
        var address = AudioObjectPropertyAddress(configSelector)
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<CFPropertyList?>.size)
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(plugIn, &address, 0, nil, &size, $0)
        }
        guard status == noErr, let value else { return nil }
        return value.takeRetainedValue() as? [String: Any]
    }

    static func writeConfig(_ plugIn: AudioObjectID, _ values: [String: Any]) throws {
        var address = AudioObjectPropertyAddress(configSelector)
        var plist = values as CFDictionary
        let status = withUnsafeMutablePointer(to: &plist) {
            AudioObjectSetPropertyData(plugIn, &address, 0, nil, UInt32(MemoryLayout<CFDictionary>.size), $0)
        }
        try check(status, "Configuring the ToneDown sync device")
    }

    /// Withdraws the device if a previous run left it published (e.g. after a
    /// crash, before the driver's own timeout fired).
    public static func withdrawLeftover() {
        guard let plugIn = plugIn() else { return }
        try? writeConfig(plugIn, ["active": false])
    }

    // MARK: Diagnostics

    /// Makes the driver timestamp loud onsets (test clicks) as apps present
    /// them to the sync device.
    public static func setProbe(_ enabled: Bool) {
        guard let plugIn = plugIn() else { return }
        try? writeConfig(plugIn, ["probe": enabled])
    }

    /// Host times (mach ticks) at which recent clicks reached the sync device.
    public static func probeClicks() -> [UInt64] {
        guard let plugIn = plugIn(), let clicks = readConfig(plugIn)?["clicks"] as? [NSNumber] else { return [] }
        return clicks.map(\.uint64Value)
    }

    /// The latency the driver currently reports, in seconds.
    public static func reportedLatency() -> Double? {
        guard let plugIn = plugIn(), let config = readConfig(plugIn),
              let frames = (config["latency"] as? NSNumber)?.doubleValue,
              let rate = (config["sampleRate"] as? NSNumber)?.doubleValue, rate > 0 else { return nil }
        return frames / rate
    }

    // MARK: Latency

    /// Time from a real device's output timestamp to the sound leaving the
    /// speaker: device latency plus the first output stream's latency.
    public static func speakerLatency(of device: AudioObjectID, sampleRate: Double) -> Double {
        Double(outputLatencyFrames(of: device)) / max(sampleRate, 1)
    }

    static func outputLatencyFrames(of device: AudioObjectID) -> Int {
        let scope = kAudioObjectPropertyScopeOutput
        let deviceLatency = (try? device.read(kAudioDevicePropertyLatency, scope: scope, default: UInt32(0))) ?? 0
        let stream = (try? device.streams(scope: scope).first.map {
            try $0.read(kAudioStreamPropertyLatency, default: UInt32(0))
        }) ?? nil
        return Int(deviceLatency) + Int(stream ?? 0)
    }

    // MARK: Instance

    /// The device ToneDown actually plays on.
    public let realDevice: AudioObjectID
    /// Called with a linear gain when the real device can't take the volume
    /// itself (e.g. HDMI or digital outputs). 1 otherwise.
    public var onSoftwareGain: (@Sendable (Float) -> Void)?

    private let plugIn: AudioObjectID
    private let queue = DispatchQueue(label: "dev.tonedown.sync")
    private var timer: DispatchSourceTimer?
    private var latencyFrames: Int = 0
    private var listeners: [PropertyListener] = []
    private var listenedDevice: AudioObjectID = .unknown
    private var lastVolume: Float32?
    private var lastMute: UInt32?
    public private(set) var sampleRate: Double = 48_000

    public init(realDevice: AudioObjectID) throws {
        guard let plugIn = Self.plugIn() else {
            throw CoreAudioError("Finding the ToneDown sync driver", kAudioHardwareBadObjectError)
        }
        self.plugIn = plugIn
        self.realDevice = realDevice
    }

    deinit { timer?.cancel() }

    /// Publishes the device with the given latency, matches the real device's
    /// sample rate and volume, and makes it the default output.
    public func activate(latencySeconds: Double) async throws {
        let realRate = (try? realDevice.nominalSampleRate()) ?? 48_000
        sampleRate = Self.supportedRates.contains(realRate) ? realRate : 48_000
        latencyFrames = Int((latencySeconds * sampleRate).rounded())
        try Self.writeConfig(plugIn, ["active": true, "latency": latencyFrames, "timeout": Self.heartbeatTimeout])

        guard let device = await waitForDevice() else {
            throw CoreAudioError("Publishing the ToneDown sync device", kAudioHardwareBadDeviceError)
        }
        if let rate = try? device.nominalSampleRate(), rate != sampleRate {
            var address = AudioObjectPropertyAddress(kAudioDevicePropertyNominalSampleRate)
            var value = sampleRate
            AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<Float64>.size), &value)
        }
        copyVolumeFromRealDevice(to: device)
        watchVolume(on: device)
        startHeartbeat()
        try makeDefault(device)
        Self.log.info("Sync device active: latency \(self.latencyFrames) frames at \(self.sampleRate) Hz")
    }

    /// Reports a new latency (e.g. after the delay changed).
    public func update(latencySeconds: Double) {
        queue.sync {
            latencyFrames = Int((latencySeconds * sampleRate).rounded())
            try? Self.writeConfig(plugIn, ["active": true, "latency": latencyFrames])
        }
    }

    /// Hands the default output back to the real device without withdrawing
    /// the sync device (used while a call is in progress).
    public func stepAside() {
        if let device = Self.device(), (try? AudioObjectID.defaultOutputDevice()) == device {
            setDefault(realDevice)
        }
    }

    /// Makes the sync device the default output again after `stepAside`.
    public func resume() {
        if let device = Self.device() { try? makeDefault(device) }
    }

    public var isActiveDefault: Bool {
        guard let device = Self.device() else { return false }
        return (try? AudioObjectID.defaultOutputDevice()) == device
    }

    /// Restores the real device as the default output and withdraws the device.
    public func deactivate() {
        timer?.cancel()
        timer = nil
        queue.sync {
            listeners.removeAll()
            listenedDevice = .unknown
        }
        if let device = Self.device(), (try? AudioObjectID.defaultOutputDevice()) == device, realDevice.isAlive() {
            setDefault(realDevice)
        }
        try? Self.writeConfig(plugIn, ["active": false])
        onSoftwareGain?(1)
        Self.log.info("Sync device withdrawn")
    }

    // MARK: Private

    private func waitForDevice(timeout: Double = 2.0) async -> AudioObjectID? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let device = Self.device() { return device }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    private func makeDefault(_ device: AudioObjectID) throws {
        var address = AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        try check(AudioObjectSetPropertyData(.system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value),
                  "Making ToneDown the sound output")
    }

    private func setDefault(_ device: AudioObjectID) {
        var address = AudioObjectPropertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var value = device
        AudioObjectSetPropertyData(.system, &address, 0, nil, UInt32(MemoryLayout<AudioObjectID>.size), &value)
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.beat() }
        timer.resume()
        self.timer = timer
    }

    /// Runs on `queue`.
    private func beat() {
        try? Self.writeConfig(plugIn, ["active": true, "latency": latencyFrames, "timeout": Self.heartbeatTimeout])
        // The device gets a new object ID whenever it is re-published.
        if let device = Self.device(), device != listenedDevice {
            watchVolume(on: device, onQueue: true)
        }
    }

    // MARK: Volume

    private func copyVolumeFromRealDevice(to device: AudioObjectID) {
        let volume = realDevice.virtualMainVolume()
        let mute = realDevice.mute()
        if let volume { device.setVirtualMainVolume(volume) }
        if let mute { device.setMute(mute) }
        // The copy echoes back as a change on the sync device; it isn't one to pass on.
        queue.sync {
            if let volume { lastVolume = device.virtualMainVolume() ?? volume }
            if let mute { lastMute = mute }
        }
    }

    private func watchVolume(on device: AudioObjectID, onQueue: Bool = false) {
        if onQueue {
            installVolumeListeners(on: device)
        } else {
            queue.sync { installVolumeListeners(on: device) }
        }
    }

    /// Runs on `queue`.
    private func installVolumeListeners(on device: AudioObjectID) {
        listeners.removeAll()
        listenedDevice = device
        let handler: @Sendable () -> Void = { [weak self] in self?.mirrorVolume() }
        for selector in [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyMute] {
            if let listener = PropertyListener(object: device, selector: selector, scope: kAudioObjectPropertyScopeOutput,
                                               queue: queue, handler: handler) {
                listeners.append(listener)
            }
        }
    }

    /// Volume keys act on the sync device (it's the default output); pass the
    /// change on to the speakers. Runs on `queue`.
    private func mirrorVolume() {
        // A device that is being withdrawn or re-published can't be read.
        // Never guess: a guess of full volume would blast the speakers.
        guard let device = Self.device(), let volume = device.virtualMainVolume() else { return }
        if volume != lastVolume {
            lastVolume = volume
            if realDevice.canSetVirtualMainVolume { realDevice.setVirtualMainVolume(volume) }
        }
        if let mute = device.mute().map({ $0 != 0 ? UInt32(1) : 0 }), mute != lastMute {
            lastMute = mute
            if realDevice.canSetMute { realDevice.setMute(mute) }
        }
        let muted = (lastMute ?? 0) != 0
        // Devices without hardware volume get it in software.
        if !realDevice.canSetVirtualMainVolume || (muted && !realDevice.canSetMute) {
            onSoftwareGain?(muted ? 0 : volume * volume)
        } else {
            onSoftwareGain?(1)
        }
    }
}

// MARK: - Helpers

extension AudioObjectID {
    /// Looks up an object by a string key (UID or bundle ID) on the system object.
    static func translate(_ selector: AudioObjectPropertySelector, _ key: String) -> AudioObjectID {
        var address = AudioObjectPropertyAddress(selector)
        var qualifier = key as CFString
        var result = AudioObjectID.unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &qualifier) {
            AudioObjectGetPropertyData(.system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &result)
        }
        return status == noErr ? result : .unknown
    }

    func virtualMainVolume() -> Float32? {
        try? read(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput,
                  default: Float32(0))
    }

    var canSetVirtualMainVolume: Bool {
        isSettable(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
    }

    func setVirtualMainVolume(_ value: Float32) {
        var address = AudioObjectPropertyAddress(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                 kAudioObjectPropertyScopeOutput)
        var v = value
        AudioObjectSetPropertyData(self, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &v)
    }

    func mute() -> UInt32? {
        try? read(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, default: UInt32(0))
    }

    var canSetMute: Bool { isSettable(kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput) }

    func setMute(_ value: UInt32) {
        var address = AudioObjectPropertyAddress(kAudioDevicePropertyMute, kAudioObjectPropertyScopeOutput)
        var v = value
        AudioObjectSetPropertyData(self, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v)
    }

    func isSettable(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> Bool {
        var address = AudioObjectPropertyAddress(selector, scope)
        guard AudioObjectHasProperty(self, &address) else { return false }
        var settable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(self, &address, &settable) == noErr && settable.boolValue
    }
}
