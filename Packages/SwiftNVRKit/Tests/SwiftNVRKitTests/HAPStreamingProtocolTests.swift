import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP legacy streaming protocol TLVs")
struct HAPStreamingProtocolTests {
    private let sessionUUID = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!

    // Hand-assembled fixtures following HAP spec tables 9-7 ... 9-16 (little-endian integers,
    // nested TLV8 values).

    /// SetupEndpoints write: UUID, controller 192.168.1.10:50000/50002, video key 0x00...0x0F +
    /// salt 0x10...0x1D, audio key 0x20...0x2F + salt 0x30...0x3D.
    private let setupRequestHex = "011000112233445566778899AABBCCDDEEFF"
        + "0319" + "010100" + "020C3139322E3136382E312E3130" + "030250C3" + "040252C3"
        + "0425" + "010100" + "0210000102030405060708090A0B0C0D0E0F" + "030E101112131415161718191A1B1C1D"
        + "0525" + "010100" + "0210202122232425262728292A2B2C2D2E2F" + "030E303132333435363738393A3B3C3D"

    /// SetupEndpoints successful read response: same UUID, status 0, accessory 10.0.0.5:60000/60002,
    /// video key 0xA0...0xAF + salt 0xB0...0xBD, audio key 0xC0...0xCF + salt 0xD0...0xDD,
    /// video SSRC 0x11223344, audio SSRC 0x55667788.
    private let setupResponseHex = "011000112233445566778899AABBCCDDEEFF"
        + "020100"
        + "0315" + "010100" + "020831302E302E302E35" + "030260EA" + "040262EA"
        + "0425" + "010100" + "0210A0A1A2A3A4A5A6A7A8A9AAABACADAEAF" + "030EB0B1B2B3B4B5B6B7B8B9BABBBCBD"
        + "0525" + "010100" + "0210C0C1C2C3C4C5C6C7C8C9CACBCCCDCECF" + "030ED0D1D2D3D4D5D6D7D8D9DADBDCDD"
        + "060444332211"
        + "070488776655"

    /// SelectedRTPStreamConfiguration Start command:
    /// video H.264 main@4.0 non-interleaved, 1920x1080@30, PT 99, SSRC 0x11223344, 2000 kbps,
    /// RTCP 0.5 s, max MTU 1378; audio Opus 1ch VBR 16 kHz 20 ms, PT 110, SSRC 0x55667788,
    /// 24 kbps, RTCP 5.0 s, comfort noise PT 13, comfort noise off.
    private let selectedStartHex = "0115" + "011000112233445566778899AABBCCDDEEFF" + "020101"
        + "0234"
        + "010100"
        + "0209" + "010101" + "020102" + "030100"
        + "030B" + "01028007" + "02023804" + "03011E"
        + "0417" + "010163" + "020444332211" + "0302D007" + "04040000003F" + "05026205"
        + "032C"
        + "010103"
        + "020C" + "010101" + "020100" + "030101" + "040114"
        + "0316" + "01016E" + "020488776655" + "03021800" + "04040000A040" + "06010D"
        + "040100"

    private let selectedEndHex = "0115" + "011000112233445566778899AABBCCDDEEFF" + "020100"

    private func makeRequest() throws -> HAPLegacySetupEndpointsRequest {
        try HAPLegacySetupEndpointsRequest(tlv: hexData(setupRequestHex))
    }

    // MARK: Setup Endpoints request

