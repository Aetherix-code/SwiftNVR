import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers

private func mtTime(_ seconds: Double) -> CMTime {
    CMTime(value: Int64((seconds * 90_000).rounded()), timescale: 90_000)
}

private let mtSPS = Data([0x67, 0x42, 0x00, 0x1F])
private let mtPPS = Data([0x68, 0xCE, 0x3C, 0x80])
private let mtIDR = Data([0x65, 0xAA, 0xBB])
private let mtSlice = Data([0x41, 0xCC, 0xDD])

private func mtKeyframe(at seconds: Double) -> EncodedVideoFrame {
    EncodedVideoFrame(nalUnits: [mtSPS, mtPPS, mtIDR], timestamp: mtTime(seconds), isKeyframe: true)
}

private func mtDelta(at seconds: Double) -> EncodedVideoFrame {
    EncodedVideoFrame(nalUnits: [mtSlice], timestamp: mtTime(seconds), isKeyframe: false)
}

private func mtKeying(suite: HKSV1799SRTPProfile = .aesCM128HMACSHA180, key: Data = Data(repeating: 0x11, count: 16), salt: Data = Data(repeating: 0x22, count: 14)) -> HKSV1799SRTPKeyingMaterial {
    HKSV1799SRTPKeyingMaterial(suite: suite, masterKey: key, masterSalt: salt)
}

private func mtSetupRequest(
    sessionID: UUID = UUID(),
    videoPort: UInt16 = 5004,
    audioPort: UInt16 = 5005,
    video: HKSV1799SRTPKeyingMaterial = mtKeying(),
    audio: HKSV1799SRTPKeyingMaterial = mtKeying(key: Data(repeating: 0x33, count: 16), salt: Data(repeating: 0x44, count: 14))
) -> HKSV1799SetupEndpointsRequest {
    HKSV1799SetupEndpointsRequest(
        sessionID: sessionID,
        endpointAddress: HKSV1799EndpointAddress(isIPv6: false, address: "127.0.0.1", videoPort: videoPort, audioPort: audioPort),
        videoSRTP: video,
        audioSRTP: audio
    )
}

private func mtHandler(resolution: String = "1920×1080", codec: String = "H.264") -> HAPMultiTierHandler {
    let spec = HAPCameraAccessorySpec(
        id: "mt-cam", name: "Porch",
        streaming: .live(resolution: resolution),
        streamCount: 1, hksvVersion: .new17_99, codec: codec
    )
    return HAPMultiTierHandler(spec: spec, sensorUUID: HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "mt-cam")) { _ in "127.0.0.1" }
}

private func mtCharacteristic(type: String, format: HAPCharacteristicFormat = .tlv8) -> HAPCharacteristic {
    HAPCharacteristic(iid: 1, type: type, perms: [.pairedRead, .pairedWrite, .notify, .writeResponse], format: format)
}

private func mtWrite(_ handler: HAPMultiTierHandler, type: String, value: HAPCharacteristicValue) async -> HKSV1799WriteOutcome {
    await handler.handleWrite(serviceType: "8031", characteristic: mtCharacteristic(type: type), value: value, responseRequested: true)
}

private func mtResponseData(_ outcome: HKSV1799WriteOutcome) -> Data? {
    guard outcome.result.status == .success, case .tlv8(let data)? = outcome.result.value else { return nil }
    return data
}

private func mtSetup(_ handler: HAPMultiTierHandler, request: HKSV1799SetupEndpointsRequest) async -> HKSV1799SetupEndpointsResponse? {
    guard let data = mtResponseData(await mtWrite(handler, type: HAPCharacteristicType.setupEndpoints, value: .tlv8(request.encoded))) else { return nil }
    return try? HKSV1799SetupEndpointsResponse(tlv: data)
}

private func mtControl(_ handler: HAPMultiTierHandler, _ command: HKSV1799RTPStreamingControlCommand) async -> HKSV1799RTPStreamingControlResponse? {
    guard let data = mtResponseData(await mtWrite(handler, type: "8045", value: .tlv8(command.encoded))) else { return nil }
    return try? HKSV1799RTPStreamingControlResponse(tlv: data)
}

