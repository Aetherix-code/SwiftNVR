import AudioToolbox
import CoreAudioTypes
import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Test helpers

/// Generates non-interleaved Float32 PCM chunks containing a sine tone.
private func makeToneChunks(
    sampleRate: Double,
    channels: Int,
    frameCount: Int,
    chunkFrames: Int,
    frequency: Double = 440,
    amplitude: Float = 0.25,
    startTimestamp: CMTime? = CMTime(value: 0, timescale: 1)
) -> [(chunk: AudioChunk, timestamp: CMTime?)] {
    var result: [(AudioChunk, CMTime?)] = []
    var sampleIndex = 0
    var remaining = frameCount
    while remaining > 0 {
        let frames = min(chunkFrames, remaining)
        let channelData: [Data] = (0..<channels).map { _ in
            var samples = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                samples[i] = amplitude * Float(sin(Double(sampleIndex + i) * 2 * .pi * frequency / sampleRate))
            }
            return samples.withUnsafeBufferPointer { Data(buffer: $0) }
        }
        let chunk = AudioChunk(sampleRate: sampleRate, channels: channelData, frameCount: frames)
        let timestamp = startTimestamp.map { start in
            CMTimeAdd(start, CMTime(value: CMTimeValue(sampleIndex), timescale: CMTimeScale(sampleRate)))
        }
        result.append((chunk, timestamp))
        sampleIndex += frames
        remaining -= frames
    }
    return result
}

/// Decodes encoded frames with AudioToolbox to verify the encoder output is valid and audible.
private final class TestAudioDecodeState {
    let packets: [Data]
    let cookie: Data
    let channels: Int
    var index = 0
    var retained: [UnsafeMutableRawPointer] = []
    let packetDescription = UnsafeMutablePointer<AudioStreamPacketDescription>.allocate(capacity: 1)

    init(packets: [Data], cookie: Data, channels: Int) {
        self.packets = packets
        self.cookie = cookie
        self.channels = channels
        packetDescription.initialize(to: AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: 0))
    }

    deinit {
        packetDescription.deallocate()
        retained.forEach { $0.deallocate() }
    }
}

private func testAudioDecodeCallback(
    _ converter: AudioConverterRef,
    _ ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    _ ioData: UnsafeMutablePointer<AudioBufferList>,
    _ outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    _ inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let inUserData else { return noErr }
    let state = Unmanaged<TestAudioDecodeState>.fromOpaque(inUserData).takeUnretainedValue()
    guard state.index < state.packets.count else {
        ioNumberDataPackets.pointee = 0
        return noErr
    }
    let packet = state.packets[state.index]
    state.index += 1
    ioNumberDataPackets.pointee = 1
    ioData.pointee.mNumberBuffers = 1
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    buffers[0].mNumberChannels = 1
    buffers[0].mDataByteSize = UInt32(packet.count)
    let copy = UnsafeMutableRawPointer.allocate(byteCount: packet.count, alignment: 1)
    packet.copyBytes(to: copy.assumingMemoryBound(to: UInt8.self), count: packet.count)
    state.retained.append(copy)
    buffers[0].mData = copy
    state.packetDescription.pointee.mStartOffset = 0
    state.packetDescription.pointee.mVariableFramesInPacket = 0
    state.packetDescription.pointee.mDataByteSize = UInt32(packet.count)
    outDataPacketDescription?.pointee = state.packetDescription
    return noErr
}

/// Decodes raw Opus / AAC-ELD packets using AudioToolbox and returns total decoded frames and RMS.
private func decodeWithAudioToolbox(
    codec: HAPAudioCodec,
    sampleRate: Double,
    channels: Int,
    frameSampleCount: Int,
    packets: [Data],
    cookie: Data
) -> (frames: Int, rms: Double) {
    var input = AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: codec.formatID,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: UInt32(frameSampleCount),
        mBytesPerFrame: 0,
        mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 0,
        mReserved: 0
    )
    var output = AudioStreamBasicDescription(
        mSampleRate: sampleRate,
        mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian
            | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4,
        mFramesPerPacket: 1,
        mBytesPerFrame: 4,
        mChannelsPerFrame: UInt32(channels),
        mBitsPerChannel: 32,
        mReserved: 0
    )
    var converter: AudioConverterRef?
    guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return (0, 0) }
    defer { AudioConverterDispose(converter) }
    if !cookie.isEmpty {
        let status = cookie.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return AudioConverterSetProperty(
                converter,
                kAudioConverterDecompressionMagicCookie,
                UInt32(cookie.count),
                base
            )
        }
        guard status == noErr else { return (0, 0) }
    }

    let state = TestAudioDecodeState(packets: packets, cookie: cookie, channels: channels)
    let capacity = 4_096
    let pcm = UnsafeMutablePointer<Float>.allocate(capacity: capacity * channels)
    defer { pcm.deallocate() }
    let abl = AudioBufferList.allocate(maximumBuffers: channels)
    defer { free(abl.unsafeMutablePointer) }

    var totalFrames = 0
    var energy = 0.0
    for _ in 0..<10_000 {
        for channel in 0..<channels {
            abl[channel] = AudioBuffer(
                mNumberChannels: 1,
                mDataByteSize: UInt32(capacity * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(pcm + channel * capacity)
            )
        }
        var ioPackets = UInt32(capacity)
        let status = AudioConverterFillComplexBuffer(
            converter,
            testAudioDecodeCallback,
            Unmanaged.passUnretained(state).toOpaque(),
            &ioPackets,
            abl.unsafeMutablePointer,
            nil
        )
        let frames = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
        if frames > 0 {
            totalFrames += frames
            for channel in 0..<channels {
                for index in 0..<frames {
                    let value = Double(pcm[channel * capacity + index])
                    energy += value * value
                }
            }
        }
        if status != noErr && frames == 0 { break }
        if frames == 0 && state.index >= state.packets.count { break }
    }
    let rms = totalFrames > 0 ? sqrt(energy / Double(totalFrames * channels)) : 0
    return (totalFrames, rms)
}