    @Test("SetupEndpoints request fixture parses all fields and re-encodes byte for byte")
    func setupRequestFixture() throws {
        let request = try makeRequest()
        #expect(request.sessionID == sessionUUID)
        #expect(request.controllerAddress == HAPLegacyEndpointAddress(
            ipVersion: .ipv4, address: "192.168.1.10", videoRTPPort: 50000, audioRTPPort: 50002))
        #expect(request.controllerAddress.isIPv6 == false)
        #expect(request.videoSRTP.cryptoSuite == .aesCM128HMACSHA1_80)
        #expect(request.videoSRTP.masterKey == hexData("000102030405060708090A0B0C0D0E0F"))
        #expect(request.videoSRTP.masterSalt == hexData("101112131415161718191A1B1C1D"))
        #expect(request.audioSRTP.masterKey == hexData("202122232425262728292A2B2C2D2E2F"))
        #expect(request.audioSRTP.masterSalt == hexData("303132333435363738393A3B3C3D"))
        #expect(request.encodedTLV == hexData(setupRequestHex))

        let keys = try #require(request.videoSRTP.srtpKeys)
        #expect(keys == (try HAPSRTPKeys(masterKey: request.videoSRTP.masterKey, masterSalt: request.videoSRTP.masterSalt)))
        #expect(request.audioSRTP.srtpKeys != keys)
    }

    @Test("SetupEndpoints request round-trips IPv6 controller addresses")
    func setupRequestIPv6() throws {
        let request = HAPLegacySetupEndpointsRequest(
            sessionID: sessionUUID,
            controllerAddress: HAPLegacyEndpointAddress(address: "fd00::1", videoRTPPort: 6000, audioRTPPort: 6002),
            videoSRTP: HAPLegacySRTPParameters(masterKey: Data(repeating: 0x11, count: 16), masterSalt: Data(repeating: 0x22, count: 14)),
            audioSRTP: HAPLegacySRTPParameters(masterKey: Data(repeating: 0x33, count: 16), masterSalt: Data(repeating: 0x44, count: 14))
        )
        #expect(request.controllerAddress.ipVersion == .ipv6)
        #expect(request.controllerAddress.isIPv6)
        let encoded = request.encodedTLV
        let decoded = try HAPLegacySetupEndpointsRequest(tlv: encoded)
        #expect(decoded == request)
        #expect(decoded.controllerAddress.address == "fd00::1")
        #expect(decoded.controllerAddress.videoRTPPort == 6000)
        #expect(decoded.controllerAddress.audioRTPPort == 6002)

        // Address convenience initializer infers the version from the string.
        #expect(HAPLegacyEndpointAddress(address: "10.0.0.1", videoRTPPort: 1, audioRTPPort: 2).ipVersion == .ipv4)
        #expect(HAPLegacyEndpointAddress(address: "::1", videoRTPPort: 1, audioRTPPort: 2).ipVersion == .ipv6)
    }

    @Test("SetupEndpoints request rejects missing fields, bad lengths and unknown versions")
    func setupRequestErrors() throws {
        // Missing Session ID.
        let noSession = TLV8([
            TLV8.Item(type: 0x03, value: HAPLegacyEndpointAddress(address: "10.0.0.2", videoRTPPort: 1, audioRTPPort: 2).encodedTLV),
            TLV8.Item(type: 0x04, value: HAPLegacySRTPParameters.random().encodedTLV),
            TLV8.Item(type: 0x05, value: HAPLegacySRTPParameters.random().encodedTLV),
        ]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("Session ID", tag: 0x01)) {
            _ = try HAPLegacySetupEndpointsRequest(tlv: noSession)
        }

        // Session ID of 15 bytes.
        var items = try TLV8(data: hexData(setupRequestHex)).items
        items[0].value = Data(items[0].value.prefix(15))
        #expect(throws: HAPLegacyStreamingProtocolError.invalidLength(field: "Session ID", expected: 16, actual: 15)) {
            _ = try HAPLegacySetupEndpointsRequest(tlv: TLV8(items).encoded)
        }

        // Unknown IP version 2 in the controller address.
        let badAddress = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x02])),
            TLV8.Item(type: 0x02, string: "10.0.0.2"),
            TLV8.Item(type: 0x03, value: Data([0x01, 0x00])),
            TLV8.Item(type: 0x04, value: Data([0x02, 0x00])),
        ]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("IP address version", tag: 0x01)) {
            _ = try HAPLegacyEndpointAddress(tlv: badAddress)
        }

        // Unknown SRTP crypto suite 9.
        let badSuite = TLV8([
            TLV8.Item(type: 0x01, value: Data([0x09])),
            TLV8.Item(type: 0x02, value: Data(repeating: 0, count: 16)),
            TLV8.Item(type: 0x03, value: Data(repeating: 0, count: 14)),
        ]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("SRTP crypto suite", tag: 0x01)) {
            _ = try HAPLegacySRTPParameters(tlv: badSuite)
        }

        // Truncated outer and nested TLV8 data.
        #expect(throws: HAPLegacyStreamingProtocolError.malformedTLV) {
            _ = try HAPLegacySetupEndpointsRequest(tlv: Data([0x01, 0x10, 0x00]))
        }
        var addressItems = try TLV8(data: HAPLegacyEndpointAddress(address: "10.0.0.2", videoRTPPort: 1, audioRTPPort: 2).encodedTLV).items
        addressItems[2].value = Data([0x01]) // video port needs 2 bytes
        var corrupted = try TLV8(data: hexData(setupRequestHex)).items
        corrupted[1].value = TLV8(addressItems).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidLength(field: "Video RTP port", expected: 2, actual: 1)) {
            _ = try HAPLegacySetupEndpointsRequest(tlv: TLV8(corrupted).encoded)
        }
        #expect(throws: HAPLegacyStreamingProtocolError.malformedTLV) {
            _ = try HAPLegacyEndpointAddress(tlv: Data([0x01, 0x05, 0x00]))
        }
    }

    // MARK: Setup Endpoints response

    @Test("SetupEndpoints response fixture parses all fields and re-encodes byte for byte")
    func setupResponseFixture() throws {
        let response = try HAPLegacySetupEndpointsResponse(tlv: hexData(setupResponseHex))
        #expect(response.sessionID == sessionUUID)
        #expect(response.status == .success)
        #expect(response.accessoryAddress == HAPLegacyEndpointAddress(
            ipVersion: .ipv4, address: "10.0.0.5", videoRTPPort: 60000, audioRTPPort: 60002))
        #expect(response.videoSRTP?.masterKey == hexData("A0A1A2A3A4A5A6A7A8A9AAABACADAEAF"))
        #expect(response.videoSRTP?.masterSalt == hexData("B0B1B2B3B4B5B6B7B8B9BABBBCBD"))
        #expect(response.audioSRTP?.masterKey == hexData("C0C1C2C3C4C5C6C7C8C9CACBCCCDCECF"))
        #expect(response.audioSRTP?.masterSalt == hexData("D0D1D2D3D4D5D6D7D8D9DADBDCDD"))
        #expect(response.videoSSRC == 0x1122_3344)
        #expect(response.audioSSRC == 0x5566_7788)
        #expect(response.encodedTLV == hexData(setupResponseHex))

        // Top-level tag order: session, status, address, video SRTP, audio SRTP, video SSRC, audio SSRC.
        let outer = try TLV8(data: hexData(setupResponseHex))
        #expect(outer.items.map(\.type) == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
    }

    @Test("respond(to:) builds the accessory reply with fresh keys, random SSRCs and echoed address")
    func setupRespond() throws {
        let request = try makeRequest()
        let response = HAPLegacySetupEndpointsResponse.respond(to: request)
        #expect(response.sessionID == request.sessionID)
        #expect(response.status == .success)
        // Without an accessory listener address the controller's address and ports are echoed with
        // the same IP version (HAP-python behavior; also simplest for send-only accessories).
        #expect(response.accessoryAddress?.ipVersion == request.controllerAddress.ipVersion)
        #expect(response.accessoryAddress == request.controllerAddress)
        #expect(response.videoSRTP?.cryptoSuite == .aesCM128HMACSHA1_80)
        #expect(response.videoSRTP?.masterKey.count == 16)
        #expect(response.videoSRTP?.masterSalt.count == 14)
        #expect(response.audioSRTP?.masterKey.count == 16)
        #expect(response.audioSRTP?.masterSalt.count == 14)
        // Fresh key material, not the controller's keys.
        #expect(response.videoSRTP?.masterKey != request.videoSRTP.masterKey)
        #expect(response.videoSRTP?.masterSalt != request.videoSRTP.masterSalt)
        #expect(response.videoSRTP?.masterKey != response.audioSRTP?.masterKey)
        let videoKeys = try #require(response.videoSRTP?.srtpKeys)
        let audioKeys = try #require(response.audioSRTP?.srtpKeys)

        // The announced keys really drive SRTP for both directions.
        var sender = HAPSRTPContext(keys: videoKeys)
        var receiver = HAPSRTPContext(keys: videoKeys)
        let rtp = makePlainRTP(sequence: 1, timestamp: 90, ssrc: try #require(response.videoSSRC), payload: Data([1, 2, 3]))
        #expect(try receiver.unprotect(try sender.protect(rtp)) == rtp)
        var audioSender = HAPSRTPContext(keys: audioKeys)
        var audioReceiver = HAPSRTPContext(keys: audioKeys)
        let audioRTP = makePlainRTP(payloadType: 110, sequence: 1, timestamp: 960, ssrc: try #require(response.audioSSRC), payload: Data([4, 5]))
        #expect(try audioReceiver.unprotect(try audioSender.protect(audioRTP)) == audioRTP)

        // Round trip through the wire format.
        let decoded = try HAPLegacySetupEndpointsResponse(tlv: response.encodedTLV)
        #expect(decoded == response)

        // Two responses never share key material.
        let second = HAPLegacySetupEndpointsResponse.respond(to: request)
        #expect(second.videoSRTP?.masterKey != response.videoSRTP?.masterKey)

        // A supplied accessory address (e.g. the accessory's RTCP/talkback listener) is used verbatim.
        let ownAddress = HAPLegacyEndpointAddress(ipVersion: .ipv4, address: "10.0.0.5", videoRTPPort: 60000, audioRTPPort: 60002)
        let custom = HAPLegacySetupEndpointsResponse.respond(to: request, accessoryAddress: ownAddress)
        #expect(custom.accessoryAddress == ownAddress)
    }

    @Test("respond(to:) with fixed inputs reproduces the fixture exactly")
    func setupRespondDeterministic() throws {
        let request = try makeRequest()
        let response = HAPLegacySetupEndpointsResponse.respond(
            to: request,
            accessoryAddress: HAPLegacyEndpointAddress(ipVersion: .ipv4, address: "10.0.0.5", videoRTPPort: 60000, audioRTPPort: 60002),
            videoSRTP: HAPLegacySRTPParameters(masterKey: hexData("A0A1A2A3A4A5A6A7A8A9AAABACADAEAF"), masterSalt: hexData("B0B1B2B3B4B5B6B7B8B9BABBBCBD")),
            audioSRTP: HAPLegacySRTPParameters(masterKey: hexData("C0C1C2C3C4C5C6C7C8C9CACBCCCDCECF"), masterSalt: hexData("D0D1D2D3D4D5D6D7D8D9DADBDCDD")),
            videoSSRC: 0x1122_3344,
            audioSSRC: 0x5566_7788
        )
        #expect(response.encodedTLV == hexData(setupResponseHex))
    }

    @Test("SetupEndpoints refusals only carry session ID and status")
    func setupRefusals() throws {
        let request = try makeRequest()
        let busy = HAPLegacySetupEndpointsResponse.refuse(request)
        #expect(busy.status == .busy)
        #expect(busy.encodedTLV == hexData("0110" + "00112233445566778899AABBCCDDEEFF" + "020101"))
        #expect(try HAPLegacySetupEndpointsResponse(tlv: busy.encodedTLV) == busy)

        let error = HAPLegacySetupEndpointsResponse.refuse(request, status: .error)
        #expect(error.encodedTLV == hexData("0110" + "00112233445566778899AABBCCDDEEFF" + "020102"))

        // Read before any write: Status = Error without a session identifier.
        #expect(HAPLegacySetupEndpointsResponse.notConfigured.encodedTLV == hexData("020102"))
        let parsedNotConfigured = try HAPLegacySetupEndpointsResponse(tlv: hexData("020102"))
        #expect(parsedNotConfigured == .notConfigured)
        #expect(parsedNotConfigured.sessionID == nil)
        #expect(parsedNotConfigured.status == .error)
        #expect(parsedNotConfigured.accessoryAddress == nil)
    }

    @Test("SetupEndpoints response parse validates success fields and status values")
    func setupResponseErrors() throws {
        var items = try TLV8(data: hexData(setupResponseHex)).items
        // Drop the video SSRC (tag 0x07 is audio SSRC; index 5 is video SSRC tag 0x06).
        let videoSSRCIndex = try #require(items.firstIndex(where: { $0.type == 0x06 }))
        items.remove(at: videoSSRCIndex)
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("SynchronizationSource for Video", tag: 0x06)) {
            _ = try HAPLegacySetupEndpointsResponse(tlv: TLV8(items).encoded)
        }

        let unknownStatus = TLV8([TLV8.Item(type: 0x02, value: Data([0x03]))]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Status", tag: 0x02)) {
            _ = try HAPLegacySetupEndpointsResponse(tlv: unknownStatus)
        }
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("Status", tag: 0x02)) {
            _ = try HAPLegacySetupEndpointsResponse(tlv: TLV8([TLV8.Item(type: 0x01, value: sessionUUID.hapBytes)]).encoded)
        }
        // SSRC fields must be four bytes little-endian.
        var badSSRC = try TLV8(data: hexData(setupResponseHex)).items
        let audioIndex = try #require(badSSRC.firstIndex(where: { $0.type == 0x07 }))
        badSSRC[audioIndex].value = Data([0x01, 0x02])
        #expect(throws: HAPLegacyStreamingProtocolError.invalidLength(field: "SynchronizationSource for Audio", expected: 4, actual: 2)) {
            _ = try HAPLegacySetupEndpointsResponse(tlv: TLV8(badSSRC).encoded)
        }
    }

    // MARK: Streaming Status

    @Test("StreamingStatus encodes and parses available, in use and unavailable")
    func streamingStatus() throws {
        #expect(HAPLegacyStreamingStatus.available.encodedTLV == hexData("010100"))
        #expect(HAPLegacyStreamingStatus.inUse.encodedTLV == hexData("010101"))
        #expect(HAPLegacyStreamingStatus.unavailable.encodedTLV == hexData("010102"))
        #expect(try HAPLegacyStreamingStatus(tlv: hexData("010100")) == .available)
        #expect(try HAPLegacyStreamingStatus(tlv: hexData("010101")) == .inUse)
        #expect(try HAPLegacyStreamingStatus(tlv: hexData("010102")) == .unavailable)
        // Matches the static TLV the accessory database builder ships for a free stream.
        #expect(HAPCameraAccessoryBuilder.cameraAccessory(
            aid: 2,
            spec: HAPCameraAccessorySpec(id: "cam", name: "Cam")
        ).services
            .first(where: { $0.type == HAPServiceType.cameraRTPStreamManagement })?
            .characteristics.first(where: { $0.type == HAPCharacteristicType.streamingStatus })?
            .value == .string(HAPLegacyStreamingStatus.available.encodedTLV.base64EncodedString()))

        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Status", tag: 0x01)) {
            _ = try HAPLegacyStreamingStatus(tlv: hexData("010103"))
        }
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("Status", tag: 0x01)) {
            _ = try HAPLegacyStreamingStatus(tlv: Data())
        }
        #expect(throws: HAPLegacyStreamingProtocolError.invalidLength(field: "Status", expected: 1, actual: 2)) {
            _ = try HAPLegacyStreamingStatus(tlv: hexData("01020001"))
        }
    }

    // MARK: Selected RTP Stream Configuration

    @Test("SelectedRTPStreamConfiguration Start fixture parses and re-encodes byte for byte")
    func selectedStartFixture() throws {
        let config = try HAPLegacySelectedStreamConfiguration(tlv: hexData(selectedStartHex))
        #expect(config.sessionControl.sessionID == sessionUUID)
        #expect(config.sessionControl.command == .start)
        #expect(config.sessionControl.encodedTLV == hexData("0110" + "00112233445566778899AABBCCDDEEFF" + "020101"))

        let video = try #require(config.video)
        #expect(video.codecType == HAPLegacySelectedVideoParameters.codecH264)
        #expect(video.profileID == HAPLegacySelectedVideoParameters.profileMain)
        #expect(video.level == HAPLegacySelectedVideoParameters.level4_0)
        #expect(video.packetizationMode == HAPLegacySelectedVideoParameters.packetizationNonInterleaved)
        #expect(video.width == 1920)
        #expect(video.height == 1080)
        #expect(video.frameRate == 30)
        #expect(video.rtp.payloadType == 99)
        #expect(video.rtp.ssrc == 0x1122_3344)
        #expect(video.rtp.maximumBitrate == 2000)
        #expect(video.rtp.minimumRTCPInterval == 0.5)
        #expect(video.rtp.maximumMTU == 1378)
        #expect(video.rtp.comfortNoisePayloadType == nil)
        // Video attributes are little-endian: width 1920 = 0x0780 -> 80 07, height 1080 -> 38 04.
        #expect(video.encodedTLV == hexData(
            "010100"
                + "0209010101020102030100"
                + "030B010280070202380403011E"
                + "04170101630204443322110302D00704040000003F05026205"
        ))
        // Video RTP parameters carry tags 1...5 but never the audio-only comfort noise tag 6.
        let videoRTPData = try #require(TLV8(data: video.encodedTLV).value(ofType: 0x04))
        let videoRTPTags = try TLV8(data: videoRTPData).items.map(\.type)
        #expect(videoRTPTags == [0x01, 0x02, 0x03, 0x04, 0x05])

        let audio = try #require(config.audio)
        #expect(audio.codecType == HAPLegacySelectedAudioParameters.codecOpus)
        #expect(audio.channels == 1)
        #expect(audio.bitrateMode == HAPLegacySelectedAudioParameters.bitrateVariable)
        #expect(audio.sampleRate == HAPLegacySelectedAudioParameters.sampleRate16kHz)
        #expect(audio.sampleRateHertz == 16_000)
        #expect(audio.packetTime == 20)
        #expect(audio.comfortNoise == false)
        #expect(audio.rtp.payloadType == 110)
        #expect(audio.rtp.ssrc == 0x5566_7788)
        #expect(audio.rtp.maximumBitrate == 24)
        #expect(audio.rtp.minimumRTCPInterval == 5.0)
        #expect(audio.rtp.maximumMTU == nil)
        #expect(audio.rtp.comfortNoisePayloadType == 13)
        #expect(audio.encodedTLV == hexData(
            "010103"
                + "020C010101020100030101040114"
                + "031601016E0204887766550302180004040000A04006010D"
                + "040100"
        ))
        #expect(audio.encodedTLV.count == 44)

        #expect(config.encodedTLV == hexData(selectedStartHex))
        #expect(config.encodedTLV.count == 123)
    }

    @Test("SelectedRTPStreamConfiguration control commands and factories round trip")
    func selectedControlCommands() throws {
        #expect(HAPLegacyStreamCommand.end.rawValue == 0)
        #expect(HAPLegacyStreamCommand.start.rawValue == 1)
        #expect(HAPLegacyStreamCommand.suspend.rawValue == 2)
        #expect(HAPLegacyStreamCommand.resume.rawValue == 3)
        #expect(HAPLegacyStreamCommand.reconfigure.rawValue == 4)

        let end = try HAPLegacySelectedStreamConfiguration(tlv: hexData(selectedEndHex))
        #expect(end.sessionControl.command == .end)
        #expect(end.sessionControl.sessionID == sessionUUID)
        #expect(end.video == nil)
        #expect(end.audio == nil)
        #expect(end.encodedTLV == hexData(selectedEndHex))
        #expect(HAPLegacySelectedStreamConfiguration.ending(sessionID: sessionUUID).encodedTLV == hexData(selectedEndHex))

        let start = try HAPLegacySelectedStreamConfiguration(tlv: hexData(selectedStartHex))
        let video = try #require(start.video)
        let audio = try #require(start.audio)
        let rebuilt = HAPLegacySelectedStreamConfiguration.starting(sessionID: sessionUUID, video: video, audio: audio)
        #expect(rebuilt == start)
        #expect(rebuilt.encodedTLV == hexData(selectedStartHex))

        let suspend = HAPLegacySelectedStreamConfiguration.suspending(sessionID: sessionUUID)
        #expect(try HAPLegacySelectedStreamConfiguration(tlv: suspend.encodedTLV) == suspend)
        #expect(try HAPLegacySelectedStreamConfiguration(tlv: suspend.encodedTLV).sessionControl.command == .suspend)
        let resume = HAPLegacySelectedStreamConfiguration.resuming(sessionID: sessionUUID)
        #expect(try HAPLegacySelectedStreamConfiguration(tlv: resume.encodedTLV).sessionControl.command == .resume)

        let reconfigure = HAPLegacySelectedStreamConfiguration.reconfiguring(sessionID: sessionUUID, video: video)
        let decodedReconfigure = try HAPLegacySelectedStreamConfiguration(tlv: reconfigure.encodedTLV)
        #expect(decodedReconfigure.sessionControl.command == .reconfigure)
        #expect(decodedReconfigure.video == video)
        #expect(decodedReconfigure.audio == nil)
    }

    @Test("Selected RTP Stream Configuration parse validates nested fields")
    func selectedErrors() throws {
        // Missing session control.
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("Session Control", tag: 0x01)) {
            _ = try HAPLegacySelectedStreamConfiguration(tlv: TLV8([TLV8.Item(type: 0x02, value: Data([0x01]))]).encoded)
        }
        // Unknown command 9.
        let badCommand = TLV8([TLV8.Item(type: 0x01, value: TLV8([
            TLV8.Item(type: 0x01, value: sessionUUID.hapBytes),
            TLV8.Item(type: 0x02, value: Data([0x09])),
        ]).encoded)]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Command", tag: 0x02)) {
            _ = try HAPLegacySelectedStreamConfiguration(tlv: badCommand)
        }
        // Session Control without a session ID.
        let noSessionID = TLV8([TLV8.Item(type: 0x01, value: TLV8([TLV8.Item(type: 0x02, value: Data([0x01]))]).encoded)]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("Session Identifier", tag: 0x01)) {
            _ = try HAPLegacySelectedStreamConfiguration(tlv: noSessionID)
        }

        // Interleaved packetization mode is not supported by HAP.
        let video = try #require(try HAPLegacySelectedStreamConfiguration(tlv: hexData(selectedStartHex)).video)
        var videoItems = try TLV8(data: video.encodedTLV).items
        let codecParamsIndex = try #require(videoItems.firstIndex(where: { $0.type == 0x02 }))
        var codecParams = try TLV8(data: videoItems[codecParamsIndex].value).items
        codecParams[2].value = Data([0x01])
        videoItems[codecParamsIndex].value = TLV8(codecParams).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Video Packetization Mode", tag: 0x03)) {
            _ = try HAPLegacySelectedVideoParameters(tlv: TLV8(videoItems).encoded)
        }

        // Width with the wrong byte count (start again from the valid video TLV).
        videoItems = try TLV8(data: video.encodedTLV).items
        let attributeIndex = try #require(videoItems.firstIndex(where: { $0.type == 0x03 }))
        var attributes = try TLV8(data: videoItems[attributeIndex].value).items
        attributes[0].value = Data([0x80])
        videoItems[attributeIndex].value = TLV8(attributes).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.invalidLength(field: "Image Width", expected: 2, actual: 1)) {
            _ = try HAPLegacySelectedVideoParameters(tlv: TLV8(videoItems).encoded)
        }

        // Unsupported video codec type (HEVC = 1).
        var codecItems = try TLV8(data: video.encodedTLV).items
        codecItems[0].value = Data([0x01])
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Selected Video Codec type", tag: 0x01)) {
            _ = try HAPLegacySelectedVideoParameters(tlv: TLV8(codecItems).encoded)
        }

        // Comfort Noise must be a boolean byte.
        let audio = try #require(try HAPLegacySelectedStreamConfiguration(tlv: hexData(selectedStartHex)).audio)
        var audioItems = try TLV8(data: audio.encodedTLV).items
        audioItems[3].value = Data([0x02])
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Comfort Noise", tag: 0x04)) {
            _ = try HAPLegacySelectedAudioParameters(tlv: TLV8(audioItems).encoded)
        }
        // Payload type must fit in seven bits.
        var rtpItems = try TLV8(data: audio.rtp.encodedTLV).items
        rtpItems[0].value = Data([0x80])
        #expect(throws: HAPLegacyStreamingProtocolError.invalidField("Payload type", tag: 0x01)) {
            _ = try HAPLegacyRTPParameters(tlv: TLV8(rtpItems).encoded)
        }
    }

    @Test("audio codec parameters default to 1 channel, VBR and 20 ms when optional tags are absent")
    func audioParameterDefaults() throws {
        let codecParams = TLV8([
            TLV8.Item(type: 0x03, value: Data([0x02])), // 24 kHz only
        ]).encoded
        let rtp = TLV8([
            TLV8.Item(type: 0x01, value: Data([110])),
            TLV8.Item(type: 0x02, value: Data([0x78, 0x56, 0x34, 0x12])),
            TLV8.Item(type: 0x03, value: Data([0x18, 0x00])),
            TLV8.Item(type: 0x04, value: Data([0x00, 0x00, 0xA0, 0x40])),
        ]).encoded
        let audioTLV = TLV8([
            TLV8.Item(type: 0x01, value: Data([3])),
            TLV8.Item(type: 0x02, value: codecParams),
            TLV8.Item(type: 0x03, value: rtp),
        ]).encoded
        let audio = try HAPLegacySelectedAudioParameters(tlv: audioTLV)
        #expect(audio.codecType == 3)
        #expect(audio.channels == 1)
        #expect(audio.bitrateMode == 0)
        #expect(audio.sampleRate == 2)
        #expect(audio.sampleRateHertz == 24_000)
        #expect(audio.packetTime == 20)
        #expect(audio.comfortNoise == false)
        #expect(audio.rtp.ssrc == 0x1234_5678)
        #expect(audio.rtp.maximumBitrate == 24)
        #expect(audio.rtp.minimumRTCPInterval == 5.0)
        #expect(audio.rtp.comfortNoisePayloadType == nil)

        // Encoding always emits the full parameter set including packet time and comfort noise.
        let reencoded = try HAPLegacySelectedAudioParameters(tlv: audio.encodedTLV)
        #expect(reencoded == audio)
        let reencodedCodecParams = try TLV8(data: #require(TLV8(data: audio.encodedTLV).value(ofType: 0x02)))
        #expect(reencodedCodecParams.value(ofType: 0x04) == Data([20]))

        // Reserved sample rate code 3 has no Hertz mapping.
        var codecItems = try TLV8(data: codecParams).items
        codecItems[0].value = Data([0x03])
        let reservedRate = try HAPLegacySelectedAudioParameters(tlv: TLV8([
            TLV8.Item(type: 0x01, value: Data([3])),
            TLV8.Item(type: 0x02, value: TLV8(codecItems).encoded),
            TLV8.Item(type: 0x03, value: rtp),
        ]).encoded)
        #expect(reservedRate.sampleRateHertz == nil)
    }

    @Test("RTP parameters round trip with and without MTU and comfort noise")
    func rtpParametersRoundTrip() throws {
        let videoRTP = HAPLegacyRTPParameters(payloadType: 99, ssrc: 0xAABB_CCDD, maximumBitrate: 4096, minimumRTCPInterval: 1.0, maximumMTU: 1228)
        let videoDecoded = try HAPLegacyRTPParameters(tlv: videoRTP.encodedTLV)
        #expect(videoDecoded == videoRTP)
        #expect(videoDecoded.maximumMTU == 1228)
        #expect(videoDecoded.comfortNoisePayloadType == nil)

        let audioRTP = HAPLegacyRTPParameters(payloadType: 110, ssrc: 0x0102_0304, maximumBitrate: 24, minimumRTCPInterval: 5.0, comfortNoisePayloadType: 13)
        let audioDecoded = try HAPLegacyRTPParameters(tlv: audioRTP.encodedTLV)
        #expect(audioDecoded == audioRTP)
        #expect(audioDecoded.maximumMTU == nil)
        #expect(audioDecoded.comfortNoisePayloadType == 13)
        // Audio RTP parameters have no MTU tag (0x05); the first tag is payload type, last is comfort noise.
        let tags = try TLV8(data: audioRTP.encodedTLV).items.map(\.type)
        #expect(tags == [0x01, 0x02, 0x03, 0x04, 0x06])

        // Missing required fields are rejected.
        let incomplete = TLV8([TLV8.Item(type: 0x01, value: Data([99]))]).encoded
        #expect(throws: HAPLegacyStreamingProtocolError.missingField("SynchronizationSource", tag: 0x02)) {
            _ = try HAPLegacyRTPParameters(tlv: incomplete)
        }
    }

    @Test("SRTP parameter TLVs handle disabled and AES-256 suites")
    func srtpParameterSuites() throws {
        // Disabled: zero-length master key and salt (matches HAP-python's NO_SRTP value).
        let disabled = HAPLegacySRTPParameters(cryptoSuite: .disabled, masterKey: Data(), masterSalt: Data())
        #expect(disabled.encodedTLV == hexData("01010202000300"))
        #expect(disabled.srtpKeys == nil)
        let decodedDisabled = try HAPLegacySRTPParameters(tlv: disabled.encodedTLV)
        #expect(decodedDisabled == disabled)
        #expect(decodedDisabled.masterKey.isEmpty)
        #expect(decodedDisabled.masterSalt.isEmpty)

        // AES_CM_256_HMAC_SHA1_80 is carried as 32-byte key + 14-byte salt; key derivation is not
        // implemented, so srtpKeys is nil for it.
        let aes256 = HAPLegacySRTPParameters(
            cryptoSuite: .aesCM256HMACSHA1_80,
            masterKey: Data(repeating: 0x5A, count: 32),
            masterSalt: Data(repeating: 0xA5, count: 14)
        )
        let decodedAES256 = try HAPLegacySRTPParameters(tlv: aes256.encodedTLV)
        #expect(decodedAES256 == aes256)
        #expect(decodedAES256.srtpKeys == nil)

        // Random parameters are always valid AES-128 key material.
        let random = HAPLegacySRTPParameters.random()
        #expect(random.cryptoSuite == .aesCM128HMACSHA1_80)
        #expect(random.masterKey.count == 16)
        #expect(random.masterSalt.count == 14)
        #expect(random.srtpKeys != nil)
        #expect(HAPLegacySRTPParameters.random().masterKey != random.masterKey)
    }

    @Test("live streaming profile advertises native resolution and same-aspect lower tiers")
    func liveStreamingProfileTiers() {
        let uhd = HAPLegacyStreamingProfile.live(resolution: "3840×2160")
        #expect(uhd.resolutions.first == HAPVideoResolution(width: 3840, height: 2160, frameRate: 30))
        #expect(uhd.resolutions.contains(HAPVideoResolution(width: 2880, height: 1620, frameRate: 30)))
        #expect(uhd.resolutions.contains(HAPVideoResolution(width: 1920, height: 1080, frameRate: 30)))
        #expect(uhd.resolutions.last == HAPVideoResolution(width: 320, height: 240, frameRate: 15))
        #expect(uhd.resolutions.allSatisfy { $0.width <= 3840 && $0.height <= 2160 })

        let qhd = HAPLegacyStreamingProfile.live(resolution: "2560x1440")
        #expect(qhd.resolutions.first == HAPVideoResolution(width: 2560, height: 1440, frameRate: 30))
        #expect(!qhd.resolutions.contains(HAPVideoResolution(width: 3840, height: 2160, frameRate: 30)))
        #expect(qhd.resolutions.contains(HAPVideoResolution(width: 1920, height: 1080, frameRate: 30)))

        let fourThree = HAPLegacyStreamingProfile.live(width: 2560, height: 1920)
        #expect(fourThree.resolutions.first == HAPVideoResolution(width: 2560, height: 1920, frameRate: 30))
        #expect(fourThree.resolutions.contains(HAPVideoResolution(width: 1280, height: 960, frameRate: 30)))
        #expect(!fourThree.resolutions.contains(HAPVideoResolution(width: 1920, height: 1080, frameRate: 30)))

        #expect(HAPLegacyStreamingProfile.live(resolution: "") == .default)
        #expect(HAPLegacyStreamingProfile.live(resolution: "garbage") == .default)
        #expect(HAPLegacyStreamingProfile.parseResolution("2560×1440")?.width == 2560)
    }

    @Test("routed local address matches loopback and rejects invalid controllers")
    func routedLocalAddress() {
        #expect(HAPNetwork.routedLocalAddress(to: "127.0.0.1", port: 9, ipVersion: .ipv4) == "127.0.0.1")
        #expect(HAPNetwork.routedLocalAddress(to: "::1", port: 9, ipVersion: .ipv6) == "::1")
        #expect(HAPNetwork.routedLocalAddress(to: "not-an-address", port: 9, ipVersion: .ipv4) == nil)
        // Must be a numeric address usable as a bind/Accessory Address value.
        if let local = HAPNetwork.routedLocalAddress(to: "127.0.0.1", port: 9, ipVersion: .ipv4) {
            #expect(!local.contains("%"))
        }
    }

    @Test("streamer configuration is derived from the selected stream and setup response")
    func streamerConfigurationDerivation() throws {
        let selected = try HAPLegacySelectedStreamConfiguration(tlv: hexData(selectedStartHex))
        let response = try HAPLegacySetupEndpointsResponse(tlv: hexData(setupResponseHex))
        let sets = HAPLegacyH264ParameterSets(sps: Data([0x67, 0x42, 0x00, 0x1F]), pps: Data([0x68, 0xCE, 0x3C, 0x80]))
        let config = HAPLegacyStreamerConfiguration.make(selected: selected, setupResponse: response, parameterSets: sets)
        #expect(config.videoPayloadType == 99)
        #expect(config.audioPayloadType == 110)
        #expect(config.videoMaximumPacketSize == 1200)
        #expect(config.opusFrameDurationMs == 20)
        #expect(config.audioClockRate == 16_000)
        #expect(config.videoSSRC == 0x1122_3344)
        #expect(config.audioSSRC == 0x5566_7788)
        #expect(config.parameterSets == sets)
        #expect(config.initialVideoSequenceNumber == nil)
        #expect(config.initialVideoTimestamp == nil)

        // Without a controller-requested MTU the streamer keeps its safe default of 1200 bytes.
        let video = try #require(selected.video)
        let audio = try #require(selected.audio)
        let noMTU = HAPLegacySelectedVideoParameters(
            profileID: video.profileID,
            level: video.level,
            width: 1280,
            height: 720,
            frameRate: 30,
            rtp: HAPLegacyRTPParameters(payloadType: 100, ssrc: video.rtp.ssrc, maximumBitrate: 800, minimumRTCPInterval: 0.5)
        )
        let fallback = HAPLegacyStreamerConfiguration.make(
            selected: HAPLegacySelectedStreamConfiguration.starting(sessionID: sessionUUID, video: noMTU, audio: audio),
            setupResponse: .notConfigured
        )
        #expect(fallback.videoMaximumPacketSize == HAPH264RTPPacketizer.defaultMaximumPacketSize)
        #expect(fallback.videoPayloadType == 100)
        #expect(fallback.videoSSRC == nil)
        #expect(fallback.audioSSRC == nil)
        #expect(fallback.parameterSets == nil)

        // An out-of-range controller MTU is ignored instead of trapping inside the packetizer.
        let hugeMTU = HAPLegacySelectedVideoParameters(
            profileID: video.profileID,
            level: video.level,
            width: 1280,
            height: 720,
            frameRate: 30,
            rtp: HAPLegacyRTPParameters(payloadType: 99, ssrc: 1, maximumBitrate: 800, minimumRTCPInterval: 0.5, maximumMTU: 65_535)
        )
        let guarded = HAPLegacyStreamerConfiguration.make(
            selected: HAPLegacySelectedStreamConfiguration.starting(sessionID: sessionUUID, video: hugeMTU, audio: audio),
            setupResponse: response
        )
        #expect(guarded.videoMaximumPacketSize == HAPH264RTPPacketizer.defaultMaximumPacketSize)
        #expect(guarded.videoSSRC == 0x1122_3344)
        #expect(guarded.audioSSRC == 0x5566_7788)

        // A 24 kHz Opus selection timestamps audio on the 24 kHz clock.
        var audio24 = audio
        audio24.sampleRate = HAPLegacySelectedAudioParameters.sampleRate24kHz
        let config24 = HAPLegacyStreamerConfiguration.make(
            selected: HAPLegacySelectedStreamConfiguration.starting(sessionID: sessionUUID, video: video, audio: audio24),
            setupResponse: response
        )
        #expect(config24.audioClockRate == 24_000)
    }
}
