import CoreAudio
import Foundation

/// Captures system audio with a Core Audio process tap and plays it back,
/// delayed and censored, on the current output device.
///
/// The tap mutes every other app's output while ToneDown reads it
/// (`mutedWhenTapped`), so the user only hears ToneDown's processed copy. Tap
/// and output device live in one private aggregate device driven by a single
/// IOProc, so capture and playback share a clock and can never drift.
/// If ToneDown stops or crashes, the tap goes away and audio returns to normal.
///
/// With `passThroughExcluded`, a second tap captures the excluded apps (calls,
/// VoiceOver) and plays them immediately. That's needed when the default output
/// is ToneDown's sync device, which discards whatever apps play into it.
public final class TapPlaybackSession: @unchecked Sendable {
    public struct Info: Sendable, Equatable {
        public var outputDeviceName: String
        public var outputDeviceUID: String
        public var sampleRate: Double
        public var tapFormat: String
        public var outputChannels: Int
        public var inputStreams: Int
        public var tapBufferIndex: Int
        public var excludedProcessCount: Int

        public init(outputDeviceName: String, outputDeviceUID: String, sampleRate: Double, tapFormat: String,
                    outputChannels: Int, inputStreams: Int, tapBufferIndex: Int, excludedProcessCount: Int) {
            self.outputDeviceName = outputDeviceName
            self.outputDeviceUID = outputDeviceUID
            self.sampleRate = sampleRate
            self.tapFormat = tapFormat
            self.outputChannels = outputChannels
            self.inputStreams = inputStreams
            self.tapBufferIndex = tapBufferIndex
            self.excludedProcessCount = excludedProcessCount
        }
    }

    private static let log = Log("audio")

    public let info: Info
    public let outputDevice: AudioObjectID

    private var tapID: AudioObjectID = .unknown
    private var directTapID: AudioObjectID = .unknown
    private var aggregateID: AudioObjectID = .unknown
    private var procID: AudioDeviceIOProcID?
    private var running = false
    private let tapBufferIndex: UInt32
    private let directBufferIndex: UInt32?
    private let inputStreamCount: Int
    private let firstTapStream: Int
    private let ownProcess: AudioObjectID
    private let excludedBundleIDs: [String]
    private let description: CATapDescription
    private let directDescription: CATapDescription?
    private var currentExclusions: [AudioObjectID]
    /// Processes (with their child processes) taken off the delayed path at
    /// runtime. Main thread only.
    private var bypassRoots: Set<pid_t> = []
    private var processListener: PropertyListener?
    /// Host ticks from an IO cycle's input time to its output time (written by
    /// the IO thread, read for latency estimates).
    private let ioGapTicks: UnsafeMutablePointer<UInt64>
    /// Diagnostics: [0] enabled, [1] count, [2...] host times at which loud
    /// onsets (test clicks) left for the speaker. Written by the IO thread.
    private let probe: UnsafeMutablePointer<UInt64>
    private static let probeSlots = 64

    /// Builds the taps and aggregate device. Audio is not touched until `start`.
    public init(outputDevice: AudioObjectID, excludedBundleIDs: [String], passThroughExcluded: Bool = false) throws {
        self.outputDevice = outputDevice
        let outputUID = try outputDevice.deviceUID()

        // 1. A global stereo tap of every process except ToneDown itself (so the
        //    censored copy we play is neither re-captured nor muted) and the
        //    apps the user excluded.
        guard let me = try? AudioObjectID.processObject(for: getpid()), me.isValid else {
            throw CoreAudioError("Excluding ToneDown from its own tap", kAudioHardwareUnknownPropertyError)
        }
        ownProcess = me
        self.excludedBundleIDs = excludedBundleIDs
        let excludedProcesses = Self.excludedProcesses(own: me, bundleIDs: excludedBundleIDs)
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: excludedProcesses)
        description.name = "ToneDown"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped
        self.description = description
        currentExclusions = excludedProcesses

        var tap = AudioObjectID.unknown
        try check(AudioHardwareCreateProcessTap(description, &tap), "Creating the system audio tap")
        tapID = tap

