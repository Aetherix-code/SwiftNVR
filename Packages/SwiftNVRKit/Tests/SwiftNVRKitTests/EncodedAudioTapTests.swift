import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers

private final class EncodedAudioCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [EncodedAudioFrame] = []
    private var order: [String] = []

    func append(_ frame: EncodedAudioFrame) {
        lock.lock()
        storage.append(frame)
        order.append("E")
        lock.unlock()
    }

    func recordPCM() {
        lock.lock()
        order.append("P")
        lock.unlock()
    }

    var values: [EncodedAudioFrame] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var events: [String] {
        lock.lock()
        defer { lock.unlock() }
        return order
    }
}

private func eaTime(_ seconds: Double, timescale: Int32 = 90_000) -> CMTime {
    CMTime(value: Int64((seconds * Double(timescale)).rounded()), timescale: timescale)
}

private func eaVideoPackets(for stream: H264TestEncoder.Stream) -> [Data] {
    var sequence: UInt16 = 1
    var timestamp: UInt32 = 90_000
    var packets: [Data] = []
    for (index, accessUnit) in stream.accessUnits.enumerated() {
        let nals = index == 0 ? [stream.sps, stream.pps] + accessUnit : accessUnit
        packets += RTPTestPacketizer.packets(for: nals, timestamp: timestamp, sequenceStart: &sequence)
        timestamp += 3_000
    }
    return packets
}

private let eaSPS = Data([0x67, 0x42, 0x00, 0x1F])
private let eaPPS = Data([0x68, 0xCE, 0x3C, 0x80])
private let eaIDR = Data([0x65, 0xAA, 0xBB])
private let eaSlice = Data([0x41, 0xCC, 0xDD])

private func eaH264ParameterSets() -> H264ParameterSets {
    H264ParameterSets(sps: eaSPS, pps: eaPPS)
}

private func eaFeedVideo(_ buffer: HKSVBufferManager) async {
    for frame in 0..<30 { // 3.0 s at 10 fps, keyframe every 1 s
        let keyframe = frame % 10 == 0
        await buffer.appendVideo(EncodedVideoFrame(
            nalUnits: keyframe ? [eaSPS, eaPPS, eaIDR] : [eaSlice],
            timestamp: eaTime(Double(frame) / 10.0),
            isKeyframe: keyframe
        ))
    }
}

private func eaPCMChunk(frameCount: Int, sampleRate: Double = 16_000) -> AudioChunk {
    let samples = (0..<frameCount).map { 0.2 * Float(sin(Double($0) * 2 * .pi * 440 / sampleRate)) }
    return AudioChunk(sampleRate: sampleRate, channels: [samples.withUnsafeBufferPointer { Data(buffer: $0) }], frameCount: frameCount)
}

private func eaContains(_ data: Data, pattern: [UInt8]) -> Bool {
    guard pattern.count <= data.count else { return false }
    let bytes = [UInt8](data)
    for start in 0...(bytes.count - pattern.count) where Array(bytes[start..<(start + pattern.count)]) == pattern {
        return true
    }
    return false
}

private func eaMakeHandler() -> HKSV1799RecordingHandler {
    HKSV1799RecordingHandler(
        cameraID: "encoded-audio-cam",
        credentials: InMemoryHKSVIngestCredentialsStore(),
        sensorUUID: HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "encoded-audio-cam"),
        videoWidth: 1920, videoHeight: 1080
    )
}

private func eaKeyframe(at seconds: Double) -> EncodedVideoFrame {
    EncodedVideoFrame(nalUnits: [eaSPS, eaPPS, eaIDR], timestamp: eaTime(seconds), isKeyframe: true)
}

// MARK: - Pipeline encoded tap

