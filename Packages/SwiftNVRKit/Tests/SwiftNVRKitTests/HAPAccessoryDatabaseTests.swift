import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP accessory database")
struct HAPAccessoryDatabaseTests {
    @Test("canonicalizes short and full type identifiers")
    func uuidHelpers() {
        #expect(HAPUUID.canonical("0000003E-0000-1000-8000-0026BB765291") == "3E")
        #expect(HAPUUID.canonical("00000110-0000-1000-8000-0026BB765291") == "110")
        #expect(HAPUUID.canonical("0000021A-0000-1000-8000-0026BB765291") == "21A")
        #expect(HAPUUID.canonical("3e") == "3E")
        #expect(HAPUUID.canonical("0x110") == "110")
        let custom = "12345678-1234-1234-1234-123456789ABC"
        #expect(HAPUUID.canonical(custom) == custom)
        #expect(HAPUUID.full("110") == "00000110-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full("3E") == "0000003E-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full("21A") == "0000021A-0000-1000-8000-0026BB765291")
    }

    @Test("JSON values encode, decode and interpret booleans and numbers")
    func jsonValues() throws {
        let values: [HAPJSONValue] = [true, 0, 42, .double(3.5), "text", .null, .array([.int(1), .int(2)]), .object(["a": true])]
        let data = try JSONEncoder().encode(values)
        let decoded = try JSONDecoder().decode([HAPJSONValue].self, from: data)
        #expect(decoded == values)

        #expect(HAPJSONValue.bool(true).boolValue == true)
        #expect(HAPJSONValue.int(1).boolValue == true)
        #expect(HAPJSONValue.int(0).boolValue == false)
        #expect(HAPJSONValue.int(2).boolValue == nil)
        #expect(HAPJSONValue.string("true").boolValue == nil)
        #expect(HAPJSONValue.int(-5).intValue == -5)
        #expect(HAPJSONValue.uint(5).intValue == 5)
        #expect(HAPJSONValue.double(1.25).doubleValue == 1.25)
        #expect(HAPJSONValue.int(3).doubleValue == 3.0)
        #expect(HAPJSONValue.object(["k": 1])["k"] == 1)
    }

    @Test("permissions serialize as HAP JSON permission strings")
    func permissionsJSON() throws {
        let permissions: HAPCharacteristicPermissions = [.pairedRead, .pairedWrite, .notify, .timedWrite, .writeResponse]
        #expect(permissions.jsonValues == ["pr", "pw", "ev", "tw", "wr"])
        let data = try JSONEncoder().encode(permissions)
        #expect(String(decoding: data, as: UTF8.self) == "[\"pr\",\"pw\",\"ev\",\"tw\",\"wr\"]")
        #expect(try JSONDecoder().decode(HAPCharacteristicPermissions.self, from: data) == permissions)
        #expect(HAPCharacteristicPermissions(jsonValues: ["pr", "pw", "ev"]).jsonValues == ["pr", "pw", "ev"])
    }