// MARK: - Handler lifecycle

@Suite("HAP multi-tier handler")
struct HAPMultiTierHandlerTests {
    @Test("setup -> start -> end lifecycle with echoed keys and distinct SSRCs")
    func lifecycle() async throws {
        let handler = mtHandler()
        let sessionID = UUID()
        let response = try #require(await mtSetup(handler, request: mtSetupRequest(sessionID: sessionID)))
        #expect(response.status == .success)
        #expect(response.sessionID == sessionID)
        #expect(response.videoSRTP == mtKeying())
        #expect(response.audioSRTP?.masterKey == Data(repeating: 0x33, count: 16))
        #expect(response.endpointAddress?.address == "127.0.0.1")
        #expect((response.endpointAddress?.videoPort ?? 0) != 0)
        #expect((response.endpointAddress?.audioPort ?? 0) != 0)
        let videoSSRC = try #require(response.videoSSRC)
        let audioSSRC = try #require(response.audioSSRC)
        #expect(videoSSRC != audioSSRC)
        #expect(videoSSRC >= 1 && videoSSRC < 0x7FFF_FFFF)
        #expect(audioSSRC >= 1 && audioSSRC < 0x7FFF_FFFF)

        let started = try #require(await mtControl(handler, HKSV1799RTPStreamingControlCommand(
            sessionID: sessionID, command: .start, videoTier: 1, videoSSRC: videoSSRC, audioTier: 1, audioSSRC: audioSSRC
        )))
        #expect(started.status == .success)
        #expect(await handler.isStarted(sessionID: sessionID))
        // Read returns the last control status.
        let read = await handler.handleRead(serviceType: "8031", characteristic: mtCharacteristic(type: "8045"))
        guard case .success(.tlv8(let readData)) = read else { Issue.record("control read failed"); return }
        #expect(try HKSV1799RTPStreamingControlResponse(tlv: readData).status == .success)

        let ended = try #require(await mtControl(handler, HKSV1799RTPStreamingControlCommand(sessionID: sessionID, command: .end)))
        #expect(ended.status == .success)
        #expect(!(await handler.isStarted(sessionID: sessionID)))
        // A second End reports no such stream, not an unknown session.
        let endedAgain = try #require(await mtControl(handler, HKSV1799RTPStreamingControlCommand(sessionID: sessionID, command: .end)))
        #expect(endedAgain.status == .noSuchStream)
    }

    @Test("start on an unknown session returns unknownSession")
    func unknownSession() async throws {
        let handler = mtHandler()
        let response = try #require(await mtControl(handler, HKSV1799RTPStreamingControlCommand(
            sessionID: UUID(), command: .start, videoTier: 1, videoSSRC: 1234
        )))
        #expect(response.status == .unknownSession)
    }

    @Test("a sixth concurrent session is refused as busy")
    func sixthSessionBusy() async throws {
        let handler = mtHandler()
        for index in 0..<HAPMultiTierHandler.maximumSessions {
            let response = try #require(await mtSetup(handler, request: mtSetupRequest(sessionID: UUID(), videoPort: UInt16(5004 + index * 2), audioPort: UInt16(5005 + index * 2))))
            #expect(response.status == .success)
        }
        let sixth = try #require(await mtSetup(handler, request: mtSetupRequest(sessionID: UUID(), videoPort: 5100, audioPort: 5101)))
        #expect(sixth.status == .busy)
        #expect(sixth.videoSSRC == nil)
        #expect(sixth.endpointAddress == nil)
    }

    @Test("invalid SRTP keying material is rejected")
    func invalidSRTPRejected() async throws {
        let handler = mtHandler()
        let wrongSuite = try #require(await mtSetup(handler, request: mtSetupRequest(video: mtKeying(suite: .aes256CMHMACSHA180))))
        #expect(wrongSuite.status == .error)
        let shortKey = try #require(await mtSetup(handler, request: mtSetupRequest(video: mtKeying(key: Data(repeating: 1, count: 15)))))
        #expect(shortKey.status == .error)
        let shortSalt = try #require(await mtSetup(handler, request: mtSetupRequest(audio: mtKeying(salt: Data(repeating: 1, count: 13)))))
        #expect(shortSalt.status == .error)
    }

    @Test("SSRCs are unique across sessions")
    func ssrcUniqueness() async throws {
        let handler = mtHandler()
        var seen: Set<UInt32> = []
        for index in 0..<3 {
            let response = try #require(await mtSetup(handler, request: mtSetupRequest(sessionID: UUID(), videoPort: UInt16(5200 + index * 2), audioPort: UInt16(5201 + index * 2))))
            let videoSSRC = try #require(response.videoSSRC)
            let audioSSRC = try #require(response.audioSSRC)
            #expect(!seen.contains(videoSSRC))
            #expect(!seen.contains(audioSSRC))
            seen.insert(videoSSRC)
            seen.insert(audioSSRC)
        }
        #expect(seen.count == 6)
    }

    @Test("start reconfigures an active session in place")
    func reconfigure() async throws {
        let handler = mtHandler()
        let sessionID = UUID()
        let setup = try #require(await mtSetup(handler, request: mtSetupRequest(sessionID: sessionID)))
        let first = try #require(await mtControl(handler, HKSV1799RTPStreamingControlCommand(
            sessionID: sessionID, command: .start, videoTier: 1, videoSSRC: setup.videoSSRC, audioTier: 1, audioSSRC: setup.audioSSRC
        )))
        #expect(first.status == .success)
        let second = try #require(await mtControl(handler, HKSV1799RTPStreamingControlCommand(
            sessionID: sessionID, command: .start, videoTier: 2, videoSSRC: setup.videoSSRC, audioTier: 1, audioSSRC: setup.audioSSRC
        )))
        #expect(second.status == .success)
        #expect(await handler.isStarted(sessionID: sessionID))
        #expect(await handler.activeVideoTier(sessionID: sessionID) == 2)
    }

    @Test("StatusActive combines streamingEnabled and HomeKitCameraActive")
    func statusActive() async throws {
        let handler = mtHandler()
        let readStatus = {
            await handler.handleRead(serviceType: "8031", characteristic: mtCharacteristic(type: HAPCharacteristicType.statusActive, format: .bool))
        }
        guard case .success(.bool(true)) = await readStatus() else { Issue.record("initial StatusActive not true"); return }
        _ = await mtWrite(handler, type: "8041", value: .bool(false))
        guard case .success(.bool(false)) = await readStatus() else { Issue.record("StatusActive not false after StreamingEnabled off"); return }
        _ = await mtWrite(handler, type: "8041", value: .bool(true))
        _ = await handler.setCameraActive(false)
        guard case .success(.bool(false)) = await readStatus() else { Issue.record("StatusActive not false after camera inactive"); return }
        _ = await handler.setCameraActive(true)
        guard case .success(.bool(true)) = await readStatus() else { Issue.record("StatusActive not true after reactivation"); return }
    }
}