@Suite("Encoded audio tap")
struct EncodedAudioTapTests {
    @Test("Opus RTP packets reach the encoded tap with raw payloads and no decoding")
    func opusPacketFiresEncodedTap() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 2)
        // TOC 0xB2: config 11, mono, single frame, 20 ms (frame-size code 2).
        let payloads = (0..<3).map { Data([0xB2, 0xAA, UInt8($0), 0x55]) }
        var audioPackets: [Data] = []
        for (index, payload) in payloads.enumerated() {
            audioPackets.append(RTPTestPacketizer.packet(
                payload: payload, marker: true, timestamp: UInt32(index * 960),
                sequence: UInt16(300 + index), payloadType: 111
            ))
        }
        let audio = MockRTSPCamera.Audio(
            sdpLines: [
                "m=audio 0 RTP/AVP 111",
                "a=rtpmap:111 opus/48000/2",
                "a=fmtp:111 minptime=10",
                "a=control:trackID=1",
            ],
            control: "trackID=1",
            rtpPackets: audioPackets
        )
        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: eaVideoPackets(for: stream), audio: audio)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "Opus Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false
        )
        // The encoded tap alone (no recorder, no PCM audio tap, no preview) must
        // still receive every packet.
        pipeline.setAudioPreviewActive(false)
        let tapped = EncodedAudioCollector()
        pipeline.setEncodedAudioTap { tapped.append($0) }

        for await _ in pipeline.updates() {}

        let frames = tapped.values
        #expect(frames.count == 3)
        for (index, frame) in frames.enumerated() {
            #expect(frame.codec == .opus)
            #expect(!frame.isAAC)
            #expect(frame.data == payloads[index])
            #expect(frame.sampleRate == 48_000)
            #expect(frame.channels == 2)
            // Anchored on the last video access unit (1/30 s), then +20 ms per packet.
            let expected = CMTimeAdd(CMTime(value: 3_000, timescale: 90_000), CMTime(value: CMTimeValue(index * 960), timescale: 48_000))
            #expect(abs(CMTimeGetSeconds(frame.timestamp) - CMTimeGetSeconds(expected)) < 1e-9)
        }
        let captured = try #require(pipeline.audioCodecInfo)
        #expect(captured.codec == .opus)
        #expect(captured.channels == 2)
    }

    @Test("AAC access units reach the encoded tap before PCM decoding")
    func aacAccessUnitsFireEncodedTapPreDecode() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 2)

        guard let encoder = HAPAudioEncoder(codec: .aacLC, sampleRate: 16_000, channels: 1, bitrate: 0),
              let config = encoder.audioSpecificConfig else {
            Issue.record("AAC-LC encoder unavailable"); return
        }
        let aacFrames = try encoder.encode(eaPCMChunk(frameCount: 1024 * 8), timestamp: CMTime(value: 0, timescale: 1))
            .map(\.data).filter { $0.count > 8 }
        #expect(aacFrames.count >= 6)
        var audioPackets: [Data] = []
        for (index, frame) in aacFrames.enumerated() {
            let size = UInt16(frame.count) << 3 // 13-bit size, 3-bit AU index 0
            var payload = Data([0x00, 0x10, UInt8(size >> 8), UInt8(size & 0xFF)])
            payload.append(frame)
            audioPackets.append(RTPTestPacketizer.packet(
                payload: payload, marker: true, timestamp: UInt32(index * 1024),
                sequence: UInt16(200 + index), payloadType: 97
            ))
        }
        let audio = MockRTSPCamera.Audio(
            sdpLines: [
                "m=audio 0 RTP/AVP 97",
                "a=rtpmap:97 MPEG4-GENERIC/16000/1",
                "a=fmtp:97 streamtype=5; profile-level-id=1; mode=AAC-hbr; config=\(config.hexString); sizeLength=13; indexLength=3; indexDeltaLength=3",
                "a=control:trackID=1",
            ],
            control: "trackID=1",
            rtpPackets: audioPackets
        )
        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: eaVideoPackets(for: stream), audio: audio)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "AAC Encoded Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false
        )
        pipeline.setAudioPreviewActive(false)
        let tapped = EncodedAudioCollector()
        pipeline.setEncodedAudioTap { tapped.append($0) }
        pipeline.setAudioTap { _ in tapped.recordPCM() }

        for await _ in pipeline.updates() {}

        let frames = tapped.values
        #expect(frames.count == aacFrames.count)
        for (index, frame) in frames.enumerated() {
            #expect(frame.codec == .aac)
            #expect(frame.isAAC)
            #expect(frame.data == aacFrames[index]) // raw access unit, no ADTS
            #expect(frame.sampleRate == 16_000)
            #expect(frame.channels == 1)
            #expect(frame.audioSpecificConfig == config)
            let expected = CMTimeAdd(CMTime(value: 3_000, timescale: 90_000), CMTime(value: CMTimeValue(index * 1024), timescale: 16_000))
            #expect(abs(CMTimeGetSeconds(frame.timestamp) - CMTimeGetSeconds(expected)) < 1e-9)
        }
        // Encoded tap fires before the PCM tap for every access unit.
        #expect(tapped.events == Array(repeating: ["E", "P"], count: aacFrames.count).flatMap { $0 })
    }

    @Test("G.711 produces PCM audio taps but no encoded frames")
    func g711ProducesNoEncodedFrames() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 4)
        let audioPayload = Data((0..<160).map { $0 % 2 == 0 ? UInt8(0xD5) : UInt8(0x55) })
        var audioPackets: [Data] = []
        for index in 0..<10 {
            audioPackets.append(RTPTestPacketizer.packet(
                payload: audioPayload, marker: index == 9, timestamp: UInt32(index * 160),
                sequence: UInt16(100 + index), payloadType: 8
            ))
        }
        let audio = MockRTSPCamera.Audio(
            sdpLines: [
                "m=audio 0 RTP/AVP 8",
                "a=rtpmap:8 PCMA/8000",
                "a=control:trackID=1",
            ],
            control: "trackID=1",
            rtpPackets: audioPackets
        )
        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: eaVideoPackets(for: stream), audio: audio)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "G.711 Encoded Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false
        )
        let tapped = EncodedAudioCollector()
        pipeline.setEncodedAudioTap { tapped.append($0) }
        let pcmCounter = EncodedAudioCollector()
        pipeline.setAudioTap { _ in pcmCounter.recordPCM() }

        for await _ in pipeline.updates() {}

        #expect(tapped.values.isEmpty)
        #expect(pcmCounter.events.count == 10)
    }

    @Test("SDP parser defaults Opus channels to 1 without a channel component")
    func sdpOpusDefaultChannels() throws {
        let sdp = [
            "v=0",
            "m=video 0 RTP/AVP 96",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 packetization-mode=1; sprop-parameter-sets=Z2QAMqzSAKAC1oQAAA+kAAG18hA=,aOqPLA==",
            "a=control:trackID=0",
            "m=audio 0 RTP/AVP 111",
            "a=rtpmap:111 opus/48000",
            "a=control:trackID=1",
            "",
        ].joined(separator: "\r\n")
        let info = try #require(SDPParser.parse(sdp))
        let captured = try #require(info.audioCodecInfo)
        #expect(captured.codec == .opus)
        #expect(captured.clockRate == 48_000)
        #expect(captured.channels == 1)
    }
}

