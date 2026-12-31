import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HKSV 17.99 TLV8 codecs")
struct HKSV1799TypesTests {
    private func hex(_ string: String) -> Data {
        let cleaned = string.replacingOccurrences(of: " ", with: "")
        var data = Data()
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            data.append(UInt8(cleaned[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    private func uuid(_ string: String) -> UUID {
        UUID(uuidString: string)!
    }

    private let sensorUUID = UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF")!
    private let streamUUID = UUID(uuidString: "11223344-5566-7788-99AA-BBCCDDEEFF00")!

    private func sampleSensor() -> HKSV1799SensorCapability {
        HKSV1799SensorCapability(
            dimensions: HKSV1799SensorDimensions(width: 1920, height: 1080),
            sensorUUID: sensorUUID,
            sensorType: .primary,
            intent: .main,
            videoStreams: [
                HKSV1799VideoStreamCapability(
                    identifier: streamUUID,
                    quality: .highest,
                    width: 1920,
                    height: 1080,
                    frameRate: 30,
                    averageBitrateKbps: 1700,
                    peakBitrateKbps: 1800
                ),
            ]
        )
    }

    private func sampleEndpoint() -> HKSV1799EndpointAddress {
        HKSV1799EndpointAddress(isIPv6: false, address: "192.168.1.10", videoPort: 50000, audioPort: 50002)
    }

    private func sampleSRTP() -> HKSV1799SRTPKeyingMaterial {
        HKSV1799SRTPKeyingMaterial(
            suite: .aes256CMHMACSHA180,
            masterKey: Data((0..<16).map { UInt8($0) }),
            masterSalt: Data((0x10..<0x20).map { UInt8($0) })
        )
    }

    // MARK: - Identifiers

    @Test("identifiers use the HAP suffix and 17.99 constants")
    func identifiers() {
        #expect(HKSV1799Identifiers.versionString == "17.99")
        #expect(HKSV1799Identifiers.Characteristics.cameraCapabilities.uuidString
                == "00008011-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.Services.cameraCapabilities.uuidString
                == "00008010-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.Services.cameraBufferManagement.uuidString
                == "00008000-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.Services.motionSensor.uuidString
                == "00000085-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.Characteristics.sensorUUID.uuidString
                == "0000805B-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.Characteristics.cameraClientCertificateStatus.uuidString
                == "00008083-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.videoPayloadType == 99)
        #expect(HKSV1799Identifiers.audioPayloadType == 110)
        #expect(HKSV1799Identifiers.Characteristics.supportedVideoStreamTiersWebRTC.uuidString
                == "00008059-0000-1000-8000-0026BB765291")
        #expect(HKSV1799Identifiers.Characteristics.bufferEventSequenceNumber.uuidString
                == "00008015-0000-1000-8000-0026BB765291")
    }

    // MARK: - Camera Capabilities

    @Test("camera capabilities round-trip")
    func capabilitiesRoundTrip() throws {
        let value = HKSV1799CameraCapabilities(sensors: [sampleSensor(), sampleSensor()])
        #expect(try HKSV1799CameraCapabilities.decode(value.encoded) == value)
        #expect(try HKSV1799CameraCapabilities(tlv: value.encode()) == value)
    }

    @Test("camera capabilities golden bytes")
    func capabilitiesGolden() {
        let value = HKSV1799CameraCapabilities(sensors: [sampleSensor()])
        let streamHex = "01 10 11 22 33 44 55 66 77 88 99 AA BB CC DD EE FF 00"
            + " 02 01 01 03 02 80 07 04 02 38 04 05 01 1E 06 04 A4 06 00 00 07 04 08 07 00 00"
        let sensorHex = "01 08 01 02 80 07 02 02 38 04"
            + " 02 10 00 11 22 33 44 55 66 77 88 99 AA BB CC DD EE FF"
            + " 03 01 01 04 01 01 05 2C " + streamHex
        // Type 2's value is a list of type-1 sensor entries.
        let expected = hex("01 01 01 02 52 01 50 " + sensorHex)
        #expect(value.encoded == expected)
    }

    @Test("camera capabilities decode a hand-built separator list")
    func capabilitiesSeparatorList() throws {
        let first = sampleSensor()
        let second = HKSV1799SensorCapability(
            dimensions: HKSV1799SensorDimensions(width: 1280, height: 720),
            sensorUUID: uuid("AABBCCDD-EEFF-0011-2233-445566778899"),
            sensorType: .generic,
            intent: .package,
            videoStreams: []
        )
        // Type 2 carries a type-1 list of sensor entries, separated by
        // empty type-0 items.
        let sensorList = TLV8([
            TLV8.Item(type: 0x01, value: first.encoded),
            TLV8.Item(type: 0x00, value: Data()),
            TLV8.Item(type: 0x01, value: second.encoded),
        ]).encoded
        let handBuilt = TLV8([
            TLV8.Item(type: 0x01, byte: 1),
            TLV8.Item(type: 0x02, value: sensorList),
        ]).encoded
        let decoded = try HKSV1799CameraCapabilities.decode(handBuilt)
        #expect(decoded == HKSV1799CameraCapabilities(sensors: [first, second]))
        // A repeated entry without a separator is malformed.
        let unseparated = TLV8([
            TLV8.Item(type: 0x01, byte: 1),
            TLV8.Item(type: 0x02, value: TLV8([
                TLV8.Item(type: 0x01, value: first.encoded),
                TLV8.Item(type: 0x01, value: second.encoded),
            ]).encoded),
        ]).encoded
        #expect(throws: HKSV1799Error.self) {
            try HKSV1799CameraCapabilities.decode(unseparated)
        }
    }

    @Test("capabilities encode separates repeated sensor entries with type-0 items")
    func capabilitiesSeparators() throws {
        let value = HKSV1799CameraCapabilities(sensors: [sampleSensor(), sampleSensor()])
        let decoded = try TLV8(data: value.encoded)
        #expect(decoded.items.filter { $0.type == 0x02 }.count == 1)
        let sensorList = try TLV8(data: decoded.items.first { $0.type == 0x02 }!.value)
        #expect(sensorList.items.filter { $0.type == 0x00 && $0.value.isEmpty }.count == 1)
        #expect(sensorList.items.filter { $0.type == 0x01 }.count == 2)
    }

    // MARK: - Stream tiers

    @Test("supported video stream tiers round-trip and golden bytes")
    func videoTiers() throws {
        let value = HKSV1799SupportedVideoStreamTiers(
            codec: .h265,
            payloadType: 99,
            tiers: [
                HKSV1799VideoStreamTier(id: 1, quality: .high, targetBitrateKbps: 1700, width: 1920, height: 1080, frameRate: 30),
                HKSV1799VideoStreamTier(id: 2, quality: .low, targetBitrateKbps: 180, width: 640, height: 360, frameRate: 15),
            ]
        )
        #expect(try HKSV1799SupportedVideoStreamTiers.decode(value.encoded) == value)
        let single = HKSV1799SupportedVideoStreamTiers(
            codec: .h265,
            payloadType: 99,
            tiers: [
                HKSV1799VideoStreamTier(id: 1, quality: .high, targetBitrateKbps: 1700, width: 1920, height: 1080, frameRate: 30),
            ]
        )
        #expect(single.encoded == hex(
            "01 01 02 02 01 63 03 1A"
                + " 01 04 01 00 00 00 02 01 02 03 04 A4 06 00 00"
                + " 04 02 80 07 05 02 38 04 06 01 1E"
        ))
    }

    @Test("supported audio stream tiers round-trip and golden bytes")
    func audioTiers() throws {
        let value = HKSV1799SupportedAudioStreamTiers(
            codec: .opus,
            payloadType: 110,
            tiers: [
                HKSV1799AudioStreamTier(id: 1, targetBitrateBps: 64000, sampleRate: .khz16, bitDepth: .bits16),
            ]
        )
        #expect(try HKSV1799SupportedAudioStreamTiers.decode(value.encoded) == value)
        #expect(value.encoded == hex(
            "01 01 03 02 01 6E 03 18"
                + " 01 04 01 00 00 00 02 04 00 FA 00 00 03 01 01 04 01 02 05 01 14 06 01 01"
        ))
    }

    @Test("unknown enum values decode as raw values and re-encode verbatim")
    func unknownEnums() throws {
        // Video tier with quality 99.
        let raw = hex("01 01 01 02 01 63 03 1A"
            + " 01 04 01 00 00 00 02 01 63 03 04 A4 06 00 00"
            + " 04 02 80 07 05 02 38 04 06 01 1E")
        let decoded = try HKSV1799SupportedVideoStreamTiers.decode(raw)
        #expect(decoded.tiers.first?.quality == .unknownValue(99))
        #expect(decoded.encoded == raw)

        // Audio tier with unknown sample rate / bit depth.
        let audioRaw = hex("01 01 03 02 01 6E 03 18"
            + " 01 04 01 00 00 00 02 04 00 FA 00 00 03 01 09 04 01 07 05 01 14 06 01 01")
        let audioDecoded = try HKSV1799SupportedAudioStreamTiers.decode(audioRaw)
        #expect(audioDecoded.tiers.first?.sampleRate == .unknownValue(9))
        #expect(audioDecoded.tiers.first?.bitDepth == .unknownValue(7))
        #expect(audioDecoded.encoded == audioRaw)
    }

    // MARK: - Contributing sensors / plain characteristics

    @Test("contributing sensors golden encode")
    func contributingSensors() {
        let sensors = [
            HKSV1799ContributingSensor(sensorUUID: sensorUUID),
            HKSV1799ContributingSensor(sensorUUID: uuid("AABBCCDD-EEFF-0011-2233-445566778899")),
        ]
        #expect(HKSV1799ContributingSensor.encodeList(sensors) == hex(
            "01 12 01 10 00 11 22 33 44 55 66 77 88 99 AA BB CC DD EE FF"
                + " 00 00"
                + " 01 12 01 10 AA BB CC DD EE FF 00 11 22 33 44 55 66 77 88 99"
        ))
        #expect(HKSV1799ContributingSensor(sensorUUID: sensorUUID).encoded
                == hex("01 10 00 11 22 33 44 55 66 77 88 99 AA BB CC DD EE FF"))
    }

    @Test("plain characteristics: bool, uint8, uint32, sensor UUID")
    func plainCharacteristics() throws {
        #expect(HKSV1799PlainCharacteristics.encodeBool(true) == Data([1]))
        #expect(HKSV1799PlainCharacteristics.encodeBool(false) == Data([0]))
        #expect(try HKSV1799PlainCharacteristics.decodeBool(Data([0x07])) == true)
        #expect(try HKSV1799PlainCharacteristics.decodeBool(Data([0])) == false)
        #expect(HKSV1799PlainCharacteristics.encodeUInt8(3) == Data([3]))
        #expect(try HKSV1799PlainCharacteristics.decodeUInt8(Data([3])) == 3)
        #expect(HKSV1799PlainCharacteristics.encodeUInt32(0x2A) == Data([0x2A, 0, 0, 0]))
        #expect(try HKSV1799PlainCharacteristics.decodeUInt32(Data([0x2A, 0, 0, 0])) == 0x2A)
        #expect(HKSV1799PlainCharacteristics.encodeSensorUUID(sensorUUID)
                == Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]))
        #expect(try HKSV1799PlainCharacteristics.decodeSensorUUID(
            HKSV1799PlainCharacteristics.encodeSensorUUID(sensorUUID)) == sensorUUID)
    }

    // MARK: - Camera Zones

    @Test("camera zones round-trip")
    func zonesRoundTrip() throws {
        let value = HKSV1799CameraZones(zones: [
            HKSV1799CameraZone(method: .inverted, polygons: [
                HKSV1799ZonePolygon(identifier: sensorUUID, vertices: [
                    HKSV1799ZoneVertex(x: 0, y: 0),
                    HKSV1799ZoneVertex(x: 100, y: 0),
                    HKSV1799ZoneVertex(x: 100, y: 200),
                ]),
                HKSV1799ZonePolygon(vertices: [HKSV1799ZoneVertex(x: 10, y: 20)]),
            ]),
            HKSV1799CameraZone(polygons: []),
        ])
        #expect(try HKSV1799CameraZones.decode(value.encoded) == value)
    }

    @Test("camera zones decode only version 2; missing method defaults to Normal")
    func zonesVersionAndDefaultMethod() throws {
        let versionOne = TLV8([
            TLV8.Item(type: 0x01, byte: 1),
            TLV8.Item(type: 0x02, value: sampleZoneEncoded()),
        ]).encoded
        let decodedV1 = try HKSV1799CameraZones.decode(versionOne)
        #expect(decodedV1.version == 1)
        #expect(decodedV1.zones.isEmpty)

        // Zone without a method item.
        let zoneWithoutMethod = TLV8(
            HKSV1799TLVListItems(type: 0x03, values: [HKSV1799ZonePolygon(vertices: [HKSV1799ZoneVertex(x: 1, y: 2)]).encoded])
        ).encoded
        let zone = try HKSV1799CameraZone.decode(zoneWithoutMethod)
        #expect(zone.method == .normal)
        #expect(zone.polygons == [HKSV1799ZonePolygon(vertices: [HKSV1799ZoneVertex(x: 1, y: 2)])])
    }

    private func sampleZoneEncoded() -> Data {
        HKSV1799CameraZone(polygons: []).encoded
    }

    // Helper used only by the zone test: build a repeated list without touching HAPTLV internals.
    private func HKSV1799TLVListItems(type: UInt8, values: [Data]) -> [TLV8.Item] {
        var items: [TLV8.Item] = []
        for (index, value) in values.enumerated() {
            if index > 0 { items.append(TLV8.Item(type: 0x00, value: Data())) }
            items.append(TLV8.Item(type: type, value: value))
        }
        return items
    }

    // MARK: - Buffer upload / activity

    @Test("buffer upload command round-trip and golden bytes")
    func bufferUpload() throws {
        let value = HKSV1799BufferUploadCommand(
            sessionID: 0x0102030405060708,
            command: .start,
            start: 1000,
            stop: 2000,
            stopAction: .finalize
        )
        #expect(try HKSV1799BufferUploadCommand.decode(value.encoded) == value)
        #expect(value.encoded == hex(
            "01 08 08 07 06 05 04 03 02 01 02 01 01"
                + " 03 08 E8 03 00 00 00 00 00 00 04 08 D0 07 00 00 00 00 00 00 05 01 02"
        ))
        let minimal = HKSV1799BufferUploadCommand(sessionID: 7, command: .stop)
        #expect(try HKSV1799BufferUploadCommand.decode(minimal.encoded) == minimal)
        let response = HKSV1799BufferUploadResponse(clipID: 42)
        #expect(try HKSV1799BufferUploadResponse.decode(response.encoded) == response)
    }

    @Test("buffer activity command round-trip")
    func bufferActivity() throws {
        let value = HKSV1799BufferActivityCommand(start: 1_700_000_000, durationMs: 5000, activity: .shouldRecord)
        #expect(try HKSV1799BufferActivityCommand.decode(value.encoded) == value)
        #expect(value.encoded.first == 0x01)
    }

    // MARK: - Buffer events

    @Test("buffer event command and response round-trip")
    func bufferEvents() throws {
        let command = HKSV1799BufferEventCommand(command: .query, sequenceNumber: 10, limit: 5)
        #expect(try HKSV1799BufferEventCommand.decode(command.encoded) == command)

        let response = HKSV1799BufferEventResponse(events: [
            HKSV1799CameraBufferEvent(
                sequenceNumber: 1, type: .cmafSessionStart,
                sessionStart: HKSV1799BufferEventSessionStart(sessionID: 100)
            ),
            HKSV1799CameraBufferEvent(
                sequenceNumber: 2, type: .motion,
                motion: HKSV1799BufferEventMotion(active: true)
            ),
            HKSV1799CameraBufferEvent(
                sequenceNumber: 3, type: .cmafSessionStop,
                sessionStop: HKSV1799BufferEventSessionStop(sessionID: 100)
            ),
            HKSV1799CameraBufferEvent(
                sequenceNumber: 4, type: .cmafError,
                error: HKSV1799BufferEventError(sessionID: 100, cmafError: .httpCameraZoneDoesNotExist)
            ),
        ])
        #expect(try HKSV1799BufferEventResponse.decode(response.encoded) == response)
    }

    @Test("buffer event golden bytes for a single motion event")
    func bufferEventGolden() {
        let response = HKSV1799BufferEventResponse(events: [
            HKSV1799CameraBufferEvent(sequenceNumber: 42, type: .motion, motion: HKSV1799BufferEventMotion(active: true)),
        ])
        #expect(response.encoded == hex(
            "01 12 01 08 2A 00 00 00 00 00 00 00 02 01 03 05 03 01 01 01"
        ))
    }

    @Test("buffer event motion bool: any non-zero byte is true; unknown CMAF error preserved")
    func bufferEventBoolAndUnknownError() throws {
        let raw = hex("01 08 2A 00 00 00 00 00 00 00 02 01 03 05 03 01 01 07")
        let event = try HKSV1799CameraBufferEvent.decode(raw)
        #expect(event.motion?.active == true)
        let errorEvent = try HKSV1799CameraBufferEvent.decode(hex(
            "01 08 09 00 00 00 00 00 00 00 02 01 04 06 0D 01 08 64 00 00 00 00 00 00 00 02 01 63"
        ))
        #expect(errorEvent.error?.cmafError == .unknownValue(99))
    }

    // MARK: - Publishing point

    @Test("publishing point round-trip and golden bytes")
    func publishingPoint() throws {
        let value = HKSV1799CameraRecordingPublishingPoint(
            url: "https://hub.example.com/recordings/",
            serverCACertificates: [HKSV1799ServerCACertificate(certificate: hex("30 03 02 01 05"))]
        )
        #expect(try HKSV1799CameraRecordingPublishingPoint.decode(value.encoded) == value)
        let urlHex = "68 74 74 70 73 3A 2F 2F 68 75 62 2E 65 78 61 6D 70 6C 65 2E 63 6F 6D 2F"
            + " 72 65 63 6F 72 64 69 6E 67 73 2F"
        #expect(value.encoded == hex("01 23 " + urlHex + " 02 07 01 05 30 03 02 01 05"))
    }

    @Test("publishing point rejects a URL without a trailing slash")
    func publishingPointTrailingSlash() {
        let bad = TLV8([TLV8.Item(type: 0x01, string: "https://hub.example.com/recordings")]).encoded
        #expect(throws: HKSV1799Error.self) {
            try HKSV1799CameraRecordingPublishingPoint.decode(bad)
        }
    }

    @Test("publishing point fragments values over 255 bytes and merges on decode")
    func publishingPointFragmentation() throws {
        let cert = Data(repeating: 0x30, count: 100)
        let value = HKSV1799CameraRecordingPublishingPoint(
            url: String(repeating: "a", count: 509) + "/",
            serverCACertificates: (0..<20).map { _ in HKSV1799ServerCACertificate(certificate: cert) }
        )
        let encoded = value.encoded
        // URL: two full 255-byte fragments, no trailing empty fragment.
        #expect(Array(encoded.prefix(2)) == [0x01, 0xFF])
        #expect(Array(encoded[257..<259]) == [0x01, 0xFF])
        #expect(encoded[514] == 0x02)
        // 514 (URL) + 20 * (2 + 102) cert items + 19 * 2 separators.
        #expect(encoded.count == 514 + 20 * 104 + 19 * 2)
        #expect(try HKSV1799CameraRecordingPublishingPoint.decode(encoded) == value)

        // Exactly 255 bytes: a single full fragment.
        let exact = HKSV1799CameraRecordingPublishingPoint(url: String(repeating: "b", count: 254) + "/")
        let exactEncoded = exact.encoded
        #expect(Array(exactEncoded.prefix(2)) == [0x01, 0xFF])
        #expect(exactEncoded[257] == 0x02) // next item (empty cert list) follows immediately
        #expect(try HKSV1799CameraRecordingPublishingPoint.decode(exactEncoded) == exact)
    }

    // MARK: - Setup Endpoints

    @Test("setup endpoints request round-trips IPv4 and IPv6")
    func setupEndpointsRequest() throws {
        for isIPv6 in [false, true] {
            let request = HKSV1799SetupEndpointsRequest(
                sessionID: sensorUUID,
                endpointAddress: HKSV1799EndpointAddress(
                    isIPv6: isIPv6,
                    address: isIPv6 ? "2001:db8::1" : "192.168.1.10",
                    videoPort: 50000,
                    audioPort: 50002
                ),
                videoSRTP: sampleSRTP(),
                audioSRTP: HKSV1799SRTPKeyingMaterial(suite: .disabled, masterKey: Data(), masterSalt: Data())
            )
            #expect(try HKSV1799SetupEndpointsRequest.decode(request.encoded) == request)
        }
    }

    @Test("setup endpoints success response round-trips; failures carry tags 1 and 2 only")
    func setupEndpointsResponse() throws {
        let success = HKSV1799SetupEndpointsResponse(
            sessionID: sensorUUID,
            status: .success,
            endpointAddress: sampleEndpoint(),
            videoSRTP: sampleSRTP(),
            audioSRTP: sampleSRTP(),
            videoSSRC: 0x11223344,
            audioSSRC: 0x55667788
        )
        #expect(try HKSV1799SetupEndpointsResponse.decode(success.encoded) == success)

        let failure = HKSV1799SetupEndpointsResponse.failure(sessionID: sensorUUID, status: .busy)
        let items = try TLV8(data: failure.encoded)
        #expect(items.items.count == 2)
        #expect(try HKSV1799SetupEndpointsResponse.decode(failure.encoded) == failure)
    }

    // MARK: - RTP Streaming Control

    @Test("RTP streaming control command and response round-trip")
    func rtpStreamingControl() throws {
        let start = HKSV1799RTPStreamingControlCommand(
            sessionID: sensorUUID, command: .start,
            videoTier: 1, videoSSRC: 0x11223344, audioTier: 2, audioSSRC: 0x55667788
        )
        #expect(try HKSV1799RTPStreamingControlCommand.decode(start.encoded) == start)
        let end = HKSV1799RTPStreamingControlCommand(sessionID: sensorUUID, command: .end)
        #expect(try HKSV1799RTPStreamingControlCommand.decode(end.encoded) == end)
        let response = HKSV1799RTPStreamingControlResponse(sessionID: sensorUUID, status: .success)
        #expect(try HKSV1799RTPStreamingControlResponse.decode(response.encoded) == response)
        let unknownSession = HKSV1799RTPStreamingControlResponse(status: .unknownSession)
        #expect(try HKSV1799RTPStreamingControlResponse.decode(unknownSession.encoded) == unknownSession)
    }

    @Test("RTP streaming control decodes the hub's variable-length integer payload")
    func rtpStreamingControlHubPayload() throws {
        // Captured from a real hub: tier IDs as one byte, SSRCs as four bytes.
        let data = Data(hexString: "0110553e11bf89434f089e4f6a00bfb49eb50201020301030404feefb40a0501010604b413b929")!
        let decoded = try HKSV1799RTPStreamingControlCommand.decode(data)
        #expect(decoded.sessionID.uuidString == "553E11BF-8943-4F08-9E4F-6A00BFB49EB5")
        #expect(decoded.command == .start)
        #expect(decoded.videoTier == 3)
        #expect(decoded.videoSSRC == 0x0AB4EFFE)
        #expect(decoded.audioTier == 1)
        #expect(decoded.audioSSRC == 0x29B913B4)
    }

    // MARK: - WebRTC

    @Test("WebRTC solicit offer request and response round-trip")
    func solicitOffer() throws {
        let request = HKSV1799SolicitOfferRequest(options: HKSV1799SolicitOfferOptions(sframeEnabled: true))
        #expect(try HKSV1799SolicitOfferRequest.decode(request.encoded) == request)
        // Hubs send an empty solicit (no type 1) and empty options; both
        // decode to default options instead of failing.
        #expect(try HKSV1799SolicitOfferRequest.decode(Data()).options.sframeEnabled)
        #expect(try HKSV1799SolicitOfferRequest.decode(TLV8([TLV8.Item(type: 0x01, value: Data())]).encoded).options.sframeEnabled)

        let response = HKSV1799SolicitOfferResponse(
            sessionID: sensorUUID,
            sdpOffer: "v=0\r\no=- 1 1 IN IP4 127.0.0.1\r\n",
            candidates: [
                HKSV1799IceCandidate(
                    candidate: "candidate:1 1 UDP 2112114175 192.168.1.10 50000 typ host",
                    sdpMid: "0",
                    sdpMLineIndex: 0
                ),
                HKSV1799IceCandidate(candidate: "candidate:2 1 UDP 2112114175 192.168.1.10 50002 typ host"),
            ],
            status: .success,
            sframeConfiguration: HKSV1799SFrameConfiguration(key: Data([1, 2, 3]), kid: 42)
        )
        #expect(try HKSV1799SolicitOfferResponse.decode(response.encoded) == response)

        let privacy = HKSV1799SolicitOfferResponse(status: .privacyModeActive)
        #expect(try HKSV1799SolicitOfferResponse.decode(privacy.encoded) == privacy)
    }

    @Test("WebRTC provide answer, streaming control, session status round-trip")
    func provideAnswerAndControl() throws {
        let answer = HKSV1799ProvideAnswerRequest(
            sessionID: sensorUUID,
            sdpAnswer: "v=0\r\no=- 2 2 IN IP4 127.0.0.1\r\n",
            candidates: [HKSV1799IceCandidate(candidate: "candidate:1 1 UDP 1 10.0.0.1 9 typ host", sdpMid: "1", sdpMLineIndex: 1)]
        )
        #expect(try HKSV1799ProvideAnswerRequest.decode(answer.encoded) == answer)
        let status = HKSV1799WebRTCSessionStatus(sessionID: sensorUUID, status: .success)
        #expect(try HKSV1799WebRTCSessionStatus.decode(status.encoded) == status)
        let control = HKSV1799WebRTCStreamingControlCommand(sessionID: sensorUUID, command: .end)
        #expect(try HKSV1799WebRTCStreamingControlCommand.decode(control.encoded) == control)
    }

    @Test("WebRTC reoffer round-trip (status is tag 3)")
    func reoffer() throws {
        let request = HKSV1799WebRTCReofferRequest(
            sessionID: sensorUUID,
            sdpOffer: "v=0\r\n",
            options: HKSV1799SolicitOfferOptions(sframeEnabled: false)
        )
        #expect(try HKSV1799WebRTCReofferRequest.decode(request.encoded) == request)
        let response = HKSV1799WebRTCReofferResponse(
            sessionID: sensorUUID,
            sdpAnswer: "v=0\r\n",
            status: .success,
            sframeConfiguration: HKSV1799SFrameConfiguration(key: Data([9]), kid: 7)
        )
        #expect(try HKSV1799WebRTCReofferResponse.decode(response.encoded) == response)
        let decoded = try TLV8(data: response.encoded)
        #expect(decoded.byte(ofType: 0x03) == 0)
        let busy = HKSV1799WebRTCReofferResponse(status: .busy)
        #expect(try HKSV1799WebRTCReofferResponse.decode(busy.encoded) == busy)
    }

    @Test("WebRTC update session round-trip")
    func updateSession() throws {
        let request = HKSV1799WebRTCUpdateSessionRequest(
            sessionID: sensorUUID,
            receiveKeysToAdd: [HKSV1799WebRTCReceiveKey(key: Data([1, 2]), kid: 11)],
            receiveKIDsToRemove: [HKSV1799WebRTCReceiveKeyID(kid: 5), HKSV1799WebRTCReceiveKeyID(kid: 6)]
        )
        #expect(try HKSV1799WebRTCUpdateSessionRequest.decode(request.encoded) == request)
        let empty = HKSV1799WebRTCUpdateSessionRequest(sessionID: sensorUUID)
        #expect(try HKSV1799WebRTCUpdateSessionRequest.decode(empty.encoded) == empty)
    }

    // MARK: - Camera Key / Client Certificate Management

    @Test("camera key and key ID round-trip")
    func cameraKey() throws {
        let key = HKSV1799CameraKey(key: Data((0..<32).map { UInt8($0) }), keyNumber: 3)
        #expect(try HKSV1799CameraKey.decode(key.encoded) == key)
        let keyID = HKSV1799CameraKeyID(keyID: 9)
        #expect(try HKSV1799CameraKeyID.decode(keyID.encoded) == keyID)
    }

    @Test("camera client CSR, certificate and status round-trip")
    func clientCertificateManagement() throws {
        let request = HKSV1799CameraClientCSRRequest(nonce: Data(repeating: 0xAB, count: 32))
        #expect(try HKSV1799CameraClientCSRRequest.decode(request.encoded) == request)
        let response = HKSV1799CameraClientCSRResponse(csr: hex("30 03 02 01 05"), nonceSignature: Data([1, 2, 3]))
        #expect(try HKSV1799CameraClientCSRResponse.decode(response.encoded) == response)
        let certificate = HKSV1799CameraClientCertificate(clientCertificate: hex("30 03 02 01 05"), ca: hex("30 05 02 01 07 02 01 08"))
        #expect(try HKSV1799CameraClientCertificate.decode(certificate.encoded) == certificate)
        let status = HKSV1799CameraClientCertificateStatus(needsUpdate: true)
        #expect(try HKSV1799CameraClientCertificateStatus.decode(status.encoded) == status)
        // Any non-zero byte decodes as true.
        let loose = try HKSV1799CameraClientCertificateStatus.decode(hex("01 01 02"))
        #expect(loose.needsUpdate == true)
    }
}
