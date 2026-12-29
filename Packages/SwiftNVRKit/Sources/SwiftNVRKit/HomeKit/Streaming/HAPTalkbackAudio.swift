import AudioToolbox
import Foundation

/// Converts HomeKit talkback audio into camera-ready G.711 μ-law payloads.
///
/// When the user holds Talk in the Home app, the controller sends Opus RTP packets (16 or 24 kHz
/// mono, 20 ms each) over SRTP to the accessory's live-stream audio port. Camera backchannels
/// (ONVIF Profile T, e.g. Reolink doorbells) want 8 kHz PCMU. This class decodes Opus with
/// AudioToolbox at its native rate, decimates to 8 kHz and μ-law encodes, returning the raw
/// payload bytes for one RTP packet (160 bytes per 20 ms frame).
public final class HAPTalkbackAudio: @unchecked Sendable {
    public static let outputSampleRate = 8_000
    /// Supported HomeKit talkback sample rates.
    public static let supportedInputSampleRates = [8_000, 16_000, 24_000, 48_000]
    /// Sentinel returned from the input callback when no packet is pending; AudioConverter treats
    /// `noErr` with zero packets as end-of-stream and would stop accepting new input.
    private static let needMoreInputStatus: OSStatus = -12345

    public let inputSampleRate: Int
    public let channels: Int
    public let packetTimeMs: Int
    /// Input frames per packet (e.g. 320 at 16 kHz for 20 ms).
    public let inputFramesPerPacket: Int
    private var decimationFactor: Int { max(1, inputSampleRate / Self.outputSampleRate) }

    private let lock = NSLock()
    private var converter: AudioConverterRef?
    private var inputData: NSMutableData?
    private var inputConsumed = true
    private var pendingPCM: [Int16] = []
    private let packetDescription: UnsafeMutablePointer<AudioStreamPacketDescription>