        // 2. Optionally, the excluded apps on their own, played without delay.
        if passThroughExcluded {
            let direct = CATapDescription(stereoMixdownOfProcesses: excludedProcesses.filter { $0 != me })
            direct.name = "ToneDown pass-through"
            direct.uuid = UUID()
            direct.isPrivate = true
            direct.muteBehavior = .mutedWhenTapped
            directDescription = direct
            var directTap = AudioObjectID.unknown
            do {
                try check(AudioHardwareCreateProcessTap(direct, &directTap), "Creating the pass-through tap")
            } catch {
                AudioHardwareDestroyProcessTap(tap)
                throw error
            }
            directTapID = directTap
        } else {
            directDescription = nil
        }

        do {
            let tapFormat = try tap.read(kAudioTapPropertyFormat, default: AudioStreamBasicDescription())

            // 3. Private aggregate: the output device is the clock master and
            //    the destination; the taps are resampled onto its clock.
            var taps: [[String: Any]] = [[kAudioSubTapDriftCompensationKey: true,
                                          kAudioSubTapUIDKey: description.uuid.uuidString]]
            if let directDescription {
                taps.append([kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: directDescription.uuid.uuidString])
            }
            let aggregateDescription: [String: Any] = [
                kAudioAggregateDeviceNameKey: "ToneDown",
                kAudioAggregateDeviceUIDKey: "dev.tonedown.aggregate.\(UUID().uuidString)",
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: taps,
            ]
            var aggregate = AudioObjectID.unknown
            try check(AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate),
                      "Creating the ToneDown aggregate device")
            aggregateID = aggregate

            let sampleRate = try aggregate.nominalSampleRate()
            let inputStreams = try aggregate.streams(scope: kAudioObjectPropertyScopeInput)
            let outputStreams = try aggregate.streams(scope: kAudioObjectPropertyScopeOutput)
            let deviceInputStreams = (try? outputDevice.streams(scope: kAudioObjectPropertyScopeInput)) ?? []

            let tapCount = taps.count
            guard inputStreams.count >= tapCount else {
                throw CoreAudioError("The aggregate device exposed no tap stream", kAudioHardwareBadStreamError)
            }
            guard !outputStreams.isEmpty else {
                throw CoreAudioError("\(outputDevice.name()) has no output streams", kAudioHardwareBadStreamError)
            }

            var outputChannels = 0
            for stream in outputStreams {
                let format = try stream.streamVirtualFormat()
                guard format.isFloat32 else {
                    throw CoreAudioError("Output stream format \(format.summary) is not Float32",
                                         kAudioDeviceUnsupportedFormatError)
                }
                outputChannels += Int(format.mChannelsPerFrame)
            }

            // Taps are appended after the sub-device's own input streams, in
            // tap-list order. Buffer indices follow stream layout: one buffer
            // per interleaved stream, one per channel otherwise.
            let firstTap = min(deviceInputStreams.count, inputStreams.count - tapCount)
            var bufferIndex = 0
            var tapBuffers: [Int] = []
            var tapStreamFormat = AudioStreamBasicDescription()
            for (index, stream) in inputStreams.enumerated() {
                let format = try stream.streamVirtualFormat()
                if index >= firstTap && tapBuffers.count < tapCount {
                    guard format.isFloat32 else {
                        throw CoreAudioError("Tap stream format \(format.summary) is not Float32",
                                             kAudioDeviceUnsupportedFormatError)
                    }
                    if tapBuffers.isEmpty { tapStreamFormat = format }
                    tapBuffers.append(bufferIndex)
                }
                let interleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
                bufferIndex += interleaved ? 1 : Int(max(1, format.mChannelsPerFrame))
            }

