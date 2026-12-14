import AVFoundation
import CoreAudio
import Foundation

/// Records what one process plays (used by the app's self-test to capture
/// ToneDown's own output, i.e. exactly what the listener hears).
public final class ProcessRecorder: @unchecked Sendable {
    private var tapID: AudioObjectID = .unknown
    private var aggregateID: AudioObjectID = .unknown
    private var procID: AudioDeviceIOProcID?
    private let storage: UnsafeMutablePointer<Float>
    private let capacityFrames: Int
    private let written = UnsafeMutablePointer<Int>.allocate(capacity: 1)
    public let sampleRate: Double

    /// `clockDevice` drives the recording; pass the device ToneDown plays on
    /// (the default output may be ToneDown's own sync device).
    public init(pid: pid_t, maxSeconds: Double, clockDevice: AudioObjectID? = nil) throws {
        let process = try AudioObjectID.processObject(for: pid)
        let description = CATapDescription(stereoMixdownOfProcesses: [process])
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID.unknown
        try check(AudioHardwareCreateProcessTap(description, &tap), "Creating the recording tap")
        tapID = tap

        let output = try clockDevice ?? AudioObjectID.defaultOutputDevice()
        let outputUID = try output.deviceUID()
        let aggregateDescription: [String: Any] = [
            kAudioAggregateDeviceNameKey: "ToneDown Recorder",
            kAudioAggregateDeviceUIDKey: "dev.tonedown.recorder.\(UUID().uuidString)",
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: description.uuid.uuidString]],
        ]
        var aggregate = AudioObjectID.unknown
        try check(AudioHardwareCreateAggregateDevice(aggregateDescription as CFDictionary, &aggregate),
                  "Creating the recording device")
        aggregateID = aggregate
        sampleRate = try aggregate.nominalSampleRate()
        capacityFrames = Int(sampleRate * maxSeconds)
        storage = .allocate(capacity: capacityFrames * 2)
        storage.initialize(repeating: 0, count: capacityFrames * 2)
        written.initialize(to: 0)
    }

    deinit {
        stop()
        if aggregateID.isValid { AudioHardwareDestroyAggregateDevice(aggregateID) }
        if tapID.isValid { AudioHardwareDestroyProcessTap(tapID) }
        storage.deallocate()
        written.deallocate()
    }

    public func start() throws {
        let storage = self.storage, written = self.written, capacity = capacityFrames
        let inputStreams = (try? aggregateID.streams(scope: kAudioObjectPropertyScopeInput).count) ?? 1
        let tapIndex = max(0, inputStreams - 1)
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, nil) { _, input, _, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard list.count > tapIndex, let data = list[tapIndex].mData else { return }
            let channels = Int(list[tapIndex].mNumberChannels)
            guard channels > 0 else { return }
            let frames = Int(list[tapIndex].mDataByteSize) / (4 * channels)
            let samples = data.assumingMemoryBound(to: Float.self)
            var position = written.pointee
            for i in 0..<frames where position < capacity {
                storage[2 * position] = samples[i * channels]
                storage[2 * position + 1] = samples[i * channels + (channels > 1 ? 1 : 0)]
                position += 1
            }
            written.pointee = position
        }, "Creating the recording callback")
        procID = proc
        try check(AudioDeviceStart(aggregateID, proc), "Starting the recording")
    }

    public func stop() {
        guard let proc = procID else { return }
        AudioDeviceStop(aggregateID, proc)
        AudioDeviceDestroyIOProcID(aggregateID, proc)
        procID = nil
    }

    /// Writes the recording as 16-bit stereo WAV.
    public func write(to url: URL) throws {
        let frames = written.pointee
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 2, interleaved: true)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 1)))!
        buffer.frameLength = AVAudioFrameCount(frames)
        buffer.floatChannelData![0].update(from: storage, count: frames * 2)
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate,
                                       AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: true)
        try file.write(from: buffer)
    }

    public var recordedSeconds: Double { Double(written.pointee) / sampleRate }
}