// MARK: - Buffer encoded audio

@Suite("HKSVBufferManager encoded audio")
struct EncodedAudioBufferTests {
    @Test("encoded Opus frames are stored and muxed into clips")
    func opusEncodedAudioInClip() async throws {
        let buffer = HKSVBufferManager(
            videoTrack: .h264(parameterSets: eaH264ParameterSets(), width: 64, height: 48),
            audioTrack: .opus(OpusAudioConfiguration(inputSampleRate: 48_000, channels: 2))
        )
        await eaFeedVideo(buffer)
        for index in 0..<100 {
            await buffer.appendEncodedAudio(EncodedAudioFrame(
                codec: .opus,
                data: Data([0xB2, 0xAA, 0xBB, UInt8(index)]),
                timestamp: eaTime(Double(index) * 0.02),
                sampleRate: 48_000,
                channels: 2
            ))
        }
        #expect(await buffer.encodedAudioSampleCount == 100)
        // Non-monotonic duplicates are dropped.
        await buffer.appendEncodedAudio(EncodedAudioFrame(
            codec: .opus, data: Data([0xB2, 0x01]), timestamp: eaTime(0.5), sampleRate: 48_000, channels: 2
        ))
        #expect(await buffer.encodedAudioSampleCount == 100)

        let clip = await buffer.buildClip(start: eaTime(0), end: eaTime(3.0))
        #expect(!clip.initSegment.isEmpty)
        #expect(!clip.mediaSegments.isEmpty)
        let combined = clip.mediaSegments.reduce(Data(), +)
        #expect(eaContains(combined, pattern: [0xB2, 0xAA, 0xBB]))
    }