// MARK: - Tests

@Suite("HAPAudioEncoder")
struct HAPAudioEncoderTests {
    @Test("codec metadata matches HomeKit frame sizes and RTP clocks")
    func codecMetadata() throws {
        #expect(HAPAudioCodec.opus.formatID == kAudioFormatOpus)
        #expect(HAPAudioCodec.aacELD.formatID == kAudioFormatMPEG4AAC_ELD)
        #expect(HAPAudioCodec.aacLC.formatID == kAudioFormatMPEG4AAC)
        #expect(HAPAudioCodec.aacLC.displayName == "AAC-LC")
        #expect(HAPAudioCodec.aacLC.frameSampleCount(forSampleRate: 16_000) == 1024)
        #expect(HAPAudioCodec.aacLC.frameSampleCount(forSampleRate: 48_000) == 1024)
        #expect(HAPAudioCodec.aacLC.frameDuration(forSampleRate: 16_000) == 1024.0 / 16_000.0)
        #expect(HAPAudioCodec.aacLC.frameDuration(forSampleRate: 48_000) == 1024.0 / 48_000.0)
        #expect(HAPAudioCodec.aacLC.rtpTimestampIncrement(forSampleRate: 16_000) == 1024)

        // Per-codec sample-rate support.
        #expect(HAPAudioEncoderConfiguration.supportedSampleRates == [16_000, 24_000])
        #expect(HAPAudioEncoderConfiguration.supportedSampleRates(for: .opus) == [16_000, 24_000])
        #expect(HAPAudioEncoderConfiguration.supportedSampleRates(for: .aacELD) == [16_000, 24_000])
        #expect(HAPAudioEncoderConfiguration.supportedSampleRates(for: .aacLC) == [8_000, 16_000, 24_000, 32_000, 44_100, 48_000])

        // Opus: 20 ms frames at 16/24 kHz; RTP clock is always 48 kHz (960 ticks per 20 ms).
        #expect(HAPAudioCodec.opus.frameSampleCount(forSampleRate: 16_000) == 320)
        #expect(HAPAudioCodec.opus.frameSampleCount(forSampleRate: 24_000) == 480)
        #expect(HAPAudioCodec.opus.frameDuration(forSampleRate: 16_000) == 0.02)
        #expect(HAPAudioCodec.opus.frameDuration(forSampleRate: 24_000) == 0.02)
        #expect(HAPAudioCodec.opus.rtpTimestampIncrement(forSampleRate: 16_000) == 960)
        #expect(HAPAudioCodec.opus.rtpTimestampIncrement(forSampleRate: 24_000) == 960)

        // AAC-ELD: fixed 480-sample block -> 30 ms at 16 kHz, 20 ms at 24 kHz; RTP clock = sample rate.
        #expect(HAPAudioCodec.aacELD.frameSampleCount(forSampleRate: 16_000) == 480)
        #expect(HAPAudioCodec.aacELD.frameSampleCount(forSampleRate: 24_000) == 480)
        #expect(HAPAudioCodec.aacELD.frameDuration(forSampleRate: 16_000) == 0.03)
        #expect(HAPAudioCodec.aacELD.frameDuration(forSampleRate: 24_000) == 0.02)
        #expect(HAPAudioCodec.aacELD.rtpTimestampIncrement(forSampleRate: 16_000) == 480)
        #expect(HAPAudioCodec.aacELD.rtpTimestampIncrement(forSampleRate: 24_000) == 480)

        let opus = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 1))
        #expect(opus.frameSampleCount == 480)
        #expect(opus.frameDuration == 0.02)
        #expect(opus.rtpTimestampIncrement == 960)
        #expect(opus.audioSpecificConfig == nil)
        #expect(!opus.magicCookie.isEmpty)

        let eld16 = try #require(HAPAudioEncoder(codec: .aacELD, sampleRate: 16_000, channels: 1))
        #expect(eld16.frameSampleCount == 480)
        #expect(eld16.frameDuration == 0.03)
        #expect(eld16.rtpTimestampIncrement == 480)
        // ER AAC-ELD (object type 39 = escape 31 + 7), 16 kHz (index 8), mono (1), 480-sample frames.
        #expect(eld16.audioSpecificConfig == Data([0xF8, 0xF0, 0x20]))
        #expect(!eld16.magicCookie.isEmpty)

        let eld24Stereo = try #require(HAPAudioEncoder(codec: .aacELD, sampleRate: 24_000, channels: 2))
        // 24 kHz (index 6), stereo (2).
        #expect(eld24Stereo.audioSpecificConfig == Data([0xF8, 0xEC, 0x40]))

        // AAC-LC: 2-byte ASC, object type 2, samplingFrequencyIndex, channelConfiguration, flags 0.
        let lc16 = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 1))
        #expect(lc16.frameSampleCount == 1024)
        #expect(lc16.frameDuration == 1024.0 / 16_000.0)
        #expect(lc16.rtpTimestampIncrement == 1024)
        // (2 << 11) | (8 << 7) | (1 << 3) = 0x1408.
        #expect(lc16.audioSpecificConfig == Data([0x14, 0x08]))
        #expect(!lc16.magicCookie.isEmpty)

        let lc16Stereo = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 2))
        // (2 << 11) | (8 << 7) | (2 << 3) = 0x1410.
        #expect(lc16Stereo.audioSpecificConfig == Data([0x14, 0x10]))

        let lc48 = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 48_000, channels: 1))
        // (2 << 11) | (3 << 7) | (1 << 3) = 0x1188.
        #expect(lc48.audioSpecificConfig == Data([0x11, 0x88]))

        let lc8 = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 8_000, channels: 1))
        // (2 << 11) | (11 << 7) | (1 << 3) = 0x1588.
        #expect(lc8.audioSpecificConfig == Data([0x15, 0x88]))

        let lc32 = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 32_000, channels: 2))
        // (2 << 11) | (5 << 7) | (2 << 3) = 0x1290.
        #expect(lc32.audioSpecificConfig == Data([0x12, 0x90]))

        let lc44 = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 44_100, channels: 2))
        // (2 << 11) | (4 << 7) | (2 << 3) = 0x1210.
        #expect(lc44.audioSpecificConfig == Data([0x12, 0x10]))

        let lc24 = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 24_000, channels: 1))
        // (2 << 11) | (6 << 7) | (1 << 3) = 0x1308.
        #expect(lc24.audioSpecificConfig == Data([0x13, 0x08]))

        // Default bitrates: 64k mono / 96k stereo for AAC-LC, existing defaults for Opus / AAC-ELD.
        #expect(HAPAudioEncoderConfiguration(codec: .aacLC, sampleRate: 16_000, channels: 1).resolvedBitrate == 64_000)
        #expect(HAPAudioEncoderConfiguration(codec: .aacLC, sampleRate: 16_000, channels: 2).resolvedBitrate == 96_000)
        #expect(HAPAudioEncoderConfiguration(codec: .aacLC, sampleRate: 16_000, channels: 1, bitrate: 128_000).resolvedBitrate == 128_000)
        #expect(HAPAudioEncoderConfiguration(codec: .opus, sampleRate: 24_000, channels: 1).resolvedBitrate == 24_000)
        #expect(HAPAudioEncoderConfiguration(codec: .aacELD, sampleRate: 24_000, channels: 2).resolvedBitrate == 32_000)

        // Opus packet times requested by HomeKit: 20/40/60 ms directly, 30 ms via 3x10 ms.
        let opus60 = HAPAudioEncoderConfiguration(codec: .opus, sampleRate: 16_000, channels: 1, opusPacketTimeMs: 60)
        #expect(opus60.isValid)
        #expect(opus60.frameSampleCount == 960)
        #expect(abs(opus60.frameDuration - 0.06) < 1e-9)
        let opus40 = HAPAudioEncoderConfiguration(codec: .opus, sampleRate: 24_000, channels: 1, opusPacketTimeMs: 40)
        #expect(opus40.frameSampleCount == 960)
        let opus10 = HAPAudioEncoderConfiguration(codec: .opus, sampleRate: 16_000, channels: 1, opusPacketTimeMs: 10)
        #expect(opus10.frameSampleCount == 160)
        #expect(!HAPAudioEncoderConfiguration(codec: .opus, sampleRate: 16_000, channels: 1, opusPacketTimeMs: 30).isValid)
        let opus60Encoder = try #require(HAPAudioEncoder(configuration: opus60))
        #expect(opus60Encoder.rtpTimestampIncrement == 2_880)

        // Repacketizer combines three single-frame Opus packets into one code-3 30 ms packet.
        var repacketizer = HAPOpusPacketRepacketizer(framesPerPacket: 3)
        let single = Data([0xF8, 0xAA, 0xBB])
        let firstPush = repacketizer.push(single)
        let secondPush = repacketizer.push(single)
        #expect(firstPush == nil)
        #expect(secondPush == nil)
        let thirdPush = repacketizer.push(single)
        let combined = try #require(thirdPush)
        #expect(combined[0] == 0xFB) // same config/stereo bits, code 3
        #expect(combined[1] == 0x83) // VBR, 3 frames
        #expect(Array(combined.dropFirst(2)) == [2, 2, 0xAA, 0xBB, 0xAA, 0xBB, 0xAA, 0xBB])
    }

    @Test("unsupported configurations are rejected")
    func invalidConfiguration() {
        #expect(HAPAudioEncoder(codec: .opus, sampleRate: 44_100, channels: 1) == nil)
        #expect(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 3) == nil)
        #expect(HAPAudioEncoder(codec: .aacELD, sampleRate: 8_000, channels: 2) == nil)
        #expect(HAPAudioEncoder(codec: .aacELD, sampleRate: 48_000, channels: 1) == nil)
        #expect(HAPAudioEncoder(configuration: HAPAudioEncoderConfiguration(codec: .opus, sampleRate: 48_000)) == nil)

        // AAC-LC accepts the standard rates in 8...48 kHz but rejects others and bad channel counts.
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 12_000, channels: 1) == nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 22_050, channels: 2) == nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 96_000, channels: 1) == nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 3) == nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 0) == nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 8_000, channels: 1) != nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 1) != nil)
        #expect(HAPAudioEncoder(codec: .aacLC, sampleRate: 48_000, channels: 1) != nil)
    }

    @Test("AudioToolbox availability of Opus and AAC-ELD encoders")
    func codecAvailability() {
        // Both codecs are native AudioToolbox encoders on macOS 27; report clearly if one is not.
        let available = HAPAudioEncoder.availableCodecs()
        #expect(available.contains(.opus), "Opus encoder unavailable in AudioToolbox")
        #expect(available.contains(.aacELD), "AAC-ELD encoder unavailable in AudioToolbox")
        #expect(HAPAudioEncoder(codec: .opus, sampleRate: 16_000, channels: 1) != nil)
        #expect(HAPAudioEncoder(codec: .aacELD, sampleRate: 24_000, channels: 1) != nil)
        #expect(available.contains(.aacLC), "AAC-LC encoder unavailable in AudioToolbox")
        #expect(HAPAudioEncoder.isCodecAvailable(.aacLC, sampleRate: 16_000, channels: 1))
        #expect(HAPAudioEncoder.isCodecAvailable(.aacLC, sampleRate: 48_000, channels: 1))
    }

    @Test("AAC-LC 16 kHz mono encodes raw 1024-sample access units that decode back to the tone")
    func aacLC16kMonoRoundTrip() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 1))
        #expect(encoder.audioSpecificConfig == Data([0x14, 0x08]))
        let start = CMTime(value: 2, timescale: 1_000)
        let chunks = makeToneChunks(sampleRate: 16_000, channels: 1, frameCount: 16_000, chunkFrames: 1_024, startTimestamp: start)

        var frames: [HAPAudioFrame] = []
        for entry in chunks {
            frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        frames += try encoder.flush()

        // 1 s at 16 kHz = 15.625 AAC-LC frames of 1024 samples, plus converter priming/delay.
        #expect(frames.count >= 16 && frames.count <= 19)
        #expect(frames.allSatisfy { !$0.data.isEmpty })
        #expect(frames.allSatisfy { $0.frameCount == 1024 && $0.sampleRate == 16_000 && $0.codec == .aacLC })

        // Raw access units must not carry an ADTS header (0xFFF sync word with layer 00).
        for frame in frames {
            let bytes = [UInt8](frame.data.prefix(2))
            #expect(!(bytes.count == 2 && bytes[0] == 0xFF && (bytes[1] & 0xF6) == 0xF0))
        }

        let firstTimestamp = try #require(frames.first?.timestamp)
        #expect(CMTimeCompare(firstTimestamp, start) == 0)
        var previousTimestamp: CMTime?
        for (index, frame) in frames.enumerated() {
            let timestamp = try #require(frame.timestamp)
            let expected = CMTimeAdd(start, CMTime(value: CMTimeValue(index * 1024), timescale: 16_000))
            #expect(CMTimeCompare(timestamp, expected) == 0)
            if let previousTimestamp {
                #expect(CMTimeCompare(timestamp, previousTimestamp) > 0)
            }
            previousTimestamp = timestamp
        }
        #expect(try encoder.flush().isEmpty)

        let decoded = decodeWithAudioToolbox(
            codec: .aacLC,
            sampleRate: 16_000,
            channels: 1,
            frameSampleCount: 1024,
            packets: frames.map(\.data),
            cookie: encoder.magicCookie
        )
        #expect(decoded.frames >= 16_000)
        #expect(abs(decoded.rms - 0.1768) < 0.03)
    }

    @Test("AAC-LC 48 kHz mono encodes 1024-sample frames and decodes back to the tone")
    func aacLC48kMonoRoundTrip() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 48_000, channels: 1))
        #expect(encoder.audioSpecificConfig == Data([0x11, 0x88]))
        let start = CMTime(value: 7, timescale: 1_000)
        let chunks = makeToneChunks(sampleRate: 48_000, channels: 1, frameCount: 48_000, chunkFrames: 1_024, startTimestamp: start)

        var frames: [HAPAudioFrame] = []
        for entry in chunks {
            frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        frames += try encoder.flush()

        // 1 s at 48 kHz = 46.875 frames of 1024 samples, plus converter priming/delay.
        #expect(frames.count >= 47 && frames.count <= 50)
        #expect(frames.allSatisfy { !$0.data.isEmpty })
        #expect(frames.allSatisfy { $0.frameCount == 1024 && $0.sampleRate == 48_000 && $0.codec == .aacLC })
        let firstTimestamp = try #require(frames.first?.timestamp)
        #expect(CMTimeCompare(firstTimestamp, start) == 0)
        for (index, frame) in frames.enumerated() {
            let timestamp = try #require(frame.timestamp)
            let expected = CMTimeAdd(start, CMTime(value: CMTimeValue(index * 1024), timescale: 48_000))
            #expect(CMTimeCompare(timestamp, expected) == 0)
        }

        let decoded = decodeWithAudioToolbox(
            codec: .aacLC,
            sampleRate: 48_000,
            channels: 1,
            frameSampleCount: 1024,
            packets: frames.map(\.data),
            cookie: encoder.magicCookie
        )
        #expect(decoded.frames >= 48_000)
        #expect(abs(decoded.rms - 0.1768) < 0.03)
    }

    @Test("AAC-LC 16 kHz stereo encodes and decodes both channels")
    func aacLC16kStereoRoundTrip() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 2))
        #expect(encoder.audioSpecificConfig == Data([0x14, 0x10]))
        let chunks = makeToneChunks(sampleRate: 16_000, channels: 2, frameCount: 16_000, chunkFrames: 1_024)
        var frames: [HAPAudioFrame] = []
        for entry in chunks {
            frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        frames += try encoder.flush()
        #expect(frames.count >= 16 && frames.count <= 19)
        #expect(frames.allSatisfy { !$0.data.isEmpty && $0.frameCount == 1024 })
        let decoded = decodeWithAudioToolbox(
            codec: .aacLC,
            sampleRate: 16_000,
            channels: 2,
            frameSampleCount: 1024,
            packets: frames.map(\.data),
            cookie: encoder.magicCookie
        )
        #expect(decoded.frames >= 16_000)
        #expect(abs(decoded.rms - 0.1768) < 0.04)
    }

    @Test("Opus 24 kHz mono encodes 20 ms packets that decode back to the tone")
    func opus24kMonoRoundTrip() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 1))
        let start = CMTime(value: 100, timescale: 1_000)
        let chunks = makeToneChunks(sampleRate: 24_000, channels: 1, frameCount: 24_000, chunkFrames: 480, startTimestamp: start)

        var frames: [HAPAudioFrame] = []
        for entry in chunks {
            frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        frames += try encoder.flush()

        // 1 s of audio = 50 x 20 ms frames, plus one priming packet from the converter.
        #expect(frames.count >= 50 && frames.count <= 52)
        #expect(frames.allSatisfy { !$0.data.isEmpty })
        #expect(frames.allSatisfy { $0.frameCount == 480 && $0.sampleRate == 24_000 && $0.codec == .opus })
        // Variable bitrate output.
        #expect(Set(frames.map(\.data.count)).count > 1)
        // Opus RTP payload is the packet itself.
        #expect(frames.allSatisfy { $0.rtpPayload == $0.data })
        // Opus TOC byte: frame count code 0 (one frame per packet) for every packet.
        #expect(frames.allSatisfy { ($0.data.first ?? 0xFF) & 0x03 == 0 })

        // Timestamps start at the first chunk's timestamp and advance by 20 ms.
        let firstTimestamp = try #require(frames.first?.timestamp)
        #expect(CMTimeCompare(firstTimestamp, start) == 0)
        for (index, frame) in frames.enumerated() {
            let timestamp = try #require(frame.timestamp)
            let expected = CMTimeAdd(start, CMTime(value: CMTimeValue(index * 480), timescale: 24_000))
            #expect(CMTimeCompare(timestamp, expected) == 0)
        }
        #expect(try encoder.flush().isEmpty)

        let decoded = decodeWithAudioToolbox(
            codec: .opus,
            sampleRate: 24_000,
            channels: 1,
            frameSampleCount: 480,
            packets: frames.map(\.data),
            cookie: encoder.magicCookie
        )
        #expect(decoded.frames >= 24_000)
        // 0.25 amplitude sine -> RMS 0.25 / sqrt(2) = 0.1768.
        #expect(abs(decoded.rms - 0.1768) < 0.03)
    }

    @Test("Opus respects HomeKit 10, 40 and 60 ms packet times and 30 ms repacketizing")
    func opusPacketTimes() throws {
        let sampleRate = 16_000
        for packetTime in [10, 40, 60] {
            let configuration = HAPAudioEncoderConfiguration(
                codec: .opus,
                sampleRate: sampleRate,
                channels: 1,
                opusPacketTimeMs: packetTime
            )
            let encoder = try #require(HAPAudioEncoder(configuration: configuration))
            let packetFrames = configuration.frameSampleCount
            #expect(packetFrames == sampleRate * packetTime / 1000)
            #expect(encoder.rtpTimestampIncrement == 48 * packetTime)
            let chunks = makeToneChunks(
                sampleRate: Double(sampleRate),
                channels: 1,
                frameCount: sampleRate,
                chunkFrames: packetFrames
            )
            var frames: [HAPAudioFrame] = []
            for entry in chunks {
                frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
            }
            frames += try encoder.flush()
            let expectedCount = 1_000 / packetTime
            #expect(frames.count >= expectedCount && frames.count <= expectedCount + 3)
            #expect(frames.allSatisfy { $0.frameCount == packetFrames })
            #expect(frames.allSatisfy { ($0.data.first ?? 0xFF) & 0x03 == 0 })
            let decoded = decodeWithAudioToolbox(
                codec: .opus,
                sampleRate: Double(sampleRate),
                channels: 1,
                frameSampleCount: packetFrames,
                packets: frames.map(\.data),
                cookie: encoder.magicCookie
            )
            #expect(decoded.frames >= sampleRate)
            #expect(abs(decoded.rms - 0.1768) < 0.04, "RMS for \(packetTime) ms Opus")

            let firstTimestamp = try #require(frames.first?.timestamp)
            for (index, frame) in frames.enumerated() {
                let timestamp = try #require(frame.timestamp)
                let expected = CMTimeAdd(firstTimestamp, CMTime(value: CMTimeValue(index * packetFrames), timescale: CMTimeScale(sampleRate)))
                #expect(CMTimeCompare(timestamp, expected) == 0)
            }
        }

        // 30 ms HAP packet time: three 10 ms frames combined into one code-3 VBR packet.
        let tenMs = HAPAudioEncoderConfiguration(codec: .opus, sampleRate: sampleRate, channels: 1, opusPacketTimeMs: 10)
        let encoder = try #require(HAPAudioEncoder(configuration: tenMs))
        let chunks = makeToneChunks(sampleRate: Double(sampleRate), channels: 1, frameCount: sampleRate, chunkFrames: 160)
        var tenMsFrames: [HAPAudioFrame] = []
        for entry in chunks {
            tenMsFrames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        tenMsFrames += try encoder.flush()
        var repacketizer = HAPOpusPacketRepacketizer(framesPerPacket: 3)
        var combined: [(data: Data, timestamp: CMTime?)] = []
        for frame in tenMsFrames {
            if let packet = repacketizer.push(frame.data) {
                combined.append((packet, frame.timestamp))
            }
        }
        // ~100 10 ms frames -> 33 complete 30 ms packets; the final partial group is dropped.
        #expect(combined.count == tenMsFrames.count / 3)
        #expect(combined.count >= 32)
        for packet in combined {
            #expect(packet.data.count > 2)
            #expect(packet.data[0] & 0x03 == 0x03)
            #expect(packet.data[1] == 0x83) // VBR, 3 frames
            #expect(HAPOpusPacketDuration.milliseconds(forOpusPacket: packet.data) == 30)
        }
    }

    @Test("Opus repacketizer encodes RFC 6716 two-byte frame lengths")
    func opusRepacketizerLongFrameLengths() {
        let toc: UInt8 = 0xF8 // config 31, mono, code 0
        let first = Data([toc]) + Data(repeating: 0x11, count: 300)
        let second = Data([toc]) + Data(repeating: 0x22, count: 5)
        var repacketizer = HAPOpusPacketRepacketizer(framesPerPacket: 2)
        #expect(repacketizer.push(first) == nil)
        let combined = repacketizer.push(second)
        let packet = combined ?? Data()
        #expect(packet.count == 2 + 2 + 300 + 5)
        #expect(packet[0] == 0xFB)
        #expect(packet[1] == 0x82) // VBR, 2 frames
        // length = byte0 + byte1 * 4 = 252 + 12 * 4 = 300
        #expect(packet[2] == 252)
        #expect(packet[3] == 12)
        #expect(packet[4] == 0x11)
        #expect(packet[304] == 0x22)
    }

    @Test("Opus 16 kHz resamples and mixes a 48 kHz stereo 16-bit-rate capture")
    func opus16kFromOtherInputFormats() throws {
        // 16 kHz mono encoder fed 16 kHz mono chunks.
        let mono = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 16_000, channels: 1))
        let monoChunks = makeToneChunks(sampleRate: 16_000, channels: 1, frameCount: 16_000, chunkFrames: 320)
        var monoFrames: [HAPAudioFrame] = []
        for entry in monoChunks {
            monoFrames += try mono.encode(entry.chunk, timestamp: entry.timestamp)
        }
        monoFrames += try mono.flush()
        #expect(monoFrames.count >= 50 && monoFrames.count <= 52)
        #expect(monoFrames.allSatisfy { $0.frameCount == 320 && $0.sampleRate == 16_000 })
        let monoDecoded = decodeWithAudioToolbox(
            codec: .opus,
            sampleRate: 16_000,
            channels: 1,
            frameSampleCount: 320,
            packets: monoFrames.map(\.data),
            cookie: mono.magicCookie
        )
        #expect(monoDecoded.frames >= 16_000)
        #expect(abs(monoDecoded.rms - 0.1768) < 0.03)

        // 24 kHz mono encoder fed 48 kHz stereo chunks: AudioToolbox resamples and downmixes.
        let resampled = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 1))
        let stereoChunks = makeToneChunks(sampleRate: 48_000, channels: 2, frameCount: 48_000, chunkFrames: 4_096)
        var resampledFrames: [HAPAudioFrame] = []
        for entry in stereoChunks {
            resampledFrames += try resampled.encode(entry.chunk, timestamp: entry.timestamp)
        }
        resampledFrames += try resampled.flush()
        #expect(resampledFrames.count >= 50 && resampledFrames.count <= 53)
        #expect(resampledFrames.allSatisfy { !$0.data.isEmpty })
        let resampledDecoded = decodeWithAudioToolbox(
            codec: .opus,
            sampleRate: 24_000,
            channels: 1,
            frameSampleCount: 480,
            packets: resampledFrames.map(\.data),
            cookie: resampled.magicCookie
        )
        #expect(resampledDecoded.frames >= 24_000)
        #expect(abs(resampledDecoded.rms - 0.1768) < 0.04)
    }

    @Test("AAC-ELD 24 kHz mono encodes 480-sample frames with AAC-hbr RTP framing")
    func aacEld24kMonoRoundTrip() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .aacELD, sampleRate: 24_000, channels: 1))
        #expect(encoder.audioSpecificConfig == Data([0xF8, 0xEC, 0x20]))
        let start = CMTime(value: 5, timescale: 1_000)
        let chunks = makeToneChunks(sampleRate: 24_000, channels: 1, frameCount: 24_000, chunkFrames: 1_024, startTimestamp: start)

        var frames: [HAPAudioFrame] = []
        for entry in chunks {
            frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        frames += try encoder.flush()

        #expect(frames.count >= 50 && frames.count <= 52)
        #expect(frames.allSatisfy { !$0.data.isEmpty })
        #expect(frames.allSatisfy { $0.frameCount == 480 && $0.sampleRate == 24_000 && $0.codec == .aacELD })
        #expect(Set(frames.map(\.data.count)).count > 1)

        // RFC 3640 high-bit-rate AAC framing: AU-headers-length = 16 bits, one AU header
        // (13-bit size + 3-bit index 0), then the raw access unit.
        for frame in frames {
            let payload = frame.rtpPayload
            #expect(payload.count == frame.data.count + 4)
            #expect(payload[payload.startIndex] == 0x00)
            #expect(payload[payload.startIndex + 1] == 0x10)
            let size = Int(payload[payload.startIndex + 2]) << 5 | Int(payload[payload.startIndex + 3]) >> 3
            #expect(size == frame.data.count)
            #expect(payload[(payload.startIndex + 4)...] == frame.data[...])
        }

        let firstTimestamp = try #require(frames.first?.timestamp)
        #expect(CMTimeCompare(firstTimestamp, start) == 0)
        for (index, frame) in frames.enumerated() {
            let timestamp = try #require(frame.timestamp)
            let expected = CMTimeAdd(start, CMTime(value: CMTimeValue(index * 480), timescale: 24_000))
            #expect(CMTimeCompare(timestamp, expected) == 0)
        }

        let decoded = decodeWithAudioToolbox(
            codec: .aacELD,
            sampleRate: 24_000,
            channels: 1,
            frameSampleCount: 480,
            packets: frames.map(\.data),
            cookie: encoder.magicCookie
        )
        #expect(decoded.frames >= 24_000)
        #expect(abs(decoded.rms - 0.1768) < 0.03)
    }

    @Test("AAC-ELD 16 kHz is 30 ms per frame and stereo is supported")
    func aacEld16kAndStereo() throws {
        let monoEncoder = try #require(HAPAudioEncoder(codec: .aacELD, sampleRate: 16_000, channels: 1))
        #expect(monoEncoder.audioSpecificConfig == Data([0xF8, 0xF0, 0x20]))
        let chunks = makeToneChunks(sampleRate: 16_000, channels: 1, frameCount: 16_000, chunkFrames: 320)
        var monoFrames: [HAPAudioFrame] = []
        for entry in chunks {
            monoFrames += try monoEncoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        monoFrames += try monoEncoder.flush()
        // 1 s at 30 ms frames -> 33.3 frames, plus priming.
        #expect(monoFrames.count >= 33 && monoFrames.count <= 36)
        #expect(monoFrames.allSatisfy { $0.frameCount == 480 && $0.sampleRate == 16_000 })
        let monoDecoded = decodeWithAudioToolbox(
            codec: .aacELD,
            sampleRate: 16_000,
            channels: 1,
            frameSampleCount: 480,
            packets: monoFrames.map(\.data),
            cookie: monoEncoder.magicCookie
        )
        #expect(monoDecoded.frames >= 16_000)
        #expect(abs(monoDecoded.rms - 0.1768) < 0.03)

        let stereoEncoder = try #require(HAPAudioEncoder(codec: .aacELD, sampleRate: 24_000, channels: 2))
        let stereoChunks = makeToneChunks(sampleRate: 24_000, channels: 2, frameCount: 24_000, chunkFrames: 480)
        var stereoFrames: [HAPAudioFrame] = []
        for entry in stereoChunks {
            stereoFrames += try stereoEncoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        stereoFrames += try stereoEncoder.flush()
        #expect(stereoFrames.count >= 50 && stereoFrames.count <= 52)
        #expect(stereoFrames.allSatisfy { !$0.data.isEmpty })
        let stereoDecoded = decodeWithAudioToolbox(
            codec: .aacELD,
            sampleRate: 24_000,
            channels: 2,
            frameSampleCount: 480,
            packets: stereoFrames.map(\.data),
            cookie: stereoEncoder.magicCookie
        )
        #expect(stereoDecoded.frames >= 24_000)
        #expect(abs(stereoDecoded.rms - 0.1768) < 0.04)
    }

    @Test("reset, flush and timestamp anchoring behave predictably")
    func resetFlushAndTimestamps() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 1))

        // Flushing a fresh encoder yields nothing.
        #expect(try encoder.flush().isEmpty)

        // Without a timestamp, frames carry nil timestamps.
        let untimed = makeToneChunks(sampleRate: 24_000, channels: 1, frameCount: 4_800, chunkFrames: 480, startTimestamp: nil)
        var frames: [HAPAudioFrame] = []
        for entry in untimed {
            frames += try encoder.encode(entry.chunk, timestamp: nil)
        }
        #expect(!frames.isEmpty)
        #expect(frames.allSatisfy { $0.timestamp == nil })

        // Flush drains remaining delayed packet(s) and resets the encoder; a second flush is empty.
        let tail = try encoder.flush()
        #expect(!tail.isEmpty)
        #expect(try encoder.flush().isEmpty)
        #expect(try encoder.encode(AudioChunk(sampleRate: 24_000, channels: [], frameCount: 0), timestamp: nil).isEmpty)

        // After reset/flush, timestamps re-anchor at the first valid chunk timestamp.
        let start = CMTime(value: 2, timescale: 1_000)
        let timed = makeToneChunks(sampleRate: 24_000, channels: 1, frameCount: 4_800, chunkFrames: 480, startTimestamp: start)
        var second: [HAPAudioFrame] = []
        for entry in timed {
            second += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        second += try encoder.flush()
        let firstTimestamp = try #require(second.first?.timestamp)
        #expect(CMTimeCompare(firstTimestamp, start) == 0)
        for (index, frame) in second.enumerated() {
            let timestamp = try #require(frame.timestamp)
            let expected = CMTimeAdd(start, CMTime(value: CMTimeValue(index * 480), timescale: 24_000))
            #expect(CMTimeCompare(timestamp, expected) == 0)
        }

        // reset() discards buffered state mid-stream and re-anchors at the next valid timestamp.
        _ = try encoder.encode(timed[0].chunk, timestamp: start)
        encoder.reset()
        let anchor = CMTime(value: 9, timescale: 1_000)
        var afterReset: [HAPAudioFrame] = []
        for entry in timed {
            afterReset += try encoder.encode(entry.chunk, timestamp: anchor)
        }
        afterReset += try encoder.flush()
        #expect(!afterReset.isEmpty)
        let anchorTimestamp = try #require(afterReset.first?.timestamp)
        #expect(CMTimeCompare(anchorTimestamp, anchor) == 0)
        for (index, frame) in afterReset.enumerated() {
            let timestamp = try #require(frame.timestamp)
            let expected = CMTimeAdd(anchor, CMTime(value: CMTimeValue(index * 480), timescale: 24_000))
            #expect(CMTimeCompare(timestamp, expected) == 0)
        }
    }

    @Test("long-running encode stays bounded and produces one packet per frame")
    func longRunningEncode() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .opus, sampleRate: 24_000, channels: 1))
        let start = CMTime(value: 0, timescale: 1)
        let chunkCount = 1_500 // 30 s of 20 ms chunks
        var frames: [HAPAudioFrame] = []
        frames.reserveCapacity(chunkCount + 2)
        for index in 0..<chunkCount {
            let channels = [Float](repeating: 0.1, count: 480).withUnsafeBufferPointer { Data(buffer: $0) }
            let chunk = AudioChunk(sampleRate: 24_000, channels: [channels], frameCount: 480)
            let timestamp = CMTimeAdd(start, CMTime(value: CMTimeValue(index * 480), timescale: 24_000))
            frames += try encoder.encode(chunk, timestamp: timestamp)
        }
        frames += try encoder.flush()

        #expect(frames.count >= chunkCount && frames.count <= chunkCount + 2)
        #expect(frames.allSatisfy { !$0.data.isEmpty })
        let lastTimestamp = try #require(frames.last?.timestamp)
        let expectedLast = CMTimeAdd(start, CMTime(value: CMTimeValue((frames.count - 1) * 480), timescale: 24_000))
        #expect(CMTimeCompare(lastTimestamp, expectedLast) == 0)
        #expect(try encoder.flush().isEmpty)
    }

    @Test("changing the input chunk format mid-stream resets cleanly")
    func inputFormatChange() throws {
        let encoder = try #require(HAPAudioEncoder(codec: .aacELD, sampleRate: 24_000, channels: 1))
        let first = makeToneChunks(sampleRate: 16_000, channels: 1, frameCount: 4_800, chunkFrames: 320)
        var frames: [HAPAudioFrame] = []
        for entry in first {
            frames += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        #expect(!frames.isEmpty)

        // Switch to 48 kHz stereo input; must not throw and must keep producing valid packets.
        let second = makeToneChunks(sampleRate: 48_000, channels: 2, frameCount: 9_600, chunkFrames: 1_024)
        var afterSwitch: [HAPAudioFrame] = []
        for entry in second {
            afterSwitch += try encoder.encode(entry.chunk, timestamp: entry.timestamp)
        }
        afterSwitch += try encoder.flush()
        #expect(afterSwitch.count >= 9)
        #expect(afterSwitch.allSatisfy { !$0.data.isEmpty && $0.frameCount == 480 })
    }
}
