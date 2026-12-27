import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HKSV v2 TLV codecs")
struct HKSV2TLVCodecTests {
    private static let uuid1 = UUID(uuidString: "3E1A0001-0000-4000-8000-000000000001")!
    private static let uuid2 = UUID(uuidString: "B1CDEF02-1234-4567-89AB-CDEF01234567")!

    // MARK: Camera Capabilities

    @Test("camera capabilities round-trip with nested sensor list and multiple capabilities")
    func cameraCapabilitiesRoundTrip() throws {
        let high = HKSV2CameraConfiguration.fullHDVideoCapabilities[0]

        // Byte-for-byte check of one Camera Video Stream Capabilities TLV8 entry against the guide's fields.
        let expected = hexData("""
            01 10 3E1A0001000040008000000000000001
            02 01 02
            03 02 8007
            04 02 3804
            05 01 1E
            06 04 A4060000
            07 04 08070000
            """)
        #expect(high.encoded == expected)
        #expect(try HKSVVideoStreamCapability.decode(expected) == high)

        let sensor1 = HKSVSensorConfiguration(
            dimensions: HKSVSensorDimensions(width: 1920, height: 1080),
            sensorUUID: Self.uuid1,
            sensorType: .primary,
            sensorIntent: .main,
            videoStreamCapabilities: HKSV2CameraConfiguration.fullHDVideoCapabilities
        )
        let sensor2 = HKSVSensorConfiguration(
            dimensions: HKSVSensorDimensions(width: 1280, height: 720),
            sensorUUID: Self.uuid2,
            sensorType: .generic,
            sensorIntent: .package,
            videoStreamCapabilities: [
                HKSVVideoStreamCapability(
                    identifier: Self.uuid2, videoQuality: .medium,
                    width: 1280, height: 720, framesPerSecond: 30,
                    averageBitRateKbps: 768, peakBitRateKbps: 800
                ),
            ]
        )
        let capabilities = HKSVCameraCapabilities(sensors: [sensor1, sensor2])
        let encoded = capabilities.encoded
        let outer = try TLV8(data: encoded)
        #expect(outer.items.map(\.type) == [0x01, 0x02])
        #expect(outer.byte(ofType: 0x01) == 1)
        let sensorsContainer = try TLV8(data: try #require(outer.value(ofType: 0x02)))
        #expect(sensorsContainer.items.filter { $0.type == 0x01 }.count == 2)
        #expect(sensorsContainer.items.contains(where: { $0.type == 0x00 && $0.value.isEmpty }))

        let decoded = try HKSVCameraCapabilities.decode(encoded)
        #expect(decoded == capabilities)
        #expect(decoded.sensors[1].sensorType == .generic)
        #expect(decoded.sensors[1].sensorIntent == .package)
        #expect(decoded.sensors[1].videoStreamCapabilities.count == 1)
    }

    @Test("long sensor configuration lists fragment and reassemble through TLV8")
    func cameraCapabilitiesLongList() throws {
        var capabilities: [HKSVVideoStreamCapability] = []
        for index in 0..<14 {
            let identifierString = String(format: "3E1A0002-0000-4000-8000-%012X", index + 1)
            let identifier = UUID(uuidString: identifierString) ?? UUID()
            let quality = HKSVVideoQuality(rawValue: UInt8(index % 4 + 1)) ?? .low
            let width = UInt16(320 + index * 16)
            let height = UInt16(240 + index * 16)
            let average = UInt32(100 + index * 50)
            let peak = UInt32(110 + index * 55)
            capabilities.append(HKSVVideoStreamCapability(
                identifier: identifier,
                videoQuality: quality,
                width: width,
                height: height,
                framesPerSecond: 30,
                averageBitRateKbps: average,
                peakBitRateKbps: peak
            ))
        }
        let sensor = HKSVSensorConfiguration(
            dimensions: HKSVSensorDimensions(width: 3840, height: 2160),
            sensorUUID: Self.uuid1,
            videoStreamCapabilities: capabilities
        )
        #expect(sensor.encoded.count > 255)
        #expect(sensor.encoded.count > 510)
        let decoded = try HKSVCameraCapabilities.decode(HKSVCameraCapabilities(sensors: [sensor]).encoded)
        #expect(decoded.sensors.count == 1)
        #expect(decoded.sensors[0].videoStreamCapabilities == capabilities)
    }

    // MARK: Stream tiers

    @Test("video stream tiers round-trip for every codec and quality")
    func videoStreamTiers() throws {
        let tiers = [
            HKSVVideoStreamTier(identifier: 10, quality: .highest, targetAverageBitrateKbps: 4500, width: 3840, height: 2160, frameRate: 30),
            HKSVVideoStreamTier(identifier: 11, quality: .high, targetAverageBitrateKbps: 1700, width: 1920, height: 1080, frameRate: 30),
            HKSVVideoStreamTier(identifier: 12, quality: .medium, targetAverageBitrateKbps: 768, width: 1280, height: 720, frameRate: 30),
            HKSVVideoStreamTier(identifier: 13, quality: .low, targetAverageBitrateKbps: 180, width: 640, height: 360, frameRate: 15),
        ]
        for codec in HKSVVideoCodec.allCases {
            let supported = HKSVSupportedVideoStreamTiers(codec: codec, payloadType: 99, tiers: tiers)
            let decoded = try HKSVSupportedVideoStreamTiers.decode(supported.encoded)
            #expect(decoded == supported)
        }

        // Inspect the nested TLV layout: codec, payload type, and a list of tier TLVs.
        let supported = HKSVSupportedVideoStreamTiers(codec: .h265, payloadType: 99, tiers: [tiers[1]])
        let outer = try TLV8(data: supported.encoded)
        #expect(outer.byte(ofType: 0x01) == 2)
        #expect(outer.byte(ofType: 0x02) == 99)
        let tierEntries = outer.values(ofType: 0x03)
        #expect(tierEntries.count == 1)
        let tierTLV = try TLV8(data: tierEntries[0])
        #expect(tierTLV.items.map(\.type) == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        // Identifier 11, quality high (2), target 1700 kbps, 1920, 1080, 30.
        #expect(tierTLV.value(ofType: 0x01) == Data([0x0B, 0x00, 0x00, 0x00]))
        #expect(tierTLV.byte(ofType: 0x02) == 2)
        #expect(tierTLV.value(ofType: 0x03) == Data([0xA4, 0x06, 0x00, 0x00]))
        #expect(tierTLV.value(ofType: 0x04) == Data([0x80, 0x07]))
        #expect(tierTLV.value(ofType: 0x05) == Data([0x38, 0x04]))
        #expect(tierTLV.byte(ofType: 0x06) == 30)
    }

    @Test("audio stream tiers match the guide byte layout")
    func audioStreamTiers() throws {
        let tier = HKSVAudioStreamTier(identifier: 1, targetAverageBitrateBps: 24_000)
        let supported = HKSVSupportedAudioStreamTiers(codec: .opus, payloadType: 110, tiers: [tier])
        let expected = hexData("""
            010103
            02016E
            0318
              0104 01000000
              0204 C05D0000
              0301 04
              0401 02
              0501 14
              0601 01
            """)
        #expect(supported.encoded == expected)
        #expect(try HKSVSupportedAudioStreamTiers.decode(expected) == supported)
        #expect(tier.sampleRate == .khz48)
        #expect(tier.bitDepth == .bits16)
        #expect(HKSVAudioSampleRate.allCases.map(\.rawValue) == [1, 2, 3, 4])
        #expect(HKSVAudioBitDepth.allCases.map(\.rawValue) == [1, 2, 3])
    }

    @Test("multiple audio tiers and the 24 kHz / 24-bit options round-trip")
    func multipleAudioTiers() throws {
        let tiers = [
            HKSVAudioStreamTier(identifier: 1, targetAverageBitrateBps: 24_000, sampleRate: .khz24, bitDepth: .bits24, packetTimeMs: 20, channelCount: 1),
            HKSVAudioStreamTier(identifier: 2, targetAverageBitrateBps: 32_000, sampleRate: .khz16, bitDepth: .bits16, packetTimeMs: 20, channelCount: 1),
        ]
        let supported = HKSVSupportedAudioStreamTiers(payloadType: 111, tiers: tiers)
        #expect(try HKSVSupportedAudioStreamTiers.decode(supported.encoded) == supported)
    }

    // MARK: Contributing Sensors

    @Test("contributing sensors use list delimiters between UUID entries")
    func contributingSensorsBytes() throws {
        let sensors = HKSVContributingSensors(sensorUUIDs: [Self.uuid1, Self.uuid2])
        let expected = hexData("""
            01 12 01 10 3E1A0001000040008000000000000001
            00 00
            01 12 01 10 B1CDEF021234456789ABCDEF01234567
            """)
        #expect(sensors.encoded == expected)
        #expect(try HKSVContributingSensors.decode(expected) == sensors)
        #expect(try HKSVContributingSensors.decode(HKSVContributingSensors().encoded) == HKSVContributingSensors())
    }

    // MARK: Camera zones

    @Test("camera zones round-trip polygons with little-endian vertex coordinates")
    func cameraZones() throws {
        let polygons = [
            HKSVZonePolygon(identifier: Self.uuid1, vertices: [
                HKSVZoneVertex(x: 0, y: 0),
                HKSVZoneVertex(x: 1920, y: 0),
                HKSVZoneVertex(x: 1920, y: 1080),
                HKSVZoneVertex(x: 0, y: 1080),
            ]),
            HKSVZonePolygon(identifier: Self.uuid2, vertices: [
                HKSVZoneVertex(x: 10, y: 20),
                HKSVZoneVertex(x: 300, y: 20),
                HKSVZoneVertex(x: 1, y: 400),
            ]),
        ]
        let zones = HKSVCameraZones(method: .normal, polygons: polygons)
        let encoded = zones.encoded

        // Outer: version 2, zone data.
        let outer = try TLV8(data: encoded)
        #expect(outer.byte(ofType: 0x01) == 2)
        let zoneDataEntries = outer.values(ofType: 0x02)
        #expect(zoneDataEntries.count == 1)
        let zoneData = try TLV8(data: zoneDataEntries[0])
        #expect(zoneData.byte(ofType: 0x01) == 1)
        let polygonValues = zoneData.values(ofType: 0x03)
        #expect(polygonValues.count == 2)

        // First vertex of the first polygon: (0, 0); second: (1920, 0) = 80 07 00 00.
        let firstPolygon = try TLV8(data: polygonValues[0])
        let vertices = try #require(firstPolygon.value(ofType: 0x03))
        #expect(vertices == Data([0x00, 0x00, 0x00, 0x00, 0x80, 0x07, 0x00, 0x00, 0x80, 0x07, 0x38, 0x04, 0x00, 0x00, 0x38, 0x04]))
        #expect(try HKSVCameraZones.decode(encoded) == zones)

        let inverted = HKSVCameraZones(method: .inverted, polygons: [polygons[1]])
        let decodedInverted = try HKSVCameraZones.decode(inverted.encoded)
        #expect(decodedInverted.method == .inverted)
        #expect(decodedInverted.polygons == [polygons[1]])
    }

    @Test("large polygons fragment across TLV8 items and reassemble")
    func largePolygon() throws {
        let vertices = (0..<120).map { index in
            HKSVZoneVertex(x: UInt16(index * 13), y: UInt16(index * 7))
        }
        let polygon = HKSVZonePolygon(identifier: Self.uuid1, vertices: vertices)
        #expect(polygon.verticesData.count == 480)
        let zones = HKSVCameraZones(method: .inverted, polygons: [polygon])
        let decoded = try HKSVCameraZones.decode(zones.encoded)
        #expect(decoded.polygons.count == 1)
        #expect(decoded.polygons[0].vertices == vertices)
    }

    // MARK: Buffer commands

    @Test("buffer upload command and response round-trip")
    func bufferUploadCommand() throws {
        let start = HKSVBufferUploadCommand(sessionID: 0x0102030405060708, command: .start, start: 0xE1D2C3B4A5968778)
        let decodedStart = try HKSVBufferUploadCommand.decode(start.encoded)
        #expect(decodedStart == start)
        #expect(decodedStart.start == 0xE1D2C3B4A5968778)

        let stop = HKSVBufferUploadCommand(sessionID: 42, command: .stop, stop: 123_456_789, stopAction: .finalize)
        #expect(try HKSVBufferUploadCommand.decode(stop.encoded) == stop)

        let both = HKSVBufferUploadCommand(sessionID: 42, command: .startAndStop, start: 10, stop: 20, stopAction: .pause)
        #expect(try HKSVBufferUploadCommand.decode(both.encoded) == both)

        // Field 1 is the little-endian session ID and field 2 the command.
        let tlv = try TLV8(data: start.encoded)
        #expect(tlv.items.map(\.type) == [0x01, 0x02, 0x03])
        #expect(tlv.value(ofType: 0x01) == Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01]))
        #expect(tlv.byte(ofType: 0x02) == 1)

        let response = HKSVBufferUploadResponse(clipID: 0xDEADBEEFCAFEBABE)
        #expect(try HKSVBufferUploadResponse.decode(response.encoded) == response)
        #expect(response.encoded == hexData("01 08 BE BA FE CA EF BE AD DE"))
    }

    @Test("buffer activity command round-trips")
    func bufferActivityCommand() throws {
        for activity in HKSVBufferActivityCommand.Activity.allCases {
            let command = HKSVBufferActivityCommand(start: 0xE1D2C3B4A5968778, durationMilliseconds: 4000, activity: activity)
            let decoded = try HKSVBufferActivityCommand.decode(command.encoded)
            #expect(decoded == command)
            let tlv = try TLV8(data: command.encoded)
            #expect(tlv.items.map(\.type) == [0x01, 0x02, 0x03])
            #expect(tlv.value(ofType: 0x02) == Data([0xA0, 0x0F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]))
            #expect(tlv.byte(ofType: 0x03) == activity.rawValue)
        }
    }

    @Test("buffer event commands and every event payload round-trip")
    func bufferEventCommand() throws {
        let query = HKSVBufferEventCommand(command: .query, sequenceNumber: 7, limit: 16)
        #expect(try HKSVBufferEventCommand.decode(query.encoded) == query)
        let acknowledge = HKSVBufferEventCommand(command: .acknowledge, sequenceNumber: 9)
        #expect(try HKSVBufferEventCommand.decode(acknowledge.encoded) == acknowledge)

        let events: [HKSVBufferEvent] = [
            HKSVBufferEvent(sequenceNumber: 1, payload: .cmafSessionStart(sessionID: 1001)),
            HKSVBufferEvent(sequenceNumber: 2, payload: .cmafSessionStop(sessionID: 1001)),
            HKSVBufferEvent(sequenceNumber: 3, payload: .motion(active: true)),
            HKSVBufferEvent(sequenceNumber: 4, payload: .motion(active: false)),
            HKSVBufferEvent(sequenceNumber: 5, payload: .cmafError(sessionID: 1001, error: .httpCameraZoneDoesNotExist)),
            HKSVBufferEvent(sequenceNumber: 6, payload: .cmafError(sessionID: 1001, error: .none)),
        ]
        let response = HKSVBufferEventResponse(events: events)
        let decoded = try HKSVBufferEventResponse.decode(response.encoded)
        #expect(decoded == response)

        // Check one nested event layout: type 2 = error, field 6 = {1: session ID, 2: error enum}.
        let eventTLV = try TLV8(data: events[4].encoded)
        #expect(eventTLV.items.map(\.type) == [0x01, 0x02, 0x06])
        #expect(eventTLV.byte(ofType: 0x02) == 4)
        let errorTLV = try TLV8(data: try #require(eventTLV.value(ofType: 0x06)))
        #expect(errorTLV.value(ofType: 0x01) == Data([0xE9, 0x03, 0, 0, 0, 0, 0, 0]))
        #expect(errorTLV.byte(ofType: 0x02) == 26)
        #expect(HKSVCMAFError.allCases.count == 27)

        let empty = HKSVBufferEventResponse()
        #expect(try HKSVBufferEventResponse.decode(empty.encoded) == empty)
    }

    // MARK: Publishing point, keys, certificates

    @Test("camera recording publishing point round-trips with CA certificates")
    func publishingPoint() throws {
        let point = HKSVCameraRecordingPublishingPoint(
            url: "https://publishing.example.apple.com/v1/camera/abc/",
            serverCACertificates: [Data([0x30, 0x82, 0x01, 0x00]), Data([0x30, 0x82, 0x02, 0x00])]
        )
        let encoded = point.encoded
        let tlv = try TLV8(data: encoded)
        #expect(tlv.string(ofType: 0x01) == point.url)
        let entries = tlv.values(ofType: 0x02)
        #expect(entries.count == 2)
        let firstCertificate = try TLV8(data: entries[0])
        #expect(firstCertificate.value(ofType: 0x01) == Data([0x30, 0x82, 0x01, 0x00]))
        #expect(try HKSVCameraRecordingPublishingPoint.decode(encoded) == point)

        let bare = HKSVCameraRecordingPublishingPoint(url: "https://example.com/")
        #expect(try HKSVCameraRecordingPublishingPoint.decode(bare.encoded) == bare)
    }

    @Test("camera key, key ID and certificate payloads round-trip")
    func keysAndCertificates() throws {
        let key = HKSVCameraKey(key: Data(repeating: 0xAB, count: 32), keyNumber: 0x0011223344556677)
        let keyTLV = try TLV8(data: key.encoded)
        #expect(keyTLV.items.map(\.type) == [0x01, 0x02])
        #expect(keyTLV.value(ofType: 0x01) == Data(repeating: 0xAB, count: 32))
        #expect(keyTLV.value(ofType: 0x02) == Data([0x77, 0x66, 0x55, 0x44, 0x33, 0x22, 0x11, 0x00]))
        #expect(try HKSVCameraKey.decode(key.encoded) == key)

        let keyID = HKSVCameraKeyID(keyID: 0x4000_0000_0000_0001)
        #expect(keyID.encoded == hexData("01 08 01 00 00 00 00 00 00 40"))
        #expect(try HKSVCameraKeyID.decode(keyID.encoded) == keyID)

        let csrRequest = HKSVCameraClientCSRRequest(nonce: Data(repeating: 0x5A, count: 32))
        #expect(try HKSVCameraClientCSRRequest.decode(csrRequest.encoded) == csrRequest)
        let csrResponse = HKSVCameraClientCSRResponse(csr: Data([1, 2, 3, 4]), nonceSignature: Data(repeating: 0x11, count: 64))
        #expect(try HKSVCameraClientCSRResponse.decode(csrResponse.encoded) == csrResponse)

        let certificate = HKSVCameraClientCertificate(certificate: Data([0x30, 0x01, 0x02]), ca: Data([0x30, 0x03, 0x04]))
        #expect(try HKSVCameraClientCertificate.decode(certificate.encoded) == certificate)

        let status = HKSVCameraClientCertificateStatus(needsUpdate: true)
        #expect(status.encoded == Data([0x01, 0x01, 0x01]))
        #expect(try HKSVCameraClientCertificateStatus.decode(status.encoded) == status)
        #expect(try HKSVCameraClientCertificateStatus.decode(HKSVCameraClientCertificateStatus(needsUpdate: false).encoded).needsUpdate == false)
    }

    // MARK: RTP Streaming Control

    @Test("RTP streaming control requests and responses round-trip")
    func rtpStreamingControl() throws {
        let start = HKSVRTPStreamingControlRequest(
            sessionIdentifier: Self.uuid1,
            command: .start,
            videoTier: 1,
            videoSSRC: 0x11223344,
            audioTier: 1,
            audioSSRC: 0x55667788
        )
        let startTLV = try TLV8(data: start.encoded)
        #expect(startTLV.items.map(\.type) == [0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        #expect(startTLV.value(ofType: 0x01) == HKSVUUID.data(from: Self.uuid1))
        #expect(startTLV.byte(ofType: 0x02) == 2)
        #expect(startTLV.value(ofType: 0x03) == Data([1, 0, 0, 0]))
        #expect(startTLV.value(ofType: 0x04) == Data([0x44, 0x33, 0x22, 0x11]))
        #expect(try HKSVRTPStreamingControlRequest.decode(start.encoded) == start)

        let end = HKSVRTPStreamingControlRequest(sessionIdentifier: Self.uuid2, command: .end)
        let endTLV = try TLV8(data: end.encoded)
        #expect(endTLV.items.map(\.type) == [0x01, 0x02])
        #expect(endTLV.byte(ofType: 0x02) == 1)
        #expect(try HKSVRTPStreamingControlRequest.decode(end.encoded) == end)

        for status in HKSVRTPStreamingControlResponse.Status.allCases {
            let response = HKSVRTPStreamingControlResponse(sessionIdentifier: Self.uuid1, status: status)
            #expect(try HKSVRTPStreamingControlResponse.decode(response.encoded) == response)
        }
        #expect(HKSVRTPStreamingControlResponse.Status.allCases.map(\.rawValue) == [0, 1, 2, 3, 4])
    }

    // MARK: WebRTC

    @Test("WebRTC solicit offer request and response round-trip")
    func webRTCSolicitOffer() throws {
        let empty = HKSVWebRTCSolicitOfferRequest()
        #expect(empty.encoded.isEmpty)
        #expect(try HKSVWebRTCSolicitOfferRequest.decode(Data()) == empty)

        let withOptions = HKSVWebRTCSolicitOfferRequest(options: HKSVWebRTCOfferOptions(sframeEnabled: true))
        let optionsTLV = try TLV8(data: withOptions.encoded)
        #expect(optionsTLV.items.map(\.type) == [0x01])
        let inner = try TLV8(data: try #require(optionsTLV.value(ofType: 0x01)))
        #expect(inner.items.map(\.type) == [0x01])
        #expect(inner.byte(ofType: 0x01) == 1)
        #expect(try HKSVWebRTCSolicitOfferRequest.decode(withOptions.encoded) == withOptions)

        let response = HKSVWebRTCSolicitOfferResponse(
            sessionIdentifier: Self.uuid1,
            sdpOffer: "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n",
            additionalCandidates: [
                HKSVWebRTCICECandidate(candidate: "candidate:1 1 udp 2130706431 192.0.2.10 50112 typ host", sdpMid: "0", sdpMLineIndex: 0),
                HKSVWebRTCICECandidate(candidate: "candidate:2 1 tcp 1671430143 192.0.2.10 80 typ host tcptype active", sdpMid: "1", sdpMLineIndex: 1),
            ],
            status: .success,
            sframeConfiguration: HKSVSFrameKey(key: Data(repeating: 0x77, count: 32), kid: 0x0000_0000_0000_8001)
        )
        let tlv = try TLV8(data: response.encoded)
        // Two candidate entries separated by a type-0 list delimiter.
        #expect(tlv.items.map(\.type) == [0x01, 0x02, 0x03, 0x00, 0x03, 0x04, 0x05])
        let candidates = tlv.values(ofType: 0x03)
        #expect(candidates.count == 2)
        let candidateTLV = try TLV8(data: candidates[0])
        #expect(candidateTLV.items.map(\.type) == [0x01, 0x02, 0x03])
        #expect(candidateTLV.string(ofType: 0x01) == "candidate:1 1 udp 2130706431 192.0.2.10 50112 typ host")
        #expect(candidateTLV.string(ofType: 0x02) == "0")
        #expect(candidateTLV.value(ofType: 0x03) == Data([0x00, 0x00]))
        let sframe = try HKSVSFrameKey.decode(try #require(tlv.value(ofType: 0x05)))
        #expect(sframe.key.count == 32)
        #expect(sframe.kid == 0x8001)
        #expect(try HKSVWebRTCSolicitOfferResponse.decode(response.encoded) == response)

        let error = HKSVWebRTCSolicitOfferResponse(sessionIdentifier: Self.uuid2, status: .error)
        #expect(try HKSVWebRTCSolicitOfferResponse.decode(error.encoded) == error)
        #expect(HKSVWebRTCSolicitOfferStatus.allCases.map(\.rawValue) == [0, 1, 2])

        // Candidate without mid / m-line index omits fields 2 and 3.
        let bareCandidate = HKSVWebRTCICECandidate(candidate: "candidate:3 1 udp 1 192.0.2.1 9 typ host")
        let bareTLV = try TLV8(data: bareCandidate.encoded)
        #expect(bareTLV.items.map(\.type) == [0x01])
        #expect(try HKSVWebRTCICECandidate.decode(bareCandidate.encoded) == bareCandidate)
    }

    @Test("WebRTC provide answer, streaming control, reoffer and update session round-trip")
    func webRTCSessionMessages() throws {
        let candidate = HKSVWebRTCICECandidate(candidate: "candidate:1 1 udp 1 192.0.2.1 9 typ host", sdpMid: "0", sdpMLineIndex: 0)

        let answer = HKSVWebRTCProvideAnswerRequest(
            sessionIdentifier: Self.uuid1,
            sdpAnswer: "v=0\r\na=group:BUNDLE 0 1 2 3\r\n",
            additionalCandidates: [candidate]
        )
        let answerTLV = try TLV8(data: answer.encoded)
        #expect(answerTLV.items.map(\.type) == [0x01, 0x02, 0x03])
        #expect(try HKSVWebRTCProvideAnswerRequest.decode(answer.encoded) == answer)

        let status = HKSVWebRTCSessionStatusResponse(sessionIdentifier: Self.uuid1, status: .unknownSessionIdentifier)
        let statusTLV = try TLV8(data: status.encoded)
        #expect(statusTLV.items.map(\.type) == [0x01, 0x02])
        #expect(statusTLV.byte(ofType: 0x02) == 1)
        #expect(try HKSVWebRTCSessionStatusResponse.decode(status.encoded) == status)
        #expect(HKSVWebRTCStreamingStatus.allCases.map(\.rawValue) == [0, 1, 2, 3])

        let control = HKSVWebRTCStreamingControlRequest(sessionIdentifier: Self.uuid2, command: .end)
        let controlTLV = try TLV8(data: control.encoded)
        #expect(controlTLV.items.map(\.type) == [0x01, 0x02])
        #expect(controlTLV.byte(ofType: 0x02) == 1)
        #expect(try HKSVWebRTCStreamingControlRequest.decode(control.encoded) == control)

        let reoffer = HKSVWebRTCReofferRequest(
            sessionIdentifier: Self.uuid2,
            sdpOffer: "v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 110\r\n",
            options: HKSVWebRTCOfferOptions(sframeEnabled: false)
        )
        let reofferTLV = try TLV8(data: reoffer.encoded)
        #expect(reofferTLV.items.map(\.type) == [0x01, 0x02, 0x03])
        #expect(try HKSVWebRTCReofferRequest.decode(reoffer.encoded) == reoffer)

        let reofferResponse = HKSVWebRTCReofferResponse(
            sessionIdentifier: Self.uuid2,
            sdpAnswer: "v=0\r\n",
            status: .success,
            sframeConfiguration: HKSVSFrameKey(key: Data(repeating: 0x11, count: 32), kid: 0x8002)
        )
        let reofferResponseTLV = try TLV8(data: reofferResponse.encoded)
        #expect(reofferResponseTLV.items.map(\.type) == [0x01, 0x02, 0x03, 0x04])
        #expect(try HKSVWebRTCReofferResponse.decode(reofferResponse.encoded) == reofferResponse)

        let update = HKSVWebRTCUpdateSessionRequest(
            sessionIdentifier: Self.uuid1,
            receiveKeysToAdd: [
                HKSVSFrameKey(key: Data(repeating: 0x22, count: 32), kid: 0x8001),
                HKSVSFrameKey(key: Data(repeating: 0x33, count: 32), kid: 0x8002),
            ],
            receiveKIDsToRemove: [HKSVSFrameKID(kid: 0x8003), HKSVSFrameKID(kid: 0x8004)]
        )
        let updateTLV = try TLV8(data: update.encoded)
        #expect(updateTLV.items.map(\.type) == [0x01, 0x02, 0x00, 0x02, 0x03, 0x00, 0x03])
        let keyEntries = updateTLV.values(ofType: 0x02)
        #expect(keyEntries.count == 2)
        #expect(try HKSVSFrameKey.decode(keyEntries[1]).kid == 0x8002)
        let kidEntries = updateTLV.values(ofType: 0x03)
        #expect(kidEntries.count == 2)
        let firstKID = try TLV8(data: kidEntries[0])
        #expect(firstKID.value(ofType: 0x01) == Data([0x03, 0x80, 0, 0, 0, 0, 0, 0]))
        #expect(try HKSVWebRTCUpdateSessionRequest.decode(update.encoded) == update)
    }

    // MARK: Error handling

    @Test("malformed TLV payloads throw descriptive errors")
    func decodeErrors() throws {
        func expectError<T>(_ expression: @autoclosure () throws -> T, _ check: (HKSV2TLVError) -> Bool) {
            do {
                _ = try expression()
                Issue.record("expected HKSV2TLVError")
            } catch let error as HKSV2TLVError {
                #expect(check(error))
            } catch {
                Issue.record("unexpected error \(error)")
            }
        }

        // Truncated TLV8: length byte says 4 bytes but only 2 follow.
        expectError(try HKSVCameraKey.decode(Data([0x01, 0x04, 0xAA, 0xBB]))) { error in
            if case .malformedTLV = error { return true }
            return false
        }
        // Missing required field.
        expectError(try HKSVCameraKeyID.decode(Data([0x02, 0x01, 0x00]))) { error in
            error == .missingField("Camera Key ID.Key ID")
        }
        // Wrong field length (Start must be a little-endian uint64).
        expectError(try HKSVBufferActivityCommand.decode(Data([0x01, 0x04, 1, 2, 3, 4, 0x02, 0x02, 1, 2, 0x03, 0x01, 1]))) { error in
            error == .invalidFieldLength(field: "Buffer Activity Command.Start", expected: "8", actual: 4)
        }
        let shortDuration = TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(0)),
            TLV8.Item(type: 0x02, value: Data([1, 2])),
            TLV8.Item(type: 0x03, value: Data([1])),
        ]).encoded
        expectError(try HKSVBufferActivityCommand.decode(shortDuration)) { error in
            error == .invalidFieldLength(field: "Buffer Activity Command.Duration", expected: "8", actual: 2)
        }
        // Unknown enum value.
        let badActivity = TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(0)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint64LE(4000)),
            TLV8.Item(type: 0x03, value: Data([9])),
        ]).encoded
        expectError(try HKSVBufferActivityCommand.decode(badActivity)) { error in
            error == .invalidValue(field: "Buffer Activity Command.Activity", value: "9")
        }
        // Boolean byte other than 0/1.
        expectError(try HKSVCameraClientCertificateStatus.decode(Data([0x01, 0x01, 0x02]))) { error in
            error == .invalidValue(field: "Camera Client Certificate Status.Needs Update", value: "2")
        }
        // Invalid UTF-8 URL.
        expectError(try HKSVCameraRecordingPublishingPoint.decode(Data([0x01, 0x02, 0xFF, 0xFE, 0x02, 0x00]))) { error in
            error == .invalidUTF8(field: "Publishing Point.URL")
        }
        // UUID field of the wrong length (RTP control session identifier).
        expectError(try HKSVRTPStreamingControlRequest.decode(Data([0x01, 0x04, 1, 2, 3, 4, 0x02, 0x01, 0x01]))) { error in
            error == .invalidFieldLength(field: "RTP Streaming Control.Session Identifier", expected: "16", actual: 4)
        }
        // Polygon vertices of 3 bytes are not X,Y uint16 pairs.
        let badPolygon = TLV8([
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: Self.uuid1)),
            TLV8.Item(type: 0x03, value: Data([1, 2, 3])),
        ]).encoded
        expectError(try HKSVZonePolygon.decode(badPolygon)) { error in
            error == .invalidFieldLength(field: "Polygon.Vertices", expected: "multiple of 4", actual: 3)
        }
        // Missing method inside a zone data entry.
        expectError(try HKSVZoneData.decode(Data([0x03, 0x00]))) { error in
            error == .missingField("Zone Data.Method")
        }
        // Only zone data version 2 is defined.
        expectError(try HKSVCameraZones.decode(Data([0x01, 0x01, 0x01]))) { error in
            error == .invalidValue(field: "Camera Zones.Zone Data Version", value: "1")
        }
        // Empty zone list decodes to no zone data entries.
        #expect(try HKSVCameraZones.decode(HKSVCameraZones().encoded).zoneData.isEmpty)
    }

    @Test("golden vectors from the reference implementation match byte for byte")
    func goldenVectors() throws {
        // Supported Video Stream Tiers: three tiers separated by type-0 list delimiters at the
        // top level (fields 1 codec, 2 payload type, then repeated field 3 tiers).
        let videoTiers = HKSVSupportedVideoStreamTiers(
            codec: .h265,
            payloadType: 99,
            tiers: [
                HKSVVideoStreamTier(identifier: 1, quality: .high, targetAverageBitrateKbps: 4500, width: 3840, height: 2160, frameRate: 30),
                HKSVVideoStreamTier(identifier: 2, quality: .medium, targetAverageBitrateKbps: 1700, width: 1920, height: 1080, frameRate: 30),
                HKSVVideoStreamTier(identifier: 0xFFFF_FFFF, quality: .low, targetAverageBitrateKbps: 180, width: 640, height: 360, frameRate: 15),
            ]
        )
        let videoHex = "010102020163031a0104010000000201020304941100000402000f0502700806011e0000031a0104020000000201030304a4060000040280"
            + "070502380406011e0000031a0104ffffffff0201040304b4000000040280020502680106010f"
        #expect(videoTiers.encoded == hexData(videoHex))
        #expect(try HKSVSupportedVideoStreamTiers.decode(hexData(videoHex)) == videoTiers)

        // Audio tiers single-tier vector.
        let audioTiers = HKSVSupportedAudioStreamTiers(
            codec: .opus, payloadType: 110,
            tiers: [HKSVAudioStreamTier(identifier: 1, targetAverageBitrateBps: 24_000)]
        )
        #expect(audioTiers.encoded == hexData("01010302016e03180104010000000204c05d0000030104040102050114060101"))

        // Camera Zones version 2 with one zone data entry holding two polygons.
        let zone1 = HKSVZonePolygon(
            identifier: UUID(uuidString: "A0000001-0000-4000-8000-000000000001")!,
            vertices: [
                HKSVZoneVertex(x: 0, y: 0), HKSVZoneVertex(x: 1920, y: 0),
                HKSVZoneVertex(x: 1920, y: 1080), HKSVZoneVertex(x: 0, y: 1080),
            ]
        )
        let zone2 = HKSVZonePolygon(
            identifier: UUID(uuidString: "A0000002-0000-4000-8000-000000000002")!,
            vertices: [HKSVZoneVertex(x: 100, y: 200), HKSVZoneVertex(x: 300, y: 200), HKSVZoneVertex(x: 200, y: 400)]
        )
        let zones = HKSVCameraZones(method: .normal, polygons: [zone1, zone2])
        let zonesHex = "010102024d01010103240110a0000001000040008000000000000001031000000000800700008007380400003804000003200110a0000002"
            + "000040008000000000000002030c6400c8002c01c800c8009001"
        #expect(zones.encoded == hexData(zonesHex))
        #expect(try HKSVCameraZones.decode(hexData(zonesHex)) == zones)

        // Two zone data entries use a type-0 list delimiter between field-2 entries.
        let twoEntries = HKSVCameraZones(zoneData: [
            HKSVZoneData(method: .normal, polygons: [zone1, zone2]),
            HKSVZoneData(method: .inverted, polygons: [zone2]),
        ])
        let twoEntriesHex = "010102024d01010103240110a0000001000040008000000000000001031000000000800700008007380400003804000003200110a0000002"
            + "000040008000000000000002030c6400c8002c01c800c80090010000022501010203200110a0000002000040008000000000000002030c64"
            + "00c8002c01c800c8009001"
        #expect(twoEntries.encoded == hexData(twoEntriesHex))
        let decodedTwo = try HKSVCameraZones.decode(hexData(twoEntriesHex))
        #expect(decodedTwo.zoneData.count == 2)
        #expect(decodedTwo.zoneData[1].method == .inverted)
        #expect(decodedTwo.zoneData[1].polygons == [zone2])
    }

    @Test("UUID and integer helpers use network-order bytes and little-endian integers")
    func helpers() throws {
        let data = HKSVUUID.data(from: Self.uuid1)
        #expect(data == hexData("3E1A0001000040008000000000000001"))
        #expect(HKSVUUID.uuid(from: data) == Self.uuid1)
        #expect(HKSVUUID.uuid(from: Data(repeating: 0, count: 15)) == nil)
        #expect(HKSVUUID.uppercaseString(Self.uuid2) == "B1CDEF02-1234-4567-89AB-CDEF01234567")
        #expect(HKSVTLV.uint16LE(0x1234) == Data([0x34, 0x12]))
        #expect(HKSVTLV.uint32LE(0x12345678) == Data([0x78, 0x56, 0x34, 0x12]))
        #expect(HKSVTLV.uint64LE(0x0102030405060708) == Data([0x08, 0x07, 0x06, 0x05, 0x04, 0x03, 0x02, 0x01]))
        #expect(HKSVTLV.bool(true) == Data([1]))
        #expect(HKSVTLV.bool(false) == Data([0]))
        #expect(HKSVTLV.littleEndian(UInt16.self, HKSVTLV.uint16LE(0xBEEF)) == 0xBEEF)
    }
}
