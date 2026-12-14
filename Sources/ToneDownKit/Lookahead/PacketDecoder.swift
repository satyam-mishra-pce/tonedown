import AudioToolbox
import Foundation

/// Decodes compressed audio packets (AAC, HE-AAC, xHE-AAC, Opus) with
/// AudioToolbox, straight to mono Float32 at the recognizer's 16 kHz.
///
/// Packets must come in presentation order. The caller resets the decoder at
/// discontinuities (a seek makes the player append another part of the title).
final class PacketDecoder {
    static let outputRate = 16_000.0

    let config: AudioTrackConfig
    private var converter: AudioConverterRef?
    private let channels: Int
    private let state: InputState
    private var output: [Float]

    /// Packets handed to the converter's input callback.
    private final class InputState {
        var packets: [EncodedPacket] = []
        var index = 0
        var bytes = UnsafeMutableRawPointer.allocate(byteCount: 1 << 16, alignment: 16)
        var capacity = 1 << 16
        let description = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

        deinit {
            bytes.deallocate()
            description.deallocate()
        }
    }

    /// Status the input callback returns when it has no packet right now (not end of stream).
    private static let noDataNow: OSStatus = 0x6E6D_646E   // 'nmdn'

    init(config: AudioTrackConfig) throws {
        self.config = config
        state = InputState()

        var input = AudioStreamBasicDescription()
        switch config.codec {
        case .aac(let type):
            input.mFormatID = switch type {
            case 42: kAudioFormatMPEGD_USAC
            case 5: kAudioFormatMPEG4AAC_HE
            case 29: kAudioFormatMPEG4AAC_HE_V2
            default: kAudioFormatMPEG4AAC
            }
        case .opus:
            input.mFormatID = kAudioFormatOpus
        case .unsupported(let name):
            throw DemuxError("Can't decode \(name) audio")
        }
        if config.encrypted { throw DemuxError("The audio is encrypted") }

        var lastStatus: OSStatus = noErr
        var made: (AudioConverterRef, Int)?
        for cookie in Self.cookieCandidates(for: config) {
            var format = input
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let infoStatus = cookie.withUnsafeBytes {
                AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, UInt32($0.count), $0.baseAddress, &size, &format)
            }
            if infoStatus != noErr || format.mSampleRate == 0 || format.mChannelsPerFrame == 0 {
                format = input
                format.mSampleRate = config.sampleRate
                format.mChannelsPerFrame = UInt32(max(config.channels, 1))
                format.mFramesPerPacket = config.codec == .opus ? 960 : (input.mFormatID == kAudioFormatMPEGD_USAC ? 2048 : 1024)
            }
            let outChannels = Int(format.mChannelsPerFrame)
            var out = AudioStreamBasicDescription(
                mSampleRate: Self.outputRate, mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(4 * outChannels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * outChannels),
                mChannelsPerFrame: UInt32(outChannels), mBitsPerChannel: 32, mReserved: 0)
            var ref: AudioConverterRef?
            lastStatus = AudioConverterNew(&format, &out, &ref)
            guard lastStatus == noErr, let ref else { continue }
            if !cookie.isEmpty {
                lastStatus = cookie.withUnsafeBytes {
                    AudioConverterSetProperty(ref, kAudioConverterDecompressionMagicCookie, UInt32($0.count), $0.baseAddress!)
                }
                if lastStatus != noErr {
                    AudioConverterDispose(ref)
                    continue
                }
            }
            made = (ref, outChannels)
            break
        }
        guard let (ref, outChannels) = made else {
            throw DemuxError("AudioToolbox can't decode \(config.summary) (error \(lastStatus))")
        }
        converter = ref
        channels = outChannels
        output = [Float](repeating: 0, count: 16_384 * outChannels)
    }

    deinit {
        if let converter { AudioConverterDispose(converter) }
    }

    /// Clears decoder state (call at a discontinuity).
    func reset() {
        if let converter { AudioConverterReset(converter) }
        state.packets.removeAll()
        state.index = 0
    }

    /// Decodes packets and returns the mono 16 kHz samples they produced so far.
    func decode(_ packets: [EncodedPacket]) throws -> [Float] {
        guard let converter, !packets.isEmpty else { return [] }
        state.packets = packets
        state.index = 0
        var mono: [Float] = []
        mono.reserveCapacity(packets.count * 400)
        let channels = self.channels
        let outputFrames = output.count / channels

        while true {
            var frames = UInt32(outputFrames)
            let status: OSStatus = output.withUnsafeMutableBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(
                    mNumberChannels: UInt32(channels), mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
                return AudioConverterFillComplexBuffer(converter, Self.inputProc,
                                                       Unmanaged.passUnretained(state).toOpaque(), &frames, &list, nil)
            }
            if frames > 0 {
                let n = Int(frames)
                if channels == 1 {
                    mono.append(contentsOf: output[0..<n])
                } else {
                    let scale = 1 / Float(channels)
                    for i in 0..<n {
                        var sum: Float = 0
                        for c in 0..<channels { sum += output[i * channels + c] }
                        mono.append(sum * scale)
                    }
                }
            }
            if status == Self.noDataNow || (status == noErr && frames == 0) { break }
            if status != noErr {
                throw DemuxError("Decoding \(config.summary) failed (error \(status))")
            }
        }
        state.packets.removeAll()
        return mono
    }

    private static let inputProc: AudioConverterComplexInputDataProc = { _, ioPackets, ioData, outDescription, userData in
        let state = Unmanaged<InputState>.fromOpaque(userData!).takeUnretainedValue()
        guard state.index < state.packets.count else {
            ioPackets.pointee = 0
            return PacketDecoder.noDataNow
        }
        let packet = state.packets[state.index]
        state.index += 1
        if packet.data.count > state.capacity {
            state.bytes.deallocate()
            state.capacity = packet.data.count * 2
            state.bytes = UnsafeMutableRawPointer.allocate(byteCount: state.capacity, alignment: 16)
        }
        packet.data.copyBytes(to: state.bytes.assumingMemoryBound(to: UInt8.self), count: packet.data.count)
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mData = state.bytes
        ioData.pointee.mBuffers.mDataByteSize = UInt32(packet.data.count)
        ioData.pointee.mBuffers.mNumberChannels = 0
        state.description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                 mDataByteSize: UInt32(packet.data.count))
        outDescription?.pointee = state.description
        ioPackets.pointee = 1
        return noErr
    }

    // MARK: Magic cookies

    /// Cookie layouts to try, most likely first. AudioToolbox's AAC decoders
    /// take an MPEG-4 ES_Descriptor (the body of an `esds` box); some builds
    /// also accept the bare AudioSpecificConfig.
    static func cookieCandidates(for config: AudioTrackConfig) -> [Data] {
        switch config.codec {
        case .aac:
            return [esDescriptor(audioSpecificConfig: config.decoderConfig), config.decoderConfig]
        case .opus:
            return [config.decoderConfig, Data()]
        case .unsupported:
            return []
        }
    }

    /// Wraps an AudioSpecificConfig in an ES_Descriptor.
    static func esDescriptor(audioSpecificConfig asc: Data) -> Data {
        func descriptor(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
            var length = body.count
            var sizeBytes: [UInt8] = [UInt8(length & 0x7F)]
            length >>= 7
            while length > 0 {
                sizeBytes.insert(UInt8(length & 0x7F) | 0x80, at: 0)
                length >>= 7
            }
            return [tag] + sizeBytes + body
        }
        let specific = descriptor(0x05, Array(asc))
        let decoderConfig = descriptor(0x04, [0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] + specific)
        let sl = descriptor(0x06, [0x02])
        return Data(descriptor(0x03, [0, 0, 0] + decoderConfig + sl))
    }
}