    @Test("encoded AAC access units are stored and muxed into clips")
    func aacEncodedAudioInClip() async throws {
        let buffer = HKSVBufferManager(
            videoTrack: .h264(parameterSets: eaH264ParameterSets(), width: 64, height: 48),
            audioTrack: .aac(AACAudioConfiguration(sampleRate: 16_000, channels: 1, audioSpecificConfig: Data([0x14, 0x08])))
        )
        await eaFeedVideo(buffer)
        for index in 0..<8 {
            await buffer.appendEncodedAudio(EncodedAudioFrame(
                codec: .aac,
                data: Data([0xDE, 0xAD, 0xBE, 0xEF, UInt8(index)]),
                timestamp: eaTime(Double(index * 1024) / 16_000),
                sampleRate: 16_000,
                channels: 1,
                audioSpecificConfig: Data([0x14, 0x08])
            ))
        }
        #expect(await buffer.encodedAudioSampleCount == 8)
        let clip = await buffer.buildClip(start: eaTime(0), end: eaTime(3.0))
        #expect(!clip.mediaSegments.isEmpty)
        let combined = clip.mediaSegments.reduce(Data(), +)
        #expect(eaContains(combined, pattern: [0xDE, 0xAD, 0xBE, 0xEF]))
    }

    @Test("encoded audio wins for the whole clip; PCM audio is used when no encoded audio is present")
    func encodedWinsWholeClipAndPCMIsFallback() async throws {
        let mixed = HKSVBufferManager(
            videoTrack: .h264(parameterSets: eaH264ParameterSets(), width: 64, height: 48),
            audioTrack: .opus()
        )
        await eaFeedVideo(mixed)
        await mixed.appendAudio(data: Data([0x11, 0x22, 0x33, 0x44]), pts: eaTime(0.5), duration: CMTime(value: 960, timescale: 48_000))
        await mixed.appendEncodedAudio(EncodedAudioFrame(
            codec: .opus, data: Data([0xB2, 0xAA, 0xBB, 0x99]), timestamp: eaTime(1.0), sampleRate: 48_000, channels: 1
        ))
        let mixedClip = await mixed.buildClip(start: eaTime(0), end: eaTime(2.5))
        let mixedCombined = mixedClip.mediaSegments.reduce(Data(), +)
        #expect(eaContains(mixedCombined, pattern: [0xB2, 0xAA, 0xBB, 0x99]))
        #expect(!eaContains(mixedCombined, pattern: [0x11, 0x22, 0x33, 0x44]))

        let pcmOnly = HKSVBufferManager(
            videoTrack: .h264(parameterSets: eaH264ParameterSets(), width: 64, height: 48),
            audioTrack: .opus()
        )
        await eaFeedVideo(pcmOnly)
        await pcmOnly.appendAudio(data: Data([0x11, 0x22, 0x33, 0x44]), pts: eaTime(0.5), duration: CMTime(value: 960, timescale: 48_000))
        let pcmClip = await pcmOnly.buildClip(start: eaTime(0), end: eaTime(2.5))
        let pcmCombined = pcmClip.mediaSegments.reduce(Data(), +)
        #expect(eaContains(pcmCombined, pattern: [0x11, 0x22, 0x33, 0x44]))
    }

    @Test("Opus TOC durations derive 20 ms, 20 ms four-frame and VBR packet lengths")
    func opusTOCdurations() {
        #expect(HKSVBufferManager.opusFrameDuration(Data([0xB3])) == CMTime(value: 960, timescale: 48_000)) // single 20 ms
        #expect(HKSVBufferManager.opusFrameDuration(Data([0xB9])) == CMTime(value: 960, timescale: 48_000)) // four 5 ms
        #expect(HKSVBufferManager.opusFrameDuration(Data([0xBF, 0x01])) == CMTime(value: 1920, timescale: 48_000)) // VBR: two 20 ms
        #expect(HKSVBufferManager.opusFrameDuration(Data()) == nil)
        #expect(HKSVBufferManager.opusFrameDuration(Data([0xBC])) == nil)
    }
}

