import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HKSV v2 accessory builder")
struct HKSV2AccessoryBuilderTests {
    private static let sensorUUID = UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283")!

    private func makeConfiguration(
        includeLegacy: Bool = false,
        includeMotion: Bool = true,
        includeOptionalMotion: Bool = true,
        includeOptionalGlobal: Bool = false
    ) -> HKSV2CameraConfiguration {
        HKSV2CameraConfiguration(
            sensorUUID: Self.sensorUUID,
            includeOptionalGlobalOperatingModeCharacteristics: includeOptionalGlobal,
            includeLegacyRTPStreamManagement: includeLegacy,
            exposeMotionSensor: includeMotion,
            includeOptionalMotionCharacteristics: includeOptionalMotion
        )
    }

    private func makeBaseSpec(mode: HAPCameraMode = .hksv2) -> HAPCameraAccessorySpec {
        HAPCameraAccessorySpec(id: "cam-1", name: "Front Door", mode: mode)
    }

    private func characteristic(_ accessory: HAPAccessory, serviceType: String, characteristicType: String) -> HAPCharacteristic? {
        accessory.services
            .first(where: { $0.type == HAPUUID.canonical(serviceType) })?
            .characteristics
            .first(where: { $0.type == HAPUUID.canonical(characteristicType) })
    }

    private func service(_ accessory: HAPAccessory, _ type: String) -> HAPService? {
        accessory.services.first(where: { $0.type == HAPUUID.canonical(type) })
    }

    private func decodedTLV(_ value: HAPJSONValue?) -> Data? {
        guard case .string(let base64)? = value else { return nil }
        return Data(base64Encoded: base64)
    }

    // MARK: Catalog and UUIDs

    @Test("catalog UUIDs match the guide")
    func catalogUUIDs() {
        #expect(HAPUUID.full(HAPServiceType.hksvCameraCapabilities) == "00008010-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraGlobalOperatingMode) == "00008032-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraMotionZones) == "00008021-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraBufferManagement) == "00008000-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraMultiTierRTPStreamManagement) == "00008031-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraWebRTCStreamManagement) == "00008033-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraKeyManagement) == "00008050-0000-1000-8000-0026BB765291")
        #expect(HAPUUID.full(HAPServiceType.hksvCameraClientCertificateManagement) == "00008080-0000-1000-8000-0026BB765291")

        let expectedCharacteristics: [(String, String)] = [
            (HAPCharacteristicType.sensorUUID, "805B"),
            (HAPCharacteristicType.motionEnabled, "8087"),
            (HAPCharacteristicType.contributingSensors, "8086"),
            (HAPCharacteristicType.supportedVideoStreamTiers, "8043"),
            (HAPCharacteristicType.supportedAudioStreamTiers, "8044"),
            (HAPCharacteristicType.streamingEnabled, "8041"),
            (HAPCharacteristicType.rtpStreamingControl, "8045"),
            (HAPCharacteristicType.cameraCapabilities, "8011"),
            (HAPCharacteristicType.cameraZones, "8022"),
            (HAPCharacteristicType.cameraKey, "8051"),
            (HAPCharacteristicType.cameraKeyID, "8052"),
            (HAPCharacteristicType.bufferUploadCommand, "8013"),
            (HAPCharacteristicType.bufferActivityCommand, "8017"),
            (HAPCharacteristicType.bufferEventCommand, "8014"),
            (HAPCharacteristicType.bufferEventSequenceNumber, "8015"),
            (HAPCharacteristicType.cameraRecordingPublishingPoint, "8016"),
            (HAPCharacteristicType.webRTCSolicitOffer, "8053"),
            (HAPCharacteristicType.webRTCProvideAnswer, "8054"),
            (HAPCharacteristicType.webRTCStreamingControl, "8056"),
            (HAPCharacteristicType.webRTCNumberOfActiveSessions, "8057"),
            (HAPCharacteristicType.webRTCReoffer, "8058"),
            (HAPCharacteristicType.webRTCUpdateSession, "805C"),
            (HAPCharacteristicType.webRTCSupportedVideoStreamTiers, "8059"),
            (HAPCharacteristicType.webRTCSupportedAudioStreamTiers, "805A"),
            (HAPCharacteristicType.cameraClientCSR, "8081"),
            (HAPCharacteristicType.cameraClientCertificate, "8082"),
            (HAPCharacteristicType.cameraClientCertificateStatus, "8083"),
        ]
        for (actual, expected) in expectedCharacteristics {
            #expect(actual == expected)
            #expect(HAPUUID.full(actual) == "0000\(expected)-0000-1000-8000-0026BB765291")
        }
    }