    @Test("characteristic format validation accepts valid values and rejects invalid ones")
    func formatValidation() {
        func characteristic(_ format: HAPCharacteristicFormat, min: Double? = nil, max: Double? = nil, maxLen: Int? = nil) -> HAPCharacteristic {
            HAPCharacteristic(iid: 1, type: "23", perms: [.pairedRead, .pairedWrite], format: format, minValue: min, maxValue: max, maxLen: maxLen)
        }
        func decode(_ json: HAPJSONValue, _ format: HAPCharacteristicFormat, min: Double? = nil, max: Double? = nil, maxLen: Int? = nil) -> Result<HAPCharacteristicValue, HAPStatus> {
            format.decode(json, for: characteristic(format, min: min, max: max, maxLen: maxLen))
        }

        #expect(decode(true, .bool) == .success(.bool(true)))
        #expect(decode(1, .bool) == .success(.bool(true)))
        #expect(decode(0, .bool) == .success(.bool(false)))
        #expect(decode(2, .bool) == .failure(.invalidValueInRequest))
        #expect(decode("true", .bool) == .failure(.invalidValueInRequest))

        #expect(decode(255, .uint8) == .success(.uint(255)))
        #expect(decode(256, .uint8) == .failure(.invalidValueInRequest))
        #expect(decode(-1, .uint8) == .failure(.invalidValueInRequest))
        #expect(decode(65535, .uint16) == .success(.uint(65535)))
        #expect(decode(65536, .uint16) == .failure(.invalidValueInRequest))
        #expect(decode(70000, .uint32) == .success(.uint(70000)))
        #expect(decode(10, .uint8, min: 10, max: 20) == .success(.uint(10)))
        #expect(decode(21, .uint8, min: 10, max: 20) == .failure(.invalidValueInRequest))

        #expect(decode(-7, .int) == .success(.int(-7)))
        #expect(decode(3_000_000_000, .int) == .failure(.invalidValueInRequest))
        #expect(decode(1, .float) == .success(.float(1.0)))
        #expect(decode(.double(2.5), .float) == .success(.float(2.5)))
        #expect(decode(false, .float) == .failure(.invalidValueInRequest))

        #expect(decode("hello", .string) == .success(.string("hello")))
        #expect(decode(.string(String(repeating: "a", count: 65)), .string) == .failure(.invalidValueInRequest))
        #expect(decode("short", .string, maxLen: 3) == .failure(.invalidValueInRequest))

        let payload = Data([0x06, 0x01, 0x02])
        #expect(decode(.string(payload.base64EncodedString()), .tlv8) == .success(.tlv8(payload)))
        #expect(decode("not base64!", .tlv8) == .failure(.invalidValueInRequest))
        #expect(decode(.string(payload.base64EncodedString()), .data) == .success(.data(payload)))

        // Typed values serialize back to JSON (TLV8/data as Base64).
        #expect(HAPCharacteristicValue.tlv8(payload).jsonValue == .string(payload.base64EncodedString()))
        #expect(HAPCharacteristicValue.bool(true).jsonValue == .bool(true))
        #expect(HAPCharacteristicValue.uint(7).jsonValue == .int(7))
        #expect(HAPCharacteristicValue.float(1.5).jsonValue == .double(1.5))
    }

    @Test("accessories JSON matches the HAP /accessories shape")
    func accessoriesJSONShape() throws {
        let database = HAPAccessoryDatabase(accessories: [
            HAPAccessory(aid: 1, services: [
                HAPService(iid: 1, type: "0000003E-0000-1000-8000-0026BB765291", characteristics: [
                    HAPCharacteristic(iid: 2, type: "14", perms: [.pairedWrite], format: .bool),
                    HAPCharacteristic(iid: 3, type: "23", perms: [.pairedRead], format: .string, value: .string("Bridge")),
                    HAPCharacteristic(iid: 4, type: "117", perms: [.pairedRead, .pairedWrite], format: .tlv8),
                    HAPCharacteristic(iid: 5, type: "110", perms: [.pairedRead], format: .uint8, value: .int(1), minValue: 0, maxValue: 1),
                    HAPCharacteristic(iid: 6, type: "12345678-1234-1234-1234-123456789ABC", perms: [.notify], format: .data),
                ]),
            ]),
        ])

        // Lookup helpers.
        #expect(database.characteristic(aid: 1, iid: 3)?.value == .string("Bridge"))
        #expect(database.characteristic(aid: 1, iid: 99) == nil)
        #expect(database.characteristic(aid: 2, iid: 3) == nil)
        #expect(database.service(aid: 1, iid: 1)?.type == "3E")

        let json = try database.accessoriesJSONData()
        let root = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        let accessories = try #require(root["accessories"] as? [[String: Any]])
        #expect(accessories.count == 1)
        #expect(accessories[0]["aid"] as? Int == 1)
        let services = try #require(accessories[0]["services"] as? [[String: Any]])
        #expect(services[0]["iid"] as? Int == 1)
        #expect(services[0]["type"] as? String == "3E")
        #expect(services[0]["primary"] == nil)
        let characteristics = try #require(services[0]["characteristics"] as? [[String: Any]])
        #expect(characteristics.count == 5)

        // Write-only Identify: no value key, type and perms arrays.
        #expect(characteristics[0]["iid"] as? Int == 2)
        #expect(characteristics[0]["type"] as? String == "14")
        #expect(characteristics[0]["format"] as? String == "bool")
        #expect(characteristics[0]["perms"] as? [String] == ["pw"])
        #expect(characteristics[0]["value"] == nil)

        // Readable static value.
        #expect(characteristics[1]["value"] as? String == "Bridge")

        // Readable characteristic without a static value includes null.
        #expect(characteristics[2]["type"] as? String == "117")
        #expect(characteristics[2]["perms"] as? [String] == ["pr", "pw"])
        #expect(characteristics[2]["value"] is NSNull)

        // Metadata is not part of /accessories characteristic objects.
        #expect(characteristics[3]["value"] as? Int == 1)
        #expect(characteristics[3]["minValue"] == nil)
        #expect(characteristics[3]["maxValue"] == nil)

        // Notify-only characteristic is not paired-read, so no value key; custom UUID stays full.
        #expect(characteristics[4]["type"] as? String == "12345678-1234-1234-1234-123456789ABC")
        #expect(characteristics[4]["perms"] as? [String] == ["ev"])
        #expect(characteristics[4]["value"] == nil)
    }