// MARK: - Handler encoded audio

@Suite("HKSV1799 handler encoded audio")
struct EncodedAudioHandlerTests {
    @Test("first encoded Opus frame builds a 48 kHz buffer audio track and suppresses PCM encoding")
    func opusPendingInfoBuildsBufferTrack() async throws {
        let handler = eaMakeHandler()
        await handler.feedEncodedAudio(EncodedAudioFrame(
            codec: .opus, data: Data([0xB2, 0xAA, 0xBB, 0x01]),
            timestamp: eaTime(0), sampleRate: 48_000, channels: 2
        ))
        #expect(await handler.bufferManager == nil)

        await handler.feedVideo(eaKeyframe(at: 0))
        let buffer = try #require(await handler.bufferManager)
        #expect(buffer.audioTrack == .opus(OpusAudioConfiguration(inputSampleRate: 48_000, channels: 2)))

        await handler.feedEncodedAudio(EncodedAudioFrame(
            codec: .opus, data: Data([0xB2, 0xAA, 0xBB, 0x02]),
            timestamp: eaTime(0.02), sampleRate: 48_000, channels: 2
        ))
        await handler.feedEncodedAudio(EncodedAudioFrame(
            codec: .opus, data: Data([0xB2, 0xAA, 0xBB, 0x03]),
            timestamp: eaTime(0.04), sampleRate: 48_000, channels: 2
        ))
        #expect(await buffer.encodedAudioSampleCount == 2)

        // PCM fallback is suppressed once encoded audio has arrived.
        await handler.feedAudio(AudioTapChunk(chunk: eaPCMChunk(frameCount: 8_192), timestamp: eaTime(0)))
        #expect(await buffer.audioSampleCount == 0)

        let clip = await buffer.buildClip(start: eaTime(0), end: eaTime(0.1))
        #expect(!clip.mediaSegments.isEmpty)
        #expect(eaContains(clip.mediaSegments.reduce(Data(), +), pattern: [0xB2, 0xAA, 0xBB]))
    }

    @Test("first encoded AAC frame builds an AAC buffer track with AudioSpecificConfig")
    func aacPendingInfoBuildsBufferTrack() async throws {
        let handler = eaMakeHandler()
        await handler.feedEncodedAudio(EncodedAudioFrame(
            codec: .aac, data: Data([0xDE, 0xAD]),
            timestamp: eaTime(0), sampleRate: 16_000, channels: 1,
            audioSpecificConfig: Data([0x14, 0x08])
        ))
        await handler.feedVideo(eaKeyframe(at: 0))
        let buffer = try #require(await handler.bufferManager)
        #expect(buffer.audioTrack == .aac(AACAudioConfiguration(
            sampleRate: 16_000, channels: 1, audioSpecificConfig: Data([0x14, 0x08])
        )))

        await handler.feedEncodedAudio(EncodedAudioFrame(
            codec: .aac, data: Data([0xDE, 0xAD, 0xBE]),
            timestamp: eaTime(1024.0 / 16_000), sampleRate: 16_000, channels: 1,
            audioSpecificConfig: Data([0x14, 0x08])
        ))
        #expect(await buffer.encodedAudioSampleCount == 1)
    }

    @Test("PCM fallback still encodes Opus when no encoded audio arrives")
    func pcmFallbackWithoutEncodedAudio() async throws {
        let handler = eaMakeHandler()
        await handler.feedVideo(eaKeyframe(at: 0))
        let buffer = try #require(await handler.bufferManager)
        #expect(buffer.audioTrack == .opus(OpusAudioConfiguration(inputSampleRate: 16_000, channels: 1)))
        await handler.feedAudio(AudioTapChunk(chunk: eaPCMChunk(frameCount: 8_192), timestamp: eaTime(0)))
        #expect(await buffer.audioSampleCount >= 1)
    }
}