    @Test("catalog records guide permissions, formats and admin-only access")
    func catalogMetadata() throws {
        func definition(_ type: String) throws -> HKSV2CharacteristicDefinition {
            try #require(HKSV2Catalog.characteristic(type), "missing definition for \(type)")
        }

        let solicit = try definition(HAPCharacteristicType.webRTCSolicitOffer)
        #expect(solicit.format == .tlv8)
        #expect(solicit.permissions == [.pairedRead, .pairedWrite, .writeResponse])
        #expect(solicit.toPermissionsJSON == ["pr", "pw", "wr"])

        let streaming = try definition(HAPCharacteristicType.streamingEnabled)
        #expect(streaming.format == .bool)
        #expect(streaming.permissions.jsonValues == ["pr", "pw", "ev", "tw"])
        #expect(streaming.adminOnly == [.write])

        let motionEnabled = try definition(HAPCharacteristicType.motionEnabled)
        #expect(motionEnabled.format == .bool)
        #expect(motionEnabled.permissions.jsonValues == ["pr", "pw", "ev", "tw"])
        #expect(motionEnabled.adminOnly == [.write])

        let sensorUUID = try definition(HAPCharacteristicType.sensorUUID)
        #expect(sensorUUID.format == .data)
        #expect(sensorUUID.permissions.jsonValues == ["pr"])

        let key = try definition(HAPCharacteristicType.cameraKey)
        #expect(key.format == .tlv8)
        #expect(key.permissions.jsonValues == ["pw", "tw"])
        #expect(key.adminOnly == [.write])

        let certificate = try definition(HAPCharacteristicType.cameraClientCertificate)
        #expect(certificate.permissions.jsonValues == ["pr", "pw", "tw"])
        #expect(certificate.adminOnly == [.read, .write])

        let csr = try definition(HAPCharacteristicType.cameraClientCSR)
        #expect(csr.permissions.jsonValues == ["pr", "pw", "wr"])
        #expect(csr.adminOnly == [.write])

        let publishingPoint = try definition(HAPCharacteristicType.cameraRecordingPublishingPoint)
        #expect(publishingPoint.permissions.jsonValues == ["pr", "pw"])
        #expect(publishingPoint.adminOnly == [.read, .write])

        let activity = try definition(HAPCharacteristicType.bufferActivityCommand)
        #expect(activity.permissions.jsonValues == ["pw"])
        #expect(activity.adminOnly == [.write])

        let sequence = try definition(HAPCharacteristicType.bufferEventSequenceNumber)
        #expect(sequence.format == .uint32)
        #expect(sequence.permissions.jsonValues == ["pr", "ev"])
        #expect(sequence.minValue == 0)
        #expect(sequence.maxValue == 4_294_967_295)

        let sessions = try definition(HAPCharacteristicType.webRTCNumberOfActiveSessions)
        #expect(sessions.format == .uint8)
        #expect(sessions.permissions.jsonValues == ["pr", "ev"])
        #expect(sessions.minValue == 0)
        #expect(sessions.maxValue == 255)

        let zones = try definition(HAPCharacteristicType.cameraZones)
        #expect(zones.permissions.jsonValues == ["pr", "pw"])
        #expect(zones.adminOnly == [.write])

        let keyStatus = try definition(HAPCharacteristicType.cameraClientCertificateStatus)
        #expect(keyStatus.permissions.jsonValues == ["pr", "ev"])
    }

    // MARK: Complete accessory