    @Test("database codable round trip preserves meta and values")
    func codableRoundTrip() throws {
        let database = HAPAccessoryDatabase(accessories: [
            HAPAccessory(aid: 1, services: [
                HAPService(iid: 1, type: "3E", characteristics: [
                    HAPCharacteristic(iid: 2, type: "23", perms: [.pairedRead], format: .string, value: .string("Camera"), unit: "seconds", minValue: 1, maxValue: 9, minStep: 1, maxLen: 64, maxDataLen: nil),
                ], primary: true),
            ]),
        ])
        let decoded = try JSONDecoder().decode(HAPAccessoryDatabase.self, from: JSONEncoder().encode(database))
        #expect(decoded == database)
        #expect(decoded.accessories[0].services[0].primary == true)
    }
}

@Suite("HAP camera accessory profiles")
struct HAPCameraProfileTests {
    private func spec(_ id: String, name: String, mode: HAPCameraMode, exposeMotionSensor: Bool = true) -> HAPCameraAccessorySpec {
        HAPCameraAccessorySpec(id: id, name: name, mode: mode, exposeMotionSensor: exposeMotionSensor)
    }

    private func characteristic(_ accessory: HAPAccessory, serviceType: String, characteristicType: String) -> HAPCharacteristic? {
        accessory.services.first(where: { $0.type == serviceType })?.characteristics.first(where: { $0.type == characteristicType })
    }

    private func characteristicTypes(_ accessory: HAPAccessory, serviceType: String) -> [String] {
        accessory.services.first(where: { $0.type == serviceType })?.characteristics.map(\.type) ?? []
    }

    @Test("camera modes resolve to the right runtime profile")
    func modeResolution() {
        #expect(HAPCameraMode.off.runtimeProfile(supportsHKSV: true) == nil)
        #expect(HAPCameraMode.legacyRTP.runtimeProfile(supportsHKSV: true) == .legacyRTP)
        #expect(HAPCameraMode.legacyRTP.runtimeProfile(supportsHKSV: false) == .legacyRTP)
        #expect(HAPCameraMode.hksv2.runtimeProfile(supportsHKSV: false) == .hksv2)
        #expect(HAPCameraMode.automatic.runtimeProfile(supportsHKSV: false) == .legacyRTP)
        #expect(HAPCameraMode.automatic.runtimeProfile(supportsHKSV: true) == .hksv2)
        #expect(Set(HAPCameraMode.allCases.map(\.rawValue)) == ["off", "automatic", "legacyRTP", "hksv2"])
    }