// MARK: - Tier derivation and profile

@Suite("HAP multi-tier tiers and profile")
struct HAPMultiTierTierTests {
    private func spec(resolution: String, codec: String) -> HAPCameraAccessorySpec {
        HAPCameraAccessorySpec(
            id: "tier-cam", name: "Porch",
            streaming: .live(resolution: resolution),
            streamCount: 1, hksvVersion: .new17_99, codec: codec
        )
    }

    @Test("4K HEVC tiers: ids 1-3, native/medium/low, guide bitrates")
    func tiers4KHEVC() throws {
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec(resolution: "3840×2160", codec: "H.265"))
        #expect(tiers.codec == .h265)
        #expect(tiers.payloadType == 99)
        #expect(tiers.tiers.map(\.id) == [1, 2, 3])
        #expect(tiers.tiers.map(\.quality) == [.high, .medium, .low])
        #expect(tiers.tiers.map { "\($0.width)×\($0.height)" } == ["3840×2160", "1920×1080", "640×360"])
        #expect(tiers.tiers.map(\.frameRate) == [30, 30, 15])
        #expect(tiers.tiers.map(\.targetBitrateKbps) == [4500, 1700, 180])
    }

    @Test("1080p H.264 source still advertises H.265 live tiers")
    func tiers1080H264() throws {
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec(resolution: "1920×1080", codec: "H.264"))
        #expect(tiers.codec == .h265)
        #expect(tiers.tiers.map { "\($0.width)×\($0.height)" } == ["1920×1080", "1280×720", "640×360"])
    }

    @Test("small cameras expose a single native tier")
    func tiers360() throws {
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec(resolution: "640×360", codec: "H.264"))
        #expect(tiers.tiers.count == 1)
        #expect(tiers.tiers.first?.id == 1)
    }

    @Test("audio tier is a single 48 kHz Opus tier on payload type 110")
    func audioTier() throws {
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedAudioStreamTiers()
        #expect(tiers.codec == .opus)
        #expect(tiers.payloadType == 110)
        #expect(tiers.tiers.count == 1)
        let tier = try #require(tiers.tiers.first)
        #expect(tier.id == 1)
        #expect(tier.targetBitrateBps == 24_000)
        #expect(tier.sampleRate == .khz48)
        #expect(tier.bitDepth == .bits16)
        #expect(tier.packetTimeMs == 20)
        #expect(tier.channels == 1)
    }

    @Test("17.99 profile advertises 8031 with the multi-tier characteristics")
    func profile() throws {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec(resolution: "1920×1080", codec: "H.264"))
        let service = try #require(accessory.services.first(where: { $0.type == "8031" }))
        #expect(service.characteristics.map(\.type) == ["8041", "75", "8043", "8044", "116", "118", "8045", "805B"])
        #expect(service.characteristics.first(where: { $0.type == "8041" })?.perms
                == [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify])
        #expect(service.characteristics.first(where: { $0.type == "75" })?.perms == [.pairedRead, .notify])
        #expect(service.characteristics.first(where: { $0.type == "8043" })?.perms == [.pairedRead])
        #expect(service.characteristics.first(where: { $0.type == "118" })?.perms == [.pairedRead, .pairedWrite, .writeResponse])
        #expect(service.characteristics.first(where: { $0.type == "8045" })?.perms == [.pairedRead, .pairedWrite, .writeResponse])
        let videoChar = try #require(service.characteristics.first(where: { $0.type == "8043" }))
        guard case .string(let base64)? = videoChar.value, let data = Data(base64Encoded: base64) else {
            Issue.record("8043 has no base64 value"); return
        }
        let decoded = try HKSV1799SupportedVideoStreamTiers(tlv: data)
        #expect(decoded.codec == .h265)
        #expect(decoded.tiers.map(\.id) == [1, 2, 3])
        let sensorChar = try #require(service.characteristics.first(where: { $0.type == "805B" }))
        guard case .string(let sensorBase64)? = sensorChar.value, let sensorData = Data(base64Encoded: sensorBase64) else {
            Issue.record("805B has no base64 value"); return
        }
        #expect(sensorData == HAPUUIDBytes.data(from: HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "tier-cam")))
    }

    @Test("classic profile does not advertise 8031")
    func classicNoMultiTier() {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(
            aid: 2, spec: HAPCameraAccessorySpec(id: "classic-cam", name: "Porch", streamCount: 1)
        )
        #expect(!accessory.services.map(\.type).contains("8031"))
    }
}