    /// Creates a converter for HomeKit Opus talkback at `sampleRate`/`channels`. Returns nil when
    /// AudioToolbox cannot build an Opus decoder for the format.
    public init?(sampleRate: Int, channels: Int = 1, packetTimeMs: Int = 20) {
        guard Self.supportedInputSampleRates.contains(sampleRate),
              channels == 1 || channels == 2,
              packetTimeMs > 0, packetTimeMs <= 120,
              sampleRate % Self.outputSampleRate == 0 || sampleRate == Self.outputSampleRate else { return nil }
        let framesPerPacket = max(1, sampleRate * packetTimeMs / 1000)
        guard let created = Self.makeConverter(
            sampleRate: sampleRate,
            channels: channels,
            framesPerPacket: framesPerPacket
        ) else {
            return nil
        }
        self.inputSampleRate = sampleRate
        self.channels = channels
        self.packetTimeMs = packetTimeMs
        self.inputFramesPerPacket = framesPerPacket
        self.converter = created
        self.packetDescription = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)
    }

    deinit {
        if let converter {
            AudioConverterDispose(converter)
        }
        packetDescription.deallocate()
    }

    private static func makeConverter(sampleRate: Int, channels: Int, framesPerPacket: Int) -> AudioConverterRef? {
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0,
            mReserved: 0
        )
        // Decode at the Opus rate (no sample-rate conversion inside AudioConverter, which would
        // prime and starve when fed one packet per call); downsampling to 8 kHz happens below.
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var created: AudioConverterRef?
        guard AudioConverterNew(&input, &output, &created) == noErr, let created else { return nil }
        // CoreAudio's Opus decoder needs the codec cookie captured from an AudioToolbox Opus
        // encoder with the same sample rate/channel layout.
        if let cookie = HAPAudioEncoder(codec: .opus, sampleRate: sampleRate, channels: channels)?.magicCookie,
           !cookie.isEmpty {
            let status = cookie.withUnsafeBytes { raw -> OSStatus in
                guard let base = raw.baseAddress else { return -1 }
                return AudioConverterSetProperty(
                    created,
                    kAudioConverterDecompressionMagicCookie,
                    UInt32(cookie.count),
                    base
                )
            }
            if status != noErr {
                AudioConverterDispose(created)
                return nil
            }
        }
        return created
    }

    /// Decodes one Opus packet and returns G.711 μ-law bytes (PCMU 8 kHz) ready for RTP.
    public func transcode(opusPacket: Data) -> Data? {
        guard !opusPacket.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard let converter else { return nil }
        inputData = NSMutableData(data: opusPacket)
        inputConsumed = false
        defer {
            inputData = nil
            inputConsumed = true
        }

        var decoded: [Int16] = []
        // Request exactly one packet worth of output frames so the converter never needs a
        // second input packet from the callback within one fill call.
        let capacity = max(inputFramesPerPacket, 480)
        var output = [Int16](repeating: 0, count: capacity)
        for _ in 0..<4 {
            var ioPackets = UInt32(capacity)
            let (status, frames) = output.withUnsafeMutableBytes { raw -> (OSStatus, Int) in
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 1,
                        mDataByteSize: UInt32(raw.count),
                        mData: raw.baseAddress
                    )
                )
                let status = AudioConverterFillComplexBuffer(
                    converter,
                    hapTalkbackInputProc,
                    Unmanaged.passUnretained(self).toOpaque(),
                    &ioPackets,
                    &bufferList,
                    nil
                )
                return (status, Int(ioPackets))
            }
            if frames > 0 {
                decoded.append(contentsOf: output[0..<min(frames, capacity)])
            }
            if status == Self.needMoreInputStatus || status != noErr || frames == 0 {
                break
            }
            if decoded.count >= inputFramesPerPacket { break }
        }
        if !decoded.isEmpty {
            pendingPCM.append(contentsOf: decoded)
        }
        let factor = decimationFactor
        let outputCount = pendingPCM.count / factor
        guard outputCount > 0 else { return nil }
        var resampled = [Int16](repeating: 0, count: outputCount)
        for index in 0..<outputCount {
            let base = index * factor
            if factor == 1 {
                resampled[index] = pendingPCM[base]
            } else {
                var sum = 0
                for offset in 0..<factor {
                    sum += Int(pendingPCM[base + offset])
                }
                resampled[index] = Int16(clamping: sum / factor)
            }
        }
        pendingPCM.removeFirst(outputCount * factor)
        return G711Encoder.encodeMuLaw(resampled)
    }

    fileprivate func provideInput(
        ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
        ioData: UnsafeMutablePointer<AudioBufferList>,
        outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?
    ) -> OSStatus {
        guard !inputConsumed, let data = inputData else {
            ioNumberDataPackets.pointee = 0
            // Returning noErr with zero packets puts AudioConverter into end-of-stream mode, after
            // which it stops accepting new packets. Use a sentinel to mean "need more input".
            return Self.needMoreInputStatus
        }
        inputConsumed = true
        ioNumberDataPackets.pointee = 1
        ioData.pointee.mNumberBuffers = 1
        ioData.pointee.mBuffers.mNumberChannels = UInt32(channels)
        ioData.pointee.mBuffers.mDataByteSize = UInt32(data.length)
        ioData.pointee.mBuffers.mData = data.mutableBytes
        packetDescription.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(data.length)
        )
        outDataPacketDescription?.pointee = packetDescription
        return noErr
    }
}

/// C input callback for `AudioConverterFillComplexBuffer`; forwards to the decoder instance.
private func hapTalkbackInputProc(
    _ converter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else { return noErr }
    let audio = Unmanaged<HAPTalkbackAudio>.fromOpaque(inUserData).takeUnretainedValue()
    return audio.provideInput(
        ioNumberDataPackets: ioNumberDataPackets,
        ioData: ioData,
        outDataPacketDescription: outDataPacketDescription
    )
}