    @Test("bridge database assigns aids and services according to each camera's mode")
    func bridgeDatabaseShape() throws {
        let identity = makeTestIdentity(name: "SwiftNVR Bridge")
        let cameras = [
            spec("off-cam", name: "Garage", mode: .off),
            spec("auto-cam", name: "Front Door", mode: .automatic),
            spec("legacy-cam", name: "Back Yard", mode: .legacyRTP),
            spec("hksv-cam", name: "Driveway", mode: .hksv2),
        ]
        let legacyOnly = HAPCameraAccessoryBuilder.bridgeDatabase(identity: identity, cameras: cameras, supportsHKSV: false)
        #expect(legacyOnly.accessories.map(\.aid) == [1, 2, 3, 4])
        #expect(legacyOnly.accessories[1].services.first?.characteristics.first(where: { $0.type == HAPCharacteristicType.name })?.value == .string("Front Door"))

        let withHKSV = HAPCameraAccessoryBuilder.bridgeDatabase(identity: identity, cameras: cameras, supportsHKSV: true)
        #expect(withHKSV.accessories.map(\.aid) == [1, 2, 3, 4])

        // Bridge accessory (aid 1).
        let bridge = withHKSV.accessories[0]
        #expect(bridge.services.map(\.type) == ["3E", "A2"])
        #expect(characteristicTypes(bridge, serviceType: "3E") == ["14", "23", "20", "21", "30", "52"])
        #expect(characteristicTypes(bridge, serviceType: "A2") == ["37"])
        #expect(characteristic(bridge, serviceType: "A2", characteristicType: "37")?.value == .string("1.1.0"))
        #expect(characteristic(bridge, serviceType: "3E", characteristicType: "23")?.value == .string("SwiftNVR Bridge"))
        #expect(characteristic(bridge, serviceType: "3E", characteristicType: "30")?.value == .string(identity.deviceID))

        // automatic -> legacyRTP without HKSV support, -> hksv2 with HKSV support.
        let automaticLegacy = legacyOnly.accessories[1]
        #expect(automaticLegacy.services.map(\.type) == ["3E", "110", "85"])
        let automaticHKSV = withHKSV.accessories[1]
        #expect(automaticHKSV.services.map(\.type) == ["3E", "110", "21A", "204", "129", "85"])

        let legacy = withHKSV.accessories[2]
        #expect(legacy.services.map(\.type) == ["3E", "110", "85"])
        let hksv = withHKSV.accessories[3]
        #expect(hksv.services.map(\.type) == ["3E", "110", "21A", "204", "129", "85"])

        // Instance IDs are unique (and increasing) within every accessory.
        for accessory in withHKSV.accessories {
            let serviceIIDs = accessory.services.map(\.iid)
            let characteristicIIDs = accessory.services.flatMap { $0.characteristics.map(\.iid) }
            let all = serviceIIDs + characteristicIIDs
            #expect(Set(all).count == all.count, "duplicate iids in aid \(accessory.aid)")
            #expect(serviceIIDs == serviceIIDs.sorted())
            #expect(serviceIIDs.first == 1)
            for service in accessory.services {
                let iids = service.characteristics.map(\.iid)
                #expect(iids == iids.sorted(), "characteristic iids should increase within service \(service.type)")
                #expect(iids.allSatisfy { $0 > service.iid }, "characteristic iids follow their service iid")
            }
            for (previous, next) in zip(accessory.services, accessory.services.dropFirst()) {
                let lastUsed = previous.characteristics.map(\.iid).max() ?? previous.iid
                #expect(next.iid > lastUsed, "service iids follow the previous service's characteristics")
            }
        }
    }

    @Test("camera services expose the expected characteristics and permissions")
    func cameraServiceCharacteristics() throws {
        let identity = makeTestIdentity()
        let cameraSpec = HAPCameraAccessorySpec(id: "cam-1", name: "Porch", mode: .hksv2, firmwareRevision: "2.3.4")
        let database = HAPCameraAccessoryBuilder.bridgeDatabase(
            identity: identity,
            cameras: [cameraSpec],
            supportsHKSV: true,
            firmwareRevision: "9.9.9"
        )
        #expect(database.accessories[0].services[0].characteristics.first(where: { $0.type == "52" })?.value == .string("9.9.9"))
        let camera = database.accessories[1]
        #expect(camera.aid == 2)

        // Accessory information.
        #expect(characteristicTypes(camera, serviceType: "3E") == ["14", "23", "20", "21", "30", "52"])
        #expect(characteristic(camera, serviceType: "3E", characteristicType: "30")?.value == .string("cam-1"))
        #expect(characteristic(camera, serviceType: "3E", characteristicType: "52")?.value == .string("2.3.4"))

        // CameraRTPStreamManagement.
        #expect(characteristicTypes(camera, serviceType: "110") == ["B0", "120", "114", "115", "116", "117", "118"])
        #expect(characteristic(camera, serviceType: "110", characteristicType: "114")?.perms == [.pairedRead])
        #expect(characteristic(camera, serviceType: "110", characteristicType: "114")?.format == .tlv8)
        #expect(characteristic(camera, serviceType: "110", characteristicType: "118")?.perms == [.pairedRead, .pairedWrite])
        #expect(characteristic(camera, serviceType: "110", characteristicType: "118")?.value == nil)
        #expect(characteristic(camera, serviceType: "110", characteristicType: "B0")?.value == .int(1))

        // CameraOperatingMode.
        #expect(characteristicTypes(camera, serviceType: "21A") == ["21B", "223", "225", "21D", "227"])
        #expect(characteristic(camera, serviceType: "21A", characteristicType: "227")?.perms == [.pairedRead, .pairedWrite, .notify, .timedWrite])

        // CameraRecordingManagement.
        #expect(characteristicTypes(camera, serviceType: "204") == ["B0", "226", "205", "206", "207", "209"])
        #expect(characteristic(camera, serviceType: "204", characteristicType: "B0")?.value == .int(0))
        #expect(characteristic(camera, serviceType: "204", characteristicType: "226")?.perms == [.pairedRead, .pairedWrite, .notify, .timedWrite])
        #expect(characteristic(camera, serviceType: "204", characteristicType: "209")?.perms == [.pairedRead, .pairedWrite, .notify])
        #expect(characteristic(camera, serviceType: "204", characteristicType: "209")?.value == nil)

        // DataStreamTransportManagement.
        #expect(characteristicTypes(camera, serviceType: "129") == ["130", "131", "37"])
        #expect(characteristic(camera, serviceType: "129", characteristicType: "37")?.value == .string("1.0"))

        // MotionSensor.
        #expect(characteristicTypes(camera, serviceType: "85") == ["22"])
        #expect(characteristic(camera, serviceType: "85", characteristicType: "22")?.format == .bool)
        #expect(characteristic(camera, serviceType: "85", characteristicType: "22")?.value == .bool(false))

        // A camera with motion disabled omits the sensor service.
        let noMotion = HAPCameraAccessoryBuilder.bridgeDatabase(
            identity: identity,
            cameras: [spec("cam-2", name: "Quiet", mode: .legacyRTP, exposeMotionSensor: false)],
            supportsHKSV: false
        )
        #expect(noMotion.accessories[1].services.map(\.type) == ["3E", "110"])
    }