            firstTapStream = firstTap
            tapBufferIndex = UInt32(tapBuffers[0])
            directBufferIndex = tapBuffers.count > 1 ? UInt32(tapBuffers[1]) : nil
            inputStreamCount = inputStreams.count
            let buffer = (try? aggregate.read(kAudioDevicePropertyBufferFrameSize, default: UInt32(512))) ?? 512
            let inSafety = (try? aggregate.read(kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeInput,
                                                default: UInt32(0))) ?? 0
            let outSafety = (try? aggregate.read(kAudioDevicePropertySafetyOffset, scope: kAudioObjectPropertyScopeOutput,
                                                 default: UInt32(0))) ?? 0
            ioCycleSeconds = Double(2 * buffer + inSafety + outSafety) / sampleRate
            ioGapTicks = .allocate(capacity: 1)
            ioGapTicks.initialize(to: 0)
            probe = .allocate(capacity: 2 + Self.probeSlots + 4)
            probe.initialize(repeating: 0, count: 2 + Self.probeSlots + 4)
            info = Info(outputDeviceName: outputDevice.name(),
                        outputDeviceUID: outputUID,
                        sampleRate: sampleRate,
                        tapFormat: tapStreamFormat.summary + " (tap \(tapFormat.summary))",
                        outputChannels: outputChannels,
                        inputStreams: inputStreams.count,
                        tapBufferIndex: tapBuffers[0],
                        excludedProcessCount: excludedProcesses.count)
            Self.log.info("Tap session ready: \(String(describing: self.info), privacy: .public)")
        } catch {
            if aggregateID.isValid { AudioHardwareDestroyAggregateDevice(aggregateID) }
            if directTapID.isValid { AudioHardwareDestroyProcessTap(directTapID) }
            AudioHardwareDestroyProcessTap(tapID)
            throw error
        }
    }

    deinit {
        stop()
        if aggregateID.isValid { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if directTapID.isValid { AudioHardwareDestroyProcessTap(directTapID) }
        if tapID.isValid { AudioHardwareDestroyProcessTap(tapID) }
        ioGapTicks.deallocate()
        probe.deallocate()
    }

    /// Starts capture + playback. From this point other apps are muted and
    /// heard only through `core` (after its delay).
    public func start(core: CensorCore) throws {
        guard !running else { return }
        precondition(core.sampleRate == info.sampleRate, "Core sample rate must match the device")

        let tapIndex = tapBufferIndex
        let directIndex = directBufferIndex
        let gap = ioGapTicks
        let probe = self.probe
        let slots = UInt64(Self.probeSlots)
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticksPerSecond = 1e9 * Double(timebase.denom) / Double(timebase.numer)
        let ticksPerFrame = ticksPerSecond / info.sampleRate
        let quietTicks = UInt64(0.3 * ticksPerSecond)
        var lastLoud: UInt64 = 0
        let timesSlot = 2 + Self.probeSlots
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil) { now, input, inputTime, output, outputTime in
            core.write(input, firstBuffer: tapIndex)
            if let directIndex {
                core.render(output, mixing: input, directBuffer: directIndex)
            } else {
                core.render(output)
            }
            let inHost = inputTime.pointee.mHostTime, outHost = outputTime.pointee.mHostTime
            if outHost > inHost { gap.pointee = outHost - inHost }
            if probe[0] != 0 {
                probe[timesSlot] = now.pointee.mHostTime
                probe[timesSlot + 1] = inHost
                probe[timesSlot + 2] = outHost
                probe[timesSlot + 3] = UInt64(inputTime.pointee.mFlags.rawValue) << 32 | UInt64(outputTime.pointee.mFlags.rawValue)
            }
            if probe[0] != 0, output.pointee.mNumberBuffers > 0, let data = output.pointee.mBuffers.mData {
                let channels = Int(max(1, output.pointee.mBuffers.mNumberChannels))
                let frames = Int(output.pointee.mBuffers.mDataByteSize) / (4 * channels)
                let samples = data.assumingMemoryBound(to: Float.self)
                for i in 0..<frames where abs(samples[i * channels]) > 0.25 {
                    let host = outHost + UInt64(Double(i) * ticksPerFrame)
                    if host > lastLoud + quietTicks {
                        let n = probe[1]
                        probe[2 + Int(n % slots)] = host
                        probe[1] = n + 1
                    }
                    lastLoud = host
                    break
                }
            }
        }, "Creating the audio callback")
        guard let proc else { throw CoreAudioError("Creating the audio callback", kAudioHardwareUnspecifiedError) }
        procID = proc

        // Don't open the output device's own inputs (e.g. a Bluetooth headset
        // mic, which would force the headset into low-quality call mode).
        if firstTapStream > 0 { disableInputStreams(before: firstTapStream, proc: proc) }

        do {
            try check(AudioDeviceStart(aggregateID, proc), "Starting audio on \(info.outputDeviceName)")
        } catch {
            AudioDeviceDestroyIOProcID(aggregateID, proc)
            procID = nil
            throw error
        }
        running = true

        processListener = PropertyListener(object: .system, selector: kAudioHardwarePropertyProcessObjectList) {
            [weak self] in self?.refreshExclusions()
        }
    }

    public func stop() {
        processListener = nil
        guard let proc = procID else { return }
        AudioDeviceStop(aggregateID, proc)
        AudioDeviceDestroyIOProcID(aggregateID, proc)
        procID = nil
        running = false
    }

    // MARK: Latency

    /// Seconds from when an app's audio is presented to the sync device to
    /// when the speaker plays it, not counting the delay line. Measured with
    /// `--sync-test` + `tonedown-cli click`; independent of the app's IO buffer.
    public var pathLatencySeconds: Double {
        ioCycleSeconds + SyncOutput.speakerLatency(of: outputDevice, sampleRate: info.sampleRate) - Self.tapLead
    }

    /// The process tap hands audio over this long before the sync device's
    /// presentation time (measured: 8.2 ms, the same for 128- to 4096-frame
    /// client buffers).
    static let tapLead = 0.0082

    /// Input-to-output time of one IO cycle of the aggregate: two buffers plus
    /// both safety offsets. Known from its properties before IO starts.
    public let ioCycleSeconds: Double

    /// Input-to-output time of one IO cycle; 0 until the first cycle has run.
    public var ioGapSeconds: Double {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        return Double(ioGapTicks.pointee) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    // MARK: Diagnostics

    /// Timestamps loud onsets in ToneDown's output (for sync calibration).
    public var probeEnabled: Bool {
        get { probe[0] != 0 }
        set {
            if newValue && probe[0] == 0 { probe[1] = 0 }
            probe[0] = newValue ? 1 : 0
        }
    }

    /// The last IO cycle's (now, input, output) host times and the input and
    /// output timestamp flags, while probing.
    public var probeCycleTimes: (now: UInt64, input: UInt64, output: UInt64, flags: UInt64) {
        let base = 2 + Self.probeSlots
        return (probe[base], probe[base + 1], probe[base + 2], probe[base + 3])
    }

    /// Host times (mach ticks) at which recent clicks left for the speaker.
    public var probeClicks: [UInt64] {
        let count = Int(probe[1])
        return (max(0, count - Self.probeSlots)..<count).map { probe[2 + $0 % Self.probeSlots] }
    }

    // MARK: Excluded apps

    /// Whether an app still on the delayed path is playing sound (so dropping
    /// the delay line would cut it off).
    public var delayedAppIsPlaying: Bool {
        let excluded = Set(currentExclusions)
        return AudioObjectID.processObjects().contains { $0 != ownProcess && !excluded.contains($0) && $0.isRunningOutput }
    }

    /// Processes on the delayed path that are playing sound right now.
    public var playingProcessIDs: [pid_t] {
        let excluded = Set(currentExclusions)
        return AudioObjectID.processObjects().compactMap { process in
            guard process != ownProcess, !excluded.contains(process), process.isRunningOutput,
                  let pid = try? process.read(kAudioProcessPropertyPID, default: pid_t(0)), pid > 0 else { return nil }
            return pid
        }
    }

    /// Bundle IDs of the processes on the delayed path that are playing sound right now.
    public var playingBundleIDs: [String] {
        let excluded = Set(currentExclusions)
        return AudioObjectID.processObjects().compactMap { process in
            guard process != ownProcess, !excluded.contains(process), process.isRunningOutput,
                  let bundleID = try? process.readString(kAudioProcessPropertyBundleID), !bundleID.isEmpty else { return nil }
            return bundleID
        }
    }

    /// The audio processes currently excluded: ToneDown plus every process
    /// whose bundle ID is, or is a helper of, an excluded app.
    public var excludedProcesses: [AudioObjectID] { currentExclusions.filter { $0 != ownProcess } }

    /// ToneDown plus every audio process whose bundle ID is, or is a helper of,
    /// an excluded app ("com.google.Chrome" also covers "com.google.Chrome.helper"),
    /// plus every audio process that is, or is a child of, one of `roots`.
    static func excludedProcesses(own: AudioObjectID, bundleIDs: [String], roots: Set<pid_t> = []) -> [AudioObjectID] {
        let wanted = bundleIDs.map { $0.lowercased() }
        var result = [own]
        guard !wanted.isEmpty || !roots.isEmpty else { return result }
        for process in AudioObjectID.processObjects() where process != own {
            if !wanted.isEmpty, let bundleID = try? process.readString(kAudioProcessPropertyBundleID).lowercased(),
               !bundleID.isEmpty, wanted.contains(where: { bundleID == $0 || bundleID.hasPrefix($0 + ".") }) {
                result.append(process)
                continue
            }
            if !roots.isEmpty, let pid = try? process.read(kAudioProcessPropertyPID, default: pid_t(0)), pid > 0,
               ProcessTree.descends(pid, from: roots) {
                result.append(process)
            }
        }
        return result
    }

    /// Takes processes and their children off the delayed path while the
    /// session runs: a browser whose sound ToneDown already hears ahead through
    /// its extension. With picture sync they play through the pass-through tap.
    /// Call on the main thread.
    public func setBypass(roots: Set<pid_t>) {
        guard roots != bypassRoots else { return }
        bypassRoots = roots
        refreshExclusions()
    }

    /// Apps launch and quit while ToneDown runs; keep their exclusion current
    /// by updating the live taps (no audio interruption).
    private func refreshExclusions() {
        guard running else { return }
        let updated = Self.excludedProcesses(own: ownProcess, bundleIDs: excludedBundleIDs, roots: bypassRoots)
        guard Set(updated) != Set(currentExclusions) else { return }
        description.processes = updated
        guard Self.update(tap: tapID, with: description) else { return }
        currentExclusions = updated
        if let directDescription {
            directDescription.processes = updated.filter { $0 != ownProcess }
            _ = Self.update(tap: directTapID, with: directDescription)
        }
        Self.log.info("Updated tap exclusions: \(updated.count) process(es)")
    }

    private static func update(tap: AudioObjectID, with description: CATapDescription) -> Bool {
        var reference = Unmanaged.passUnretained(description).toOpaque()
        var address = AudioObjectPropertyAddress(kAudioTapPropertyDescription)
        let status = AudioObjectSetPropertyData(tap, &address, 0, nil,
                                                UInt32(MemoryLayout<UnsafeMutableRawPointer>.size), &reference)
        if status != noErr {
            log.error("Couldn't update a tap: \(CoreAudioError.describe(status), privacy: .public)")
        }
        return status == noErr
    }

    private func disableInputStreams(before tapIndex: Int, proc: AudioDeviceIOProcID) {
        // struct AudioHardwareIOProcStreamUsage { void *mIOProc; UInt32 mNumberStreams; UInt32 mStreamIsOn[]; }
        let count = inputStreamCount
        let headerSize = MemoryLayout<UnsafeMutableRawPointer>.size + MemoryLayout<UInt32>.size
        let size = headerSize + MemoryLayout<UInt32>.size * count
        let raw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { raw.deallocate() }
        raw.storeBytes(of: unsafeBitCast(proc, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        raw.storeBytes(of: UInt32(count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for index in 0..<count {
            raw.storeBytes(of: index < tapIndex ? 0 : 1,
                           toByteOffset: headerSize + index * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var address = AudioObjectPropertyAddress(kAudioDevicePropertyIOProcStreamUsage, kAudioObjectPropertyScopeInput)
        let status = AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(size), raw)
        if status != noErr {
            Self.log.error("Could not disable device input streams: \(CoreAudioError.describe(status), privacy: .public)")
        }
    }
}