// MARK: - Streamer

@Suite("HAP multi-tier streamer")
struct HAPMultiTierStreamerTests {
    private func makeStreamer(
        transport: HAPStreamingRecordingTransport,
        videoKeys: HAPSRTPKeys,
        audioKeys: HAPSRTPKeys,
        videoSSRC: UInt32 = 1111,
        audioSSRC: UInt32 = 2222,
        codec: HKSV1799VideoCodec = .h264
    ) -> HAPMultiTierStreamer {
        let tier = HKSV1799VideoStreamTier(id: 1, quality: .high, targetBitrateKbps: 1700, width: 1920, height: 1080, frameRate: 30)
        return HAPMultiTierStreamer(
            configuration: HAPMultiTierStreamerConfiguration(
                videoTier: tier,
                audioTier: HAPCameraAccessoryBuilder.hksv1799SupportedAudioStreamTiers().tiers.first,
                codec: codec,
                nativeWidth: 1920, nativeHeight: 1080,
                nativeCodec: codec,
                videoSSRC: videoSSRC,
                audioSSRC: audioSSRC
            ),
            videoSRTPKeys: videoKeys,
            audioSRTPKeys: audioKeys,
            transport: transport
        )
    }

    @Test("pass-through requires tier codec to match the native source codec")
    func passThroughRequiresCodecMatch() {
        let tier = HKSV1799VideoStreamTier(id: 1, quality: .high, targetBitrateKbps: 4500, width: 3840, height: 2160, frameRate: 30)
        func configuration(nativeCodec: HKSV1799VideoCodec) -> HAPMultiTierStreamerConfiguration {
            HAPMultiTierStreamerConfiguration(
                videoTier: tier,
                audioTier: nil,
                codec: .h265,
                nativeWidth: 3840, nativeHeight: 2160,
                nativeCodec: nativeCodec,
                videoSSRC: 1111, audioSSRC: 2222
            )
        }
        // H.265 source at native resolution passes through; an H.264 source
        // must transcode even though the resolution matches.
        #expect(configuration(nativeCodec: .h265).isPassThrough)
        #expect(!configuration(nativeCodec: .h264).isPassThrough)
    }