    @Test("legacy streaming TLV configuration decodes to the expected fields")
    func legacyStreamingTLV() throws {
        let video = HAPCameraAccessoryBuilder.supportedVideoStreamConfiguration()
        let outer = try TLV8(data: video)
        #expect(outer.items.count == 1)
        #expect(outer.items[0].type == 0x01)
        let codec = try TLV8(data: outer.items[0].value)
        #expect(codec.byte(ofType: 0x01) == 0) // H.264
        let parameters = try TLV8(data: try #require(codec.value(ofType: 0x02)))
        #expect(parameters.values(ofType: 0x01).compactMap(\.first) == [0, 1, 2])
        #expect(parameters.values(ofType: 0x02).compactMap(\.first) == [0, 1, 2])
        #expect(parameters.byte(ofType: 0x03) == 0) // non-interleaved packetization
        let attributes = codec.values(ofType: 0x03).map { try! TLV8(data: $0) }
        #expect(attributes.count == 4)
        let first = attributes[0]
        #expect(first.value(ofType: 0x01) == Data([0x80, 0x07])) // 1920 LE
        #expect(first.value(ofType: 0x02) == Data([0x38, 0x04])) // 1080 LE
        #expect(first.byte(ofType: 0x03) == 30)

        // Wire layout check: repeated attributes are separated by a 00 00 delimiter.
        #expect(Array(video.prefix(2)) == [0x01, UInt8(video.count - 2)])

        let audio = HAPCameraAccessoryBuilder.supportedAudioStreamConfiguration()
        let audioTLV = try TLV8(data: audio)
        let audioCodec = try TLV8(data: try #require(audioTLV.value(ofType: 0x01)))
        #expect(audioCodec.byte(ofType: 0x01) == 3) // Opus
        let audioParameters = try TLV8(data: try #require(audioCodec.value(ofType: 0x02)))
        #expect(audioParameters.byte(ofType: 0x01) == 1) // channels
        #expect(audioParameters.byte(ofType: 0x02) == 0) // variable bitrate
        #expect(audioParameters.values(ofType: 0x03).compactMap(\.first) == [1, 2]) // 16, 24 kHz
        #expect(audioTLV.byte(ofType: 0x02) == 0) // comfort noise unsupported

        let rtp = try TLV8(data: HAPCameraAccessoryBuilder.supportedRTPConfiguration())
        #expect(rtp.values(ofType: 0x02).compactMap(\.first) == [0])
        let rtpBoth = try TLV8(data: HAPCameraAccessoryBuilder.supportedRTPConfiguration(cryptoSuites: [0, 2]))
        #expect(rtpBoth.values(ofType: 0x02).compactMap(\.first) == [0, 2])
        #expect(rtpBoth.items.contains(where: { $0.type == 0x00 && $0.value.isEmpty }))
    }

    @Test("HKSV recording TLV configurations advertise HEVC/fMP4 by default")
    func recordingTLV() throws {
        let cameraConfig = try TLV8(data: HAPCameraAccessoryBuilder.supportedCameraRecordingConfiguration())
        #expect(cameraConfig.value(ofType: 0x01) == Data([0xA0, 0x0F, 0x00, 0x00])) // 4000 ms LE
        let triggers = try #require(cameraConfig.value(ofType: 0x02))
        #expect(triggers == Data([0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])) // motion, uint64 LE
        let container = try TLV8(data: try #require(cameraConfig.value(ofType: 0x03)))
        #expect(container.byte(ofType: 0x01) == 0) // fragmented MP4
        let containerParameters = try TLV8(data: try #require(container.value(ofType: 0x02)))
        #expect(containerParameters.value(ofType: 0x01) == Data([0xA0, 0x0F, 0x00, 0x00])) // 4000 ms fragments

        let videoConfig = try TLV8(data: HAPCameraAccessoryBuilder.supportedVideoRecordingConfiguration())
        let codec = try TLV8(data: try #require(videoConfig.value(ofType: 0x01)))
        #expect(codec.byte(ofType: 0x01) == 1) // HEVC
        let codecParameters = try TLV8(data: try #require(codec.value(ofType: 0x02)))
        #expect(codecParameters.values(ofType: 0x01).compactMap(\.first) == [0])
        #expect(codecParameters.values(ofType: 0x02).compactMap(\.first) == [0])
        #expect(codec.values(ofType: 0x03).count == 4)
        let h264 = try TLV8(data: HAPCameraAccessoryBuilder.supportedVideoRecordingConfiguration(.hksvH264))
        let h264Codec = try TLV8(data: try #require(h264.value(ofType: 0x01)))
        #expect(h264Codec.byte(ofType: 0x01) == 0) // H.264
        #expect(try TLV8(data: try #require(h264Codec.value(ofType: 0x02))).values(ofType: 0x01).compactMap(\.first) == [0, 1, 2])

        let audioConfig = try TLV8(data: HAPCameraAccessoryBuilder.supportedAudioRecordingConfiguration())
        let audioCodec = try TLV8(data: try #require(audioConfig.value(ofType: 0x01)))
        #expect(audioCodec.byte(ofType: 0x01) == 0) // AAC-LC
        let audioParameters = try TLV8(data: try #require(audioCodec.value(ofType: 0x02)))
        #expect(audioParameters.byte(ofType: 0x01) == 1) // channels
        #expect(audioParameters.byte(ofType: 0x02) == 0) // variable bitrate
        #expect(audioParameters.values(ofType: 0x03).compactMap(\.first) == [1, 2, 5]) // 16, 24, 48 kHz

        let dataStream = try TLV8(data: HAPCameraAccessoryBuilder.supportedDataStreamTransportConfiguration())
        let transport = try TLV8(data: try #require(dataStream.value(ofType: 0x01)))
        #expect(transport.byte(ofType: 0x01) == 0) // HomeKit Data Stream
    }

    @Test("built database serializes to valid /accessories JSON with capability values embedded")
    func databaseJSON() throws {
        let identity = makeTestIdentity()
        let database = HAPCameraAccessoryBuilder.bridgeDatabase(
            identity: identity,
            cameras: [spec("cam-1", name: "Porch", mode: .legacyRTP)],
            supportsHKSV: false
        )
        let json = try database.accessoriesJSONData()
        let root = try #require(try JSONSerialization.jsonObject(with: json) as? [String: Any])
        let accessories = try #require(root["accessories"] as? [[String: Any]])
        #expect(accessories.count == 2)
        let camera = accessories[1]
        #expect(camera["aid"] as? Int == 2)
        let services = try #require(camera["services"] as? [[String: Any]])
        let rtp = try #require(services.first(where: { ($0["type"] as? String) == "110" }))
        let characteristics = try #require(rtp["characteristics"] as? [[String: Any]])
        let supportedVideo = try #require(characteristics.first(where: { ($0["type"] as? String) == "114" }))
        let base64 = try #require(supportedVideo["value"] as? String)
        let decodedValue = try #require(Data(base64Encoded: base64))
        #expect(decodedValue == HAPCameraAccessoryBuilder.supportedVideoStreamConfiguration())
        let setupEndpoints = try #require(characteristics.first(where: { ($0["type"] as? String) == "118" }))
        #expect(setupEndpoints["value"] is NSNull)
        #expect(setupEndpoints["perms"] as? [String] == ["pr", "pw"])
        #expect(supportedVideo["perms"] as? [String] == ["pr"])

        // Static camera capability values are readable through the DB model as typed values.
        let videoCharacteristic = try #require(database.characteristic(aid: 2, iid: supportedVideo["iid"] as! Int))
        #expect(videoCharacteristic.format == .tlv8)
    }
}