    @Test("complete camera accessory publishes the guide's services and characteristic shapes")
    func completeAccessoryShape() throws {
        let accessory = HKSV2CameraAccessoryBuilder.cameraAccessory(
            aid: 2,
            spec: makeBaseSpec(),
            configuration: makeConfiguration()
        )
        #expect(accessory.aid == 2)

        // Accessory Information, HKSV v2 services, and the enhanced Motion Sensor; no legacy
        // stream service, Camera Operating Mode (21A) or classic recording configuration.
        let serviceTypes = accessory.services.map(\.type)
        #expect(serviceTypes.first == HAPServiceType.accessoryInformation)
        #expect(!serviceTypes.contains(HAPServiceType.cameraRTPStreamManagement))
        #expect(!serviceTypes.contains(HAPServiceType.cameraOperatingMode))
        #expect(serviceTypes.contains(HAPServiceType.motionSensor))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraCapabilities))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraGlobalOperatingMode))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraMotionZones))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraBufferManagement))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraMultiTierRTPStreamManagement))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraWebRTCStreamManagement))
        #expect(serviceTypes.contains(HAPServiceType.cameraRecordingManagement))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraKeyManagement))
        #expect(serviceTypes.contains(HAPServiceType.hksvCameraClientCertificateManagement))
        #expect(serviceTypes.contains(HAPServiceType.dataStreamTransportManagement))

        // Every required characteristic of every HKSV v2 service exists with the catalog's format
        // and permissions, and every IID is unique.
        let catalogServices = [
            HKSV2Catalog.cameraCapabilities,
            HKSV2Catalog.cameraGlobalOperatingMode,
            HKSV2Catalog.cameraMotionZones,
            HKSV2Catalog.cameraBufferManagement,
            HKSV2Catalog.cameraMultiTierRTPStreamManagement,
            HKSV2Catalog.cameraWebRTCStreamManagement,
            HKSV2Catalog.cameraRecordingManagement,
            HKSV2Catalog.cameraKeyManagement,
            HKSV2Catalog.cameraClientCertificateManagement,
            HKSV2Catalog.dataStreamTransportManagement,
            HKSV2Catalog.motionSensor,
        ]
        for definition in catalogServices {
            let built = try #require(service(accessory, definition.type), "missing service \(definition.name)")
            let builtTypes = built.characteristics.map(\.type)
            for required in definition.requiredCharacteristics {
                #expect(builtTypes.contains(required), "\(definition.name) is missing \(required)")
                let catalogCharacteristic = try #require(HKSV2Catalog.characteristic(required))
                let builtCharacteristic = try #require(built.characteristics.first(where: { $0.type == required }))
                #expect(builtCharacteristic.format == catalogCharacteristic.format)
                #expect(builtCharacteristic.perms == catalogCharacteristic.permissions)
                #expect(builtCharacteristic.minValue == catalogCharacteristic.minValue)
                #expect(builtCharacteristic.maxValue == catalogCharacteristic.maxValue)
            }
        }

        var iids: [Int] = []
        for service in accessory.services {
            iids.append(service.iid)
            iids.append(contentsOf: service.characteristics.map(\.iid))
        }
        #expect(Set(iids).count == iids.count)
        #expect(iids.min() == 1)

        // Recording Management is the slim guide variant: Active + Recording Audio Active only.
        let recording = try #require(service(accessory, HAPServiceType.cameraRecordingManagement))
        #expect(recording.characteristics.map(\.type) == [
            HAPCharacteristicType.active,
            HAPCharacteristicType.recordingAudioActive,
        ])

        // The JSON document encodes and keeps the new canonical short UUIDs.
        let json = try accessoryDatabaseJSON(for: accessory)
        #expect(json.contains("\"type\":\"8010\""))
        #expect(json.contains("\"type\":\"8031\""))
        #expect(json.contains("\"type\":\"8033\""))
        #expect(json.contains("\"type\":\"8011\""))
    }

    @Test("static characteristic values encode the configured capabilities and tiers")
    func staticValues() throws {
        let accessory = HKSV2CameraAccessoryBuilder.cameraAccessory(
            aid: 2,
            spec: makeBaseSpec(),
            configuration: makeConfiguration()
        )

        let version = characteristic(accessory, serviceType: HAPServiceType.hksvCameraCapabilities, characteristicType: HAPCharacteristicType.version)
        #expect(version?.value == .string("17.99"))
        #expect(version?.format == .string)
        #expect(version?.perms == [.pairedRead])

        let zonesVersion = characteristic(accessory, serviceType: HAPServiceType.hksvCameraMotionZones, characteristicType: HAPCharacteristicType.version)
        #expect(zonesVersion?.value == .string("17.99"))

        let capabilitiesData = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraCapabilities, characteristicType: HAPCharacteristicType.cameraCapabilities)?.value
        ))
        let capabilities = try HKSVCameraCapabilities.decode(capabilitiesData)
        #expect(capabilities.version == 1)
        #expect(capabilities.sensors.count == 1)
        let sensor = try #require(capabilities.sensors.first)
        #expect(sensor.sensorUUID == Self.sensorUUID)
        #expect(sensor.sensorType == .primary)
        #expect(sensor.sensorIntent == .main)
        #expect(sensor.dimensions == HKSVSensorDimensions(width: 1920, height: 1080))
        #expect(sensor.videoStreamCapabilities.count == 3)
        #expect(sensor.videoStreamCapabilities.map(\.videoQuality) == [.high, .medium, .low])
        #expect(sensor.videoStreamCapabilities.map(\.peakBitRateKbps) == [1800, 800, 190])
        #expect(sensor.videoStreamCapabilities.map(\.averageBitRateKbps) == [1700, 768, 180])
        #expect(sensor.videoStreamCapabilities.map(\.width) == [1920, 1280, 640])
        #expect(sensor.videoStreamCapabilities.map(\.framesPerSecond) == [30, 30, 15])

        let videoTiersData = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement, characteristicType: HAPCharacteristicType.supportedVideoStreamTiers)?.value
        ))
        let videoTiers = try HKSVSupportedVideoStreamTiers.decode(videoTiersData)
        #expect(videoTiers.codec == .h265)
        #expect(videoTiers.payloadType == 99)
        #expect(videoTiers.tiers == HKSV2CameraConfiguration.fullHDVideoTiers)

        let audioTiersData = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement, characteristicType: HAPCharacteristicType.supportedAudioStreamTiers)?.value
        ))
        let audioTiers = try HKSVSupportedAudioStreamTiers.decode(audioTiersData)
        #expect(audioTiers.codec == .opus)
        #expect(audioTiers.payloadType == 110)
        #expect(audioTiers.tiers.count == 1)
        #expect(audioTiers.tiers[0].sampleRate == .khz48)
        #expect(audioTiers.tiers[0].packetTimeMs == 20)
        #expect(audioTiers.tiers[0].channelCount == 1)

        // WebRTC tier characteristics carry the same tier tables.
        let webRTCVideo = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraWebRTCStreamManagement, characteristicType: HAPCharacteristicType.webRTCSupportedVideoStreamTiers)?.value
        ))
        #expect(try HKSVSupportedVideoStreamTiers.decode(webRTCVideo) == videoTiers)
        let webRTCAudio = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraWebRTCStreamManagement, characteristicType: HAPCharacteristicType.webRTCSupportedAudioStreamTiers)?.value
        ))
        #expect(try HKSVSupportedAudioStreamTiers.decode(webRTCAudio) == audioTiers)

        // SRTP configuration must advertise AES_CM_128_HMAC_SHA1_80 (suite 0).
        let rtpData = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement, characteristicType: HAPCharacteristicType.supportedRTPConfiguration)?.value
        ))
        #expect(rtpData == Data([0x02, 0x01, 0x00]))

        // Sensor UUID is a 16-byte data value, base64-encoded in JSON.
        let sensorUUIDCharacteristic = try #require(characteristic(
            accessory,
            serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement,
            characteristicType: HAPCharacteristicType.sensorUUID
        ))
        #expect(sensorUUIDCharacteristic.format == .data)
        let sensorData = try #require(decodedTLV(sensorUUIDCharacteristic.value))
        #expect(sensorData == HKSVUUID.data(from: Self.sensorUUID))
        #expect(try HKSVUUID.requireUUID(sensorData, field: "sensor") == Self.sensorUUID)

        // Operating mode defaults.
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement, characteristicType: HAPCharacteristicType.streamingEnabled)?.value == .bool(true))
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement, characteristicType: HAPCharacteristicType.statusActive)?.value == .bool(true))
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraGlobalOperatingMode, characteristicType: HAPCharacteristicType.homeKitCameraActive)?.value == .int(1))
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraGlobalOperatingMode, characteristicType: HAPCharacteristicType.cameraOperatingModeIndicator)?.value == .int(1))
        #expect(characteristic(accessory, serviceType: HAPServiceType.cameraRecordingManagement, characteristicType: HAPCharacteristicType.active)?.value == .int(0))
        #expect(characteristic(accessory, serviceType: HAPServiceType.cameraRecordingManagement, characteristicType: HAPCharacteristicType.recordingAudioActive)?.value == .int(1))
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraWebRTCStreamManagement, characteristicType: HAPCharacteristicType.webRTCNumberOfActiveSessions)?.value == .int(0))

        // Motion sensor carries the enhanced optional characteristics by default.
        #expect(characteristic(accessory, serviceType: HAPServiceType.motionSensor, characteristicType: HAPCharacteristicType.motionDetected)?.value == .bool(false))
        #expect(characteristic(accessory, serviceType: HAPServiceType.motionSensor, characteristicType: HAPCharacteristicType.motionEnabled)?.value == .bool(true))
        let contributing = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.motionSensor, characteristicType: HAPCharacteristicType.contributingSensors)?.value
        ))
        #expect(try HKSVContributingSensors.decode(contributing) == HKSVContributingSensors())
    }

    @Test("multi-tier Status Active follows the guide's conditions")
    func statusActiveRules() {
        var configuration = makeConfiguration()
        configuration.homeKitCameraActive = false
        #expect(!configuration.multiTierStatusActive)

        configuration = makeConfiguration()
        configuration.streamingEnabled = false
        #expect(!configuration.multiTierStatusActive)

        configuration = makeConfiguration()
        configuration.manuallyDisabled = true
        #expect(!configuration.multiTierStatusActive)

        configuration = makeConfiguration()
        configuration.manuallyDisabled = true
        configuration.includeManuallyDisabled = false
        #expect(configuration.multiTierStatusActive)
    }

    @Test("optional global operating mode characteristics are opt-in")
    func optionalGlobalCharacteristics() throws {
        let accessory = HKSV2CameraAccessoryBuilder.cameraAccessory(
            aid: 2,
            spec: makeBaseSpec(),
            configuration: makeConfiguration(includeOptionalGlobal: true)
        )
        let global = try #require(service(accessory, HAPServiceType.hksvCameraGlobalOperatingMode))
        let types = global.characteristics.map(\.type)
        #expect(types.contains(HAPCharacteristicType.homeKitCameraActive))
        #expect(types.contains(HAPCharacteristicType.streamingEnabled))
        #expect(types.contains(HAPCharacteristicType.cameraOperatingModeIndicator))
        #expect(types.contains(HAPCharacteristicType.manuallyDisabled))
        #expect(types.contains(HAPCharacteristicType.nightVision))
        #expect(types.contains(HAPCharacteristicType.thirdPartyCameraActive))
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraGlobalOperatingMode, characteristicType: HAPCharacteristicType.nightVision)?.format == .bool)
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraGlobalOperatingMode, characteristicType: HAPCharacteristicType.thirdPartyCameraActive)?.perms == [.pairedRead, .notify])

        // Without the opt-in, optional Night Vision / Third Party Camera Active are absent.
        let plain = HKSV2CameraAccessoryBuilder.cameraAccessory(aid: 2, spec: makeBaseSpec(), configuration: makeConfiguration())
        let plainGlobal = try #require(service(plain, HAPServiceType.hksvCameraGlobalOperatingMode))
        #expect(!plainGlobal.characteristics.map(\.type).contains(HAPCharacteristicType.nightVision))
        #expect(!plainGlobal.characteristics.map(\.type).contains(HAPCharacteristicType.thirdPartyCameraActive))
    }

    // MARK: Append / upgrade

    @Test("appending replaces classic operating/recording services and preserves the rest")
    func appendUpgradesClassicAccessory() throws {
        let base = HAPCameraAccessoryBuilder.cameraAccessory(
            aid: 2,
            spec: makeBaseSpec(mode: .hksv2),
            runtime: .hksv2
        )
        let oldHighestIID = base.services.flatMap { [$0.iid] + $0.characteristics.map(\.iid) }.max() ?? 0
        let upgraded = HKSV2CameraAccessoryBuilder.appendHKSV2Services(to: base, configuration: makeConfiguration())

        // Preserved: Accessory Information, legacy RTP stream management, Motion Sensor (replaced below).
        #expect(service(upgraded, HAPServiceType.accessoryInformation) == service(base, HAPServiceType.accessoryInformation))
        #expect(service(upgraded, HAPServiceType.cameraRTPStreamManagement) == service(base, HAPServiceType.cameraRTPStreamManagement))
        // Replaced: classic Camera Operating Mode is gone; one slim Recording Management remains.
        #expect(service(upgraded, HAPServiceType.cameraOperatingMode) == nil)
        let recordingServices = upgraded.services.filter { $0.type == HAPServiceType.cameraRecordingManagement }
        #expect(recordingServices.count == 1)
        #expect(recordingServices.first?.characteristics.map(\.type) == [
            HAPCharacteristicType.active,
            HAPCharacteristicType.recordingAudioActive,
        ])
        let dataStreamServices = upgraded.services.filter { $0.type == HAPServiceType.dataStreamTransportManagement }
        #expect(dataStreamServices.count == 1)
        let motionServices = upgraded.services.filter { $0.type == HAPServiceType.motionSensor }
        #expect(motionServices.count == 1)
        #expect(motionServices.first?.characteristics.map(\.type).contains(HAPCharacteristicType.motionEnabled) == true)
        // All HKSV v2 services were added.
        for type in [
            HAPServiceType.hksvCameraCapabilities,
            HAPServiceType.hksvCameraGlobalOperatingMode,
            HAPServiceType.hksvCameraMotionZones,
            HAPServiceType.hksvCameraBufferManagement,
            HAPServiceType.hksvCameraMultiTierRTPStreamManagement,
            HAPServiceType.hksvCameraWebRTCStreamManagement,
            HAPServiceType.hksvCameraKeyManagement,
            HAPServiceType.hksvCameraClientCertificateManagement,
        ] {
            #expect(service(upgraded, type) != nil)
        }

        // New IIDs continue after every pre-existing IID; no IID is shared.
        let preservedIIDs = upgraded.services
            .filter { $0.type == HAPServiceType.accessoryInformation || $0.type == HAPServiceType.cameraRTPStreamManagement }
            .flatMap { [$0.iid] + $0.characteristics.map(\.iid) }
        #expect(preservedIIDs.allSatisfy { $0 <= oldHighestIID })
        let allIIDs = upgraded.services.flatMap { [$0.iid] + $0.characteristics.map(\.iid) }
        #expect(Set(allIIDs).count == allIIDs.count)
        let newIIDs = allIIDs.filter { $0 > oldHighestIID }
        #expect(newIIDs.count == allIIDs.count - preservedIIDs.count)

        // Appending again is idempotent in shape and never reuses the replaced IIDs.
        let appendedAgain = HKSV2CameraAccessoryBuilder.appendHKSV2Services(to: upgraded, configuration: makeConfiguration())
        let firstTypes = upgraded.services.map(\.type).sorted()
        let secondTypes = appendedAgain.services.map(\.type).sorted()
        #expect(firstTypes == secondTypes)
        let secondIIDs = appendedAgain.services.flatMap { [$0.iid] + $0.characteristics.map(\.iid) }
        #expect(Set(secondIIDs).count == secondIIDs.count)
        #expect(secondIIDs.min() == 1)
        let firstHighest = allIIDs.max() ?? 0
        let preservedFromUpgraded = appendedAgain.services
            .filter { $0.type == HAPServiceType.accessoryInformation || $0.type == HAPServiceType.cameraRTPStreamManagement }
            .flatMap { [$0.iid] + $0.characteristics.map(\.iid) }
        #expect(preservedFromUpgraded.allSatisfy { $0 <= oldHighestIID })
        let newAfterSecond = appendedAgain.services
            .filter { !( $0.type == HAPServiceType.accessoryInformation || $0.type == HAPServiceType.cameraRTPStreamManagement) }
            .flatMap { [$0.iid] + $0.characteristics.map(\.iid) }
        #expect(newAfterSecond.allSatisfy { $0 > firstHighest })
    }

    @Test("legacy-only accessory gains HKSV v2 services without losing its RTP service")
    func appendToLegacyAccessory() throws {
        let base = HAPCameraAccessoryBuilder.cameraAccessory(
            aid: 2,
            spec: makeBaseSpec(mode: .legacyRTP),
            runtime: .legacyRTP
        )
        #expect(service(base, HAPServiceType.cameraRecordingManagement) == nil)
        let upgraded = HKSV2CameraAccessoryBuilder.appendHKSV2Services(to: base, configuration: makeConfiguration())
        #expect(service(upgraded, HAPServiceType.cameraRTPStreamManagement) == service(base, HAPServiceType.cameraRTPStreamManagement))
        #expect(service(upgraded, HAPServiceType.cameraRecordingManagement) != nil)
        #expect(service(upgraded, HAPServiceType.dataStreamTransportManagement) != nil)
        let allIIDs = upgraded.services.flatMap { [$0.iid] + $0.characteristics.map(\.iid) }
        #expect(Set(allIIDs).count == allIIDs.count)
    }

    // MARK: Database and legacy RTP ordering

    @Test("complete bridge database numbers cameras from aid 2 and orders new stream services first")
    func bridgeDatabase() throws {
        let identity = makeTestIdentity()
        let spec = HAPCameraAccessorySpec(id: "cam-1", name: "Front Door", mode: .hksv2)
        let database = HKSV2CameraAccessoryBuilder.bridgeDatabase(
            identity: identity,
            cameras: [
                HKSV2CameraAccessorySpec(base: spec, configuration: makeConfiguration(includeLegacy: true)),
                HKSV2CameraAccessorySpec(
                    base: HAPCameraAccessorySpec(id: "cam-2", name: "Back Yard", mode: .hksv2),
                    configuration: HKSV2CameraConfiguration(sensorUUID: UUID(), exposeMotionSensor: false)
                ),
            ]
        )
        #expect(database.accessories.count == 3)
        #expect(database.accessory(aid: 1)?.services.contains(where: { $0.type == HAPServiceType.protocolInformation }) == true)
        let first = try #require(database.accessory(aid: 2))
        let second = try #require(database.accessory(aid: 3))

        // With both stream services published, the multi-tier service must carry the lower IID.
        let multiTier = try #require(service(first, HAPServiceType.hksvCameraMultiTierRTPStreamManagement))
        let legacyRTP = try #require(service(first, HAPServiceType.cameraRTPStreamManagement))
        #expect(multiTier.iid < legacyRTP.iid)
        let webRTC = try #require(service(first, HAPServiceType.hksvCameraWebRTCStreamManagement))
        #expect(webRTC.iid < legacyRTP.iid)
        // The tier tables match the legacy RTP stream profile.
        #expect(legacyRTP.characteristics.map(\.type).contains(HAPCharacteristicType.supportedVideoStreamConfiguration))

        // Motion sensor can be disabled per camera.
        #expect(service(first, HAPServiceType.motionSensor) != nil)
        #expect(service(second, HAPServiceType.motionSensor) == nil)
        #expect(service(second, HAPServiceType.cameraRTPStreamManagement) == nil)
        #expect(service(second, HAPServiceType.hksvCameraCapabilities) != nil)

        // JSON serializes for the full database.
        let data = try database.accessoriesJSONData()
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((root["accessories"] as? [[String: Any]])?.count == 3)
    }

    @Test("custom tiers and zones flow into the built TLV values")
    func customConfiguration() throws {
        let zones = HKSVCameraZones(method: .inverted, polygons: [
            HKSVZonePolygon(identifier: UUID(uuidString: "11111111-2222-4333-8444-555555555555")!, vertices: [
                HKSVZoneVertex(x: 10, y: 20),
                HKSVZoneVertex(x: 300, y: 20),
                HKSVZoneVertex(x: 300, y: 400),
            ]),
        ])
        let tiers = [
            HKSVVideoStreamTier(identifier: 7, quality: .highest, targetAverageBitrateKbps: 4500, width: 3840, height: 2160, frameRate: 30),
            HKSVVideoStreamTier(identifier: 8, quality: .low, targetAverageBitrateKbps: 180, width: 640, height: 360, frameRate: 15),
        ]
        let configuration = HKSV2CameraConfiguration(
            sensorUUID: Self.sensorUUID,
            videoTiers: tiers,
            includeCameraMotionZones: true,
            cameraZonesActive: false,
            cameraZones: zones,
            includeDataStreamTransportManagement: false,
            includeLegacyRTPStreamManagement: false,
            exposeMotionSensor: false
        )
        #expect(configuration.videoCapabilities.count == 2)
        #expect(configuration.videoCapabilities[0].peakBitRateKbps == 4950)

        let accessory = HKSV2CameraAccessoryBuilder.cameraAccessory(aid: 2, spec: makeBaseSpec(), configuration: configuration)
        #expect(service(accessory, HAPServiceType.dataStreamTransportManagement) == nil)
        #expect(service(accessory, HAPServiceType.motionSensor) == nil)

        let zonesValue = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraMotionZones, characteristicType: HAPCharacteristicType.cameraZones)?.value
        ))
        #expect(try HKSVCameraZones.decode(zonesValue) == zones)
        #expect(characteristic(accessory, serviceType: HAPServiceType.hksvCameraMotionZones, characteristicType: HAPCharacteristicType.active)?.value == .int(0))

        let videoValue = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraMultiTierRTPStreamManagement, characteristicType: HAPCharacteristicType.supportedVideoStreamTiers)?.value
        ))
        let decodedTiers = try HKSVSupportedVideoStreamTiers.decode(videoValue)
        #expect(decodedTiers.tiers == tiers)

        let capabilitiesValue = try #require(decodedTLV(
            characteristic(accessory, serviceType: HAPServiceType.hksvCameraCapabilities, characteristicType: HAPCharacteristicType.cameraCapabilities)?.value
        ))
        let capabilities = try HKSVCameraCapabilities.decode(capabilitiesValue)
        #expect(capabilities.sensors[0].videoStreamCapabilities.map(\.videoQuality) == [.highest, .low])
    }

    @Test("motion sensor name and optional characteristics are included only when configured")
    func motionSensorOptions() throws {
        var configuration = makeConfiguration(includeOptionalMotion: false)
        configuration.motionSensorName = "Doorbell Motion"
        let accessory = HKSV2CameraAccessoryBuilder.cameraAccessory(aid: 2, spec: makeBaseSpec(), configuration: configuration)
        let motion = try #require(service(accessory, HAPServiceType.motionSensor))
        #expect(motion.characteristics.map(\.type) == [HAPCharacteristicType.motionDetected, HAPCharacteristicType.name])
        #expect(motion.characteristics[1].value == .string("Doorbell Motion"))
    }

    private func accessoryDatabaseJSON(for accessory: HAPAccessory) throws -> String {
        let data = try HAPAccessoryDatabase(accessories: [accessory]).accessoriesJSONData()
        return String(decoding: data, as: UTF8.self)
    }
}

private extension HKSV2CharacteristicDefinition {
    var toPermissionsJSON: [String] { permissions.jsonValues }
}