    @Test("pass-through packetizes keyframes and waits for one before deltas")
    func passThroughAndKeyframeGate() async throws {
        let transport = HAPStreamingRecordingTransport()
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let streamer = makeStreamer(transport: transport, videoKeys: videoKeys, audioKeys: audioKeys)

        await streamer.feedVideo(mtDelta(at: 0.0))
        #expect(transport.video.isEmpty)

        await streamer.feedVideo(mtKeyframe(at: 0.033))
        #expect(!transport.video.isEmpty)
        await streamer.feedVideo(mtDelta(at: 0.066))
        #expect(transport.video.count > 1)

        // SRTCP sender reports share the video channel (payload type 200);
        // only payload type 99 datagrams are SRTP video packets.
        let videoDatagrams = transport.video.filter { $0.count > 1 && ($0[1] & 0x7F) == 99 }
        #expect(transport.video.count > videoDatagrams.count)
        var receiver = HAPSRTPContext(keys: videoKeys)
        var headers: [HAPRTPHeader] = []
        for datagram in videoDatagrams {
            let plain = try receiver.unprotect(datagram)
            headers.append(try #require(HAPRTPHeader(packet: plain)))
        }
        #expect(headers.allSatisfy { $0.payloadType == 99 && $0.ssrc == 1111 })
        // Sequence numbers advance by one per packet.
        for pair in zip(headers, headers.dropFirst()) {
            #expect(pair.1.sequenceNumber == pair.0.sequenceNumber &+ 1)
        }
        let stats = await streamer.currentStatistics()
        #expect(stats.videoKeyframesSent == 1)
        #expect(stats.protectionFailures == 0)
        await streamer.stop()
        #expect(transport.isClosed)
    }

    @Test("stop drops further samples")
    func stopDrops() async throws {
        let transport = HAPStreamingRecordingTransport()
        let streamer = makeStreamer(transport: transport, videoKeys: try hapStreamingTestKeys(3), audioKeys: try hapStreamingTestKeys(4))
        await streamer.stop()
        await streamer.feedVideo(mtKeyframe(at: 0.0))
        #expect(transport.video.isEmpty)
        #expect(await streamer.isStopped)
    }
}
