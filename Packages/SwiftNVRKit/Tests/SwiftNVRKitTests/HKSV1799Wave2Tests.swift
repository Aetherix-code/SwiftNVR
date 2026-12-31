import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Helpers

private func h1799Time(_ seconds: Double) -> CMTime {
    CMTime(value: Int64((seconds * 90_000).rounded()), timescale: 90_000)
}

private let h1799SPS = Data([0x67, 0x42, 0x00, 0x1F])
private let h1799PPS = Data([0x68, 0xCE, 0x3C, 0x80])
private let h1799IDR = Data([0x65, 0xAA, 0xBB])
private let h1799Slice = Data([0x41, 0xCC, 0xDD])

private func h1799Keyframe(at seconds: Double) -> EncodedVideoFrame {
    EncodedVideoFrame(nalUnits: [h1799SPS, h1799PPS, h1799IDR], timestamp: h1799Time(seconds), isKeyframe: true)
}

private func h1799Delta(at seconds: Double) -> EncodedVideoFrame {
    EncodedVideoFrame(nalUnits: [h1799Slice], timestamp: h1799Time(seconds), isKeyframe: false)
}

/// Feeds 3.1 s at 10 fps, keyframe every second, so the ring holds a clip.
private func h1799Feed(_ handler: HKSV1799RecordingHandler) async {
    for tenth in 0...31 {
        let seconds = Double(tenth) / 10.0
        if tenth % 10 == 0 {
            await handler.feedVideo(h1799Keyframe(at: seconds))
        } else {
            await handler.feedVideo(h1799Delta(at: seconds))
        }
    }
}

private func h1799Characteristic(type: String) -> HAPCharacteristic {
    HAPCharacteristic(iid: 1, type: type, perms: [.pairedRead, .pairedWrite, .notify], format: .tlv8)
}

/// The TLV8 payload of a successful write-response outcome, if any.
private func h1799ResponseData(_ outcome: HKSV1799WriteOutcome) -> Data? {
    guard outcome.result.status == .success, case .tlv8(let data)? = outcome.result.value else { return nil }
    return data
}

private func h1799Char(_ accessory: HAPAccessory, serviceType: String, characteristicType: String) -> HAPCharacteristic? {
    accessory.services.first(where: { $0.type == serviceType })?
        .characteristics.first(where: { $0.type == characteristicType })
}

private func h1799CharTypes(_ accessory: HAPAccessory, serviceType: String) -> [String] {
    accessory.services.first(where: { $0.type == serviceType })?.characteristics.map(\.type) ?? []
}

// MARK: - Profile

@Suite("HKSV 17.99 camera profile")
struct HKSV1799ProfileTests {
    private func spec1799(id: String = "cam-1799", resolution: String = "1920×1080", streamCount: Int = 1, isDoorbell: Bool = false) -> HAPCameraAccessorySpec {
        HAPCameraAccessorySpec(
            id: id, name: "Porch", streaming: .live(resolution: resolution),
            streamCount: streamCount, isDoorbell: isDoorbell, hksvVersion: .new17_99, codec: "H.264"
        )
    }


    @Test("17.99 accessory advertises services in the specified order")
    func serviceOrder() throws {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        // Multi-tier/WebRTC come first (HAP-python layout): the hub takes the
        // first stream service for live view, so H.265 tiers must precede the
        // classic H.264 slots, which stay for client visibility.
        #expect(accessory.services.map(\.type) == ["3E", "8031", "8033", "110", "112", "8032", "8010", "85", "8021", "8000", "8050", "8080"])
    }

    @Test("17.99 accessory advertises multi-tier RTP and WebRTC")
    func webRTCAdvertised() {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799(streamCount: 8, isDoorbell: true))
        let types = accessory.services.map(\.type)
        #expect(types.contains("8031")) // Camera Multi-Tier RTP Stream Management
        #expect(types.contains("8032")) // Camera Global Operating Mode (required by the guide)
        #expect(types.contains("8033")) // Camera WebRTC Stream Management
        // Extra RTP slots and the doorbell pair still appear.
        #expect(types.filter { $0 == "110" }.count == 8)
        #expect(types.last == "121")
    }

    @Test("multi-tier and WebRTC services are linked to each other")
    func streamServicesLinked() {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        let multiTier = try! #require(accessory.services.first(where: { $0.type == "8031" }))
        let webRTC = try! #require(accessory.services.first(where: { $0.type == "8033" }))
        #expect(multiTier.linkedServices == [webRTC.iid])
        #expect(webRTC.linkedServices == [multiTier.iid])
    }

    @Test("WebRTC service carries solicit-offer, answer, control, reoffer, update and tier characteristics")
    func webRTCCharacteristics() {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        #expect(h1799CharTypes(accessory, serviceType: "8033") == [
            "8053", "8054", "8056", "8057", "8058", "805C", "8059", "805A", "8041", "805B",
        ])
        #expect(h1799Char(accessory, serviceType: "8033", characteristicType: "8053")?.perms.contains(.writeResponse) == true)
        #expect(h1799Char(accessory, serviceType: "8033", characteristicType: "8057")?.perms.contains(.notify) == true)
    }

    @Test("17.99 buffer, key and certificate characteristics carry spec perms")
    func writeResponsePerms() throws {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        #expect(h1799Char(accessory, serviceType: "8000", characteristicType: "8013")?.perms == [.pairedRead, .pairedWrite, .writeResponse])
        #expect(h1799Char(accessory, serviceType: "8000", characteristicType: "8014")?.perms == [.pairedRead, .pairedWrite, .writeResponse])
        #expect(h1799Char(accessory, serviceType: "8000", characteristicType: "8015")?.perms == [.pairedRead, .notify])
        #expect(h1799Char(accessory, serviceType: "8000", characteristicType: "8015")?.format == .uint32)
        #expect(h1799Char(accessory, serviceType: "8000", characteristicType: "8016")?.perms == [.pairedRead, .pairedWrite])
        #expect(h1799Char(accessory, serviceType: "8000", characteristicType: "8017")?.perms == [.pairedWrite])
        #expect(h1799Char(accessory, serviceType: "8050", characteristicType: "8051")?.perms == [.pairedWrite, .timedWrite])
        #expect(h1799Char(accessory, serviceType: "8050", characteristicType: "8052")?.perms == [.pairedRead, .notify])
        #expect(h1799Char(accessory, serviceType: "8080", characteristicType: "8081")?.perms == [.pairedRead, .pairedWrite, .writeResponse])
        #expect(h1799Char(accessory, serviceType: "8080", characteristicType: "8082")?.perms == [.pairedRead, .pairedWrite, .timedWrite])
        #expect(h1799Char(accessory, serviceType: "8080", characteristicType: "8083")?.perms == [.pairedRead, .notify])
    }

    @Test("17.99 admin-only toggles, no classic recording management, zones carry Version")
    func adminOnlyToggles() throws {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        #expect(h1799Char(accessory, serviceType: "8032", characteristicType: "21B")?.perms
                  == [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify])
        #expect(h1799Char(accessory, serviceType: "8032", characteristicType: "8041")?.perms
                  == [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify])
        #expect(h1799Char(accessory, serviceType: "85", characteristicType: "8087")?.perms
                  == [.pairedRead, .pairedWrite, .additionalAuthorization, .timedWrite, .notify])
        #expect(h1799Char(accessory, serviceType: "85", characteristicType: "22")?.perms == [.pairedRead, .notify])
        // 17.99 recording uses Camera Buffer Management (8000); classic
        // recording management (204) is not advertised.
        #expect(!accessory.services.contains { $0.type == "204" })
        #expect(h1799CharTypes(accessory, serviceType: "8021") == ["37", "B0", "8022"])
        #expect(h1799Char(accessory, serviceType: "8021", characteristicType: "37")?.value == .string(HKSV1799Identifiers.versionString))
        #expect(h1799CharTypes(accessory, serviceType: "8010") == ["8011", "37"])
        #expect(h1799Char(accessory, serviceType: "8010", characteristicType: "37")?.value == .string(HKSV1799Identifiers.versionString))
    }

    @Test("17.99 multi-tier, contributing-sensors and zones perms match the HAP spec")
    func specPerms() {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        #expect(h1799Char(accessory, serviceType: "8031", characteristicType: "8043")?.perms == [.pairedRead, .notify])
        #expect(h1799Char(accessory, serviceType: "8031", characteristicType: "8044")?.perms == [.pairedRead, .notify])
        #expect(h1799Char(accessory, serviceType: "8031", characteristicType: "118")?.perms == [.pairedRead, .pairedWrite])
        #expect(h1799Char(accessory, serviceType: "85", characteristicType: "8086")?.perms == [.pairedRead, .notify])
        #expect(h1799Char(accessory, serviceType: "8021", characteristicType: "8022")?.perms == [.pairedRead, .pairedWrite])
    }

    @Test("17.99 capabilities decode to one primary sensor with derived tiers")
    func capabilities() throws {
        let spec = spec1799(id: "cap-cam", resolution: "1920×1080")
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec)
        let characteristic = try #require(h1799Char(accessory, serviceType: "8010", characteristicType: "8011"))
        guard case .string(let base64)? = characteristic.value, let data = Data(base64Encoded: base64) else {
            Issue.record("capabilities characteristic has no base64 TLV8 value"); return
        }
        let capabilities = try HKSV1799CameraCapabilities(tlv: data)
        #expect(capabilities.sensors.count == 1)
        let sensor = try #require(capabilities.sensors.first)
        #expect(sensor.sensorUUID == HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "cap-cam"))
        #expect(sensor.sensorType == .primary)
        #expect(sensor.dimensions.width == 1920 && sensor.dimensions.height == 1080)
        #expect(sensor.videoStreams.map(\.quality) == [.high, .medium, .low])
        #expect(sensor.videoStreams.map { ($0.width, $0.height) }.map { "\($0.0)×\($0.1)" } == ["1920×1080", "1280×720", "640×360"])
        #expect(sensor.videoStreams.map(\.frameRate) == [30, 30, 15])
    }

    @Test("17.99 contributing sensors advertise the deterministic sensor UUID")
    func contributingSensors() throws {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799(id: "sensor-cam"))
        let characteristic = try #require(h1799Char(accessory, serviceType: "85", characteristicType: "8086"))
        guard case .string(let base64)? = characteristic.value, let data = Data(base64Encoded: base64) else {
            Issue.record("contributing sensors has no base64 TLV8 value"); return
        }
        // Encode-only type: parse the type-1 list entries by hand and compare raw UUID bytes.
        let outer = try TLV8(data: data)
        let entries = try #require(outer.items.filter { $0.type == 0x01 }.map(\.value))
        #expect(entries.count == 1)
        let entry = try TLV8(data: entries[0])
        #expect(entry.value(ofType: 0x01) == HAPUUIDBytes.data(from: HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "sensor-cam")))
    }

    @Test("17.99 zones start empty at version 2")
    func zonesStartEmpty() throws {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(aid: 2, spec: spec1799())
        let characteristic = try #require(h1799Char(accessory, serviceType: "8021", characteristicType: "8022"))
        guard case .string(let base64)? = characteristic.value, let data = Data(base64Encoded: base64) else {
            Issue.record("zones characteristic has no base64 TLV8 value"); return
        }
        let zones = try HKSV1799CameraZones(tlv: data)
        #expect(zones.version == 2)
        #expect(zones.zones.isEmpty)
    }

    @Test("video tiers derive from native resolution")
    func videoTiers() {
        let tiers1080 = HAPCameraAccessoryBuilder.hksv1799VideoTiers(from: .live(resolution: "1920×1080"))
        #expect(tiers1080.map(\.quality) == [.high, .medium, .low])
        #expect(tiers1080.map { "\($0.width)×\($0.height)" } == ["1920×1080", "1280×720", "640×360"])
        #expect(tiers1080.map(\.frameRate) == [30, 30, 15])
        #expect(tiers1080.map(\.averageBitrateKbps) == [1700, 768, 180])
        #expect(tiers1080.map(\.peakBitrateKbps) == [1800, 800, 190])
        let tiers4K = HAPCameraAccessoryBuilder.hksv1799VideoTiers(from: .live(resolution: "3840×2160"))
        #expect(tiers4K.map(\.quality) == [.high, .medium, .low])
        #expect(tiers4K.map { "\($0.width)×\($0.height)" } == ["3840×2160", "1920×1080", "640×360"])
        #expect(tiers4K.first?.averageBitrateKbps == 4500)
        let tiers360 = HAPCameraAccessoryBuilder.hksv1799VideoTiers(from: .live(resolution: "640×360"))
        #expect(tiers360.map(\.quality) == [.high])
    }

    @Test("sensor UUID is deterministic per camera")
    func deterministicSensorUUID() {
        #expect(HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "a") == HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "a"))
        #expect(HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "a") != HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "b"))
    }

    @Test("classic accessory is unchanged by the 17.99 branch")
    func classicUnchanged() {
        let accessory = HAPCameraAccessoryBuilder.cameraAccessory(
            aid: 2, spec: HAPCameraAccessorySpec(id: "classic-cam", name: "Porch", streamCount: 1)
        )
        let types = accessory.services.map(\.type)
        #expect(!types.contains("8010"))
        #expect(!types.contains("8000"))
        #expect(!types.contains("8050"))
        #expect(!types.contains("8080"))
        #expect(types.contains("204"))
        // Classic recording management carries the full HDS characteristic set.
        #expect(h1799CharTypes(accessory, serviceType: "204").count > 2)
    }

    @Test("bridge database builds classic and 17.99 cameras side by side")
    func mixedBridge() {
        let database = HAPCameraAccessoryBuilder.bridgeDatabase(
            identity: makeTestIdentity(),
            cameras: [
                HAPCameraAccessorySpec(id: "classic-cam", name: "Classic"),
                HAPCameraAccessorySpec(id: "new-cam", name: "New", hksvVersion: .new17_99),
            ]
        )
        #expect(database.accessories.map(\.aid) == [1, 2, 3])
        #expect(database.accessories[1].services.contains { $0.type == "8010" } == false)
        #expect(database.accessories[2].services.contains { $0.type == "8010" } == true)
    }
}

// MARK: - Handler

@Suite("HKSV 17.99 recording handler")
struct HKSV1799RecordingHandlerTests {
    private func makeHandler() -> (HKSV1799RecordingHandler, InMemoryHKSVIngestCredentialsStore) {
        let store = InMemoryHKSVIngestCredentialsStore()
        let handler = HKSV1799RecordingHandler(
            cameraID: "handler-cam",
            credentials: store,
            sensorUUID: HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "handler-cam"),
            videoWidth: 1920, videoHeight: 1080
        )
        return (handler, store)
    }

    private func writeActive(_ handler: HKSV1799RecordingHandler, active: Bool) async {
        let outcome = await handler.handleWrite(
            serviceType: "204", characteristic: h1799Characteristic(type: "B0"),
            value: .uint(active ? 1 : 0), responseRequested: false
        )
        #expect(outcome.result.status == .success)
    }

    @Test("buffer upload is rejected while recording is inactive")
    func uploadGuard() async throws {
        let (handler, _) = makeHandler()
        await h1799Feed(handler)
        let outcome = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8013"),
            value: .tlv8(HKSV1799BufferUploadCommand(sessionID: 42, command: .start, start: 0).encoded),
            responseRequested: true
        )
        #expect(outcome.result.status == .insufficientAuthorization)

        await writeActive(handler, active: true)
        let started = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8013"),
            value: .tlv8(HKSV1799BufferUploadCommand(sessionID: 42, command: .start, start: 0).encoded),
            responseRequested: true
        )
        #expect(started.result.status == .success)
        let responseData = try #require(h1799ResponseData(started))
        #expect(try HKSV1799BufferUploadResponse(tlv: responseData).clipID == 42)

        let stopped = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8013"),
            value: .tlv8(HKSV1799BufferUploadCommand(sessionID: 42, command: .stop).encoded),
            responseRequested: true
        )
        #expect(stopped.result.status == .success)
    }

    @Test("buffer events query, acknowledge and sequence monotonically")
    func eventQueryAndAcknowledge() async throws {
        let (handler, _) = makeHandler()
        await h1799Feed(handler)
        _ = await handler.setMotion(active: true)
        _ = await handler.setMotion(active: false)
        let queried = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8014"),
            value: .tlv8(HKSV1799BufferEventCommand(command: .query, sequenceNumber: 0, limit: 10).encoded),
            responseRequested: true
        )
        #expect(queried.result.status == .success)
        let data = try #require(h1799ResponseData(queried))
        let events = try HKSV1799BufferEventResponse(tlv: data).events
        #expect(events.map(\.sequenceNumber) == [1, 2])
        #expect(events.map(\.type) == [.motion, .motion])
        #expect(events[0].motion?.active == true)

        _ = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8014"),
            value: .tlv8(HKSV1799BufferEventCommand(command: .acknowledge, sequenceNumber: 2, limit: 10).encoded),
            responseRequested: true
        )
        let afterAck = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8014"),
            value: .tlv8(HKSV1799BufferEventCommand(command: .query, sequenceNumber: 0, limit: 10).encoded),
            responseRequested: true
        )
        let ackData = try #require(h1799ResponseData(afterAck))
        #expect(try HKSV1799BufferEventResponse(tlv: ackData).events.isEmpty)
        // Sequence numbers keep advancing after acknowledgement.
        let sequence = await handler.handleRead(serviceType: "8000", characteristic: h1799Characteristic(type: "8015"))
        #expect(sequence == .success(.uint(2)))
    }

    @Test("publishing point writes persist and read back")
    func publishingPointRoundTrip() async throws {
        let (handler, store) = makeHandler()
        let point = HKSV1799CameraRecordingPublishingPoint(
            url: "http://127.0.0.1:9000/publish/",
            serverCACertificates: [HKSV1799ServerCACertificate(certificate: Data([0x30, 0x03, 0x02, 0x01, 0x05]))]
        )
        let written = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8016"),
            value: .tlv8(point.encoded), responseRequested: false
        )
        #expect(written.result.status == .success)
        let record = try #require(try await store.load(cameraID: "handler-cam"))
        #expect(record.publishingPointURL == "http://127.0.0.1:9000/publish/")
        #expect(record.publishingPointServerCACertificates == [Data([0x30, 0x03, 0x02, 0x01, 0x05])])

        let read = await handler.handleRead(serviceType: "8000", characteristic: h1799Characteristic(type: "8016"))
        guard case .success(.tlv8(let data)) = read else {
            Issue.record("expected a TLV8 read"); return
        }
        let decoded = try HKSV1799CameraRecordingPublishingPoint(tlv: data)
        #expect(decoded.url == point.url)
        #expect(decoded.serverCACertificates.map(\.certificate) == point.serverCACertificates.map(\.certificate))
    }

    @Test("key install updates the current key ID")
    func keyInstall() async throws {
        let (handler, store) = makeHandler()
        let written = await handler.handleWrite(
            serviceType: "8050", characteristic: h1799Characteristic(type: "8051"),
            value: .tlv8(HKSV1799CameraKey(key: Data(repeating: 0xAB, count: 16), keyNumber: 42).encoded),
            responseRequested: true
        )
        #expect(written.result.status == .success)
        #expect(written.notifications.contains {
            $0.serviceType == "8050" && $0.characteristicType == "8052"
        })
        let record = try #require(try await store.load(cameraID: "handler-cam"))
        #expect(record.currentKeyID == 42)
        #expect(record.keys[42] == Data(repeating: 0xAB, count: 16))

        let read = await handler.handleRead(serviceType: "8050", characteristic: h1799Characteristic(type: "8052"))
        guard case .success(.tlv8(let data)) = read else {
            Issue.record("expected a TLV8 read"); return
        }
        #expect(try HKSV1799CameraKeyID(tlv: data).keyID == 42)
    }

    @Test("CSR request returns a CSR and nonce signature from a generated key")
    func csrResponse() async throws {
        let (handler, store) = makeHandler()
        let nonce = Data(repeating: 0x07, count: 32)
        let outcome = await handler.handleWrite(
            serviceType: "8080", characteristic: h1799Characteristic(type: "8081"),
            value: .tlv8(HKSV1799CameraClientCSRRequest(nonce: nonce).encoded),
            responseRequested: true
        )
        #expect(outcome.result.status == .success)
        let data = try #require(h1799ResponseData(outcome))
        let response = try HKSV1799CameraClientCSRResponse(tlv: data)
        #expect(!response.csr.isEmpty)
        #expect(!response.nonceSignature.isEmpty)
        // Credentials were provisioned on first use.
        #expect(try await store.load(cameraID: "handler-cam") != nil)
    }

    @Test("client certificate install clears the needs-update status")
    func certificateInstall() async throws {
        let (handler, store) = makeHandler()
        let before = await handler.handleRead(serviceType: "8080", characteristic: h1799Characteristic(type: "8083"))
        guard case .success(.tlv8(let beforeData)) = before else {
            Issue.record("expected a TLV8 read"); return
        }
        #expect(try HKSV1799CameraClientCertificateStatus(tlv: beforeData).needsUpdate == true)

        let written = await handler.handleWrite(
            serviceType: "8080", characteristic: h1799Characteristic(type: "8082"),
            value: .tlv8(HKSV1799CameraClientCertificate(clientCertificate: Data([0x30, 0x01]), ca: Data([0x30, 0x02])).encoded),
            responseRequested: true
        )
        #expect(written.result.status == .success)
        let record = try #require(try await store.load(cameraID: "handler-cam"))
        #expect(record.clientCertificateDER == Data([0x30, 0x01]))
        #expect(record.caDER == Data([0x30, 0x02]))
        #expect(record.needsUpdate == false)

        let after = await handler.handleRead(serviceType: "8080", characteristic: h1799Characteristic(type: "8083"))
        guard case .success(.tlv8(let afterData)) = after else {
            Issue.record("expected a TLV8 read"); return
        }
        #expect(try HKSV1799CameraClientCertificateStatus(tlv: afterData).needsUpdate == false)
    }

    @Test("motion, streaming and camera-active toggles round-trip")
    func toggles() async throws {
        let (handler, _) = makeHandler()
        _ = await handler.handleWrite(serviceType: "85", characteristic: h1799Characteristic(type: "8087"), value: .bool(false), responseRequested: false)
        #expect(await handler.handleRead(serviceType: "85", characteristic: h1799Characteristic(type: "8087")) == .success(.bool(false)))

        _ = await handler.handleWrite(serviceType: "21A", characteristic: h1799Characteristic(type: "21B"), value: .uint(0), responseRequested: false)
        #expect(await handler.handleRead(serviceType: "21A", characteristic: h1799Characteristic(type: "21B")) == .success(.uint(0)))
        #expect(await handler.handleRead(serviceType: "85", characteristic: h1799Characteristic(type: "22")) == .success(.bool(false)))

        _ = await handler.handleWrite(serviceType: "8033", characteristic: h1799Characteristic(type: "8041"), value: .bool(false), responseRequested: false)
        #expect(await handler.handleRead(serviceType: "8033", characteristic: h1799Characteristic(type: "8041")) == .success(.bool(false)))

        // Motion state feeds the MotionDetected read.
        _ = await handler.setMotion(active: true)
        #expect(await handler.handleRead(serviceType: "85", characteristic: h1799Characteristic(type: "22")) == .success(.bool(true)))
    }

    @Test("zones write and read back")
    func zonesRoundTrip() async throws {
        let (handler, _) = makeHandler()
        let zones = HKSV1799CameraZones(zones: [
            HKSV1799CameraZone(polygons: [
                HKSV1799ZonePolygon(vertices: [
                    HKSV1799ZoneVertex(x: 0, y: 0), HKSV1799ZoneVertex(x: 100, y: 0),
                    HKSV1799ZoneVertex(x: 100, y: 100), HKSV1799ZoneVertex(x: 0, y: 100),
                ]),
            ]),
        ])
        let written = await handler.handleWrite(
            serviceType: "8021", characteristic: h1799Characteristic(type: "8022"),
            value: .tlv8(zones.encoded), responseRequested: false
        )
        #expect(written.result.status == .success)
        let read = await handler.handleRead(serviceType: "8021", characteristic: h1799Characteristic(type: "8022"))
        guard case .success(.tlv8(let data)) = read else {
            Issue.record("expected a TLV8 read"); return
        }
        #expect(try HKSV1799CameraZones(tlv: data) == zones)
    }

    @Test("https publishing without a client certificate records CMAF error 3")
    func httpsWithoutCertificate() async throws {
        let (handler, _) = makeHandler()
        _ = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8016"),
            value: .tlv8(HKSV1799CameraRecordingPublishingPoint(url: "https://ingest.example.com/publish/").encoded),
            responseRequested: false
        )
        await writeActive(handler, active: true)
        await h1799Feed(handler)
        let started = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8013"),
            value: .tlv8(HKSV1799BufferUploadCommand(sessionID: 7, command: .start, start: 0).encoded),
            responseRequested: true
        )
        #expect(started.result.status == .success)
        let queried = await handler.handleWrite(
            serviceType: "8000", characteristic: h1799Characteristic(type: "8014"),
            value: .tlv8(HKSV1799BufferEventCommand(command: .query, sequenceNumber: 0, limit: 10).encoded),
            responseRequested: true
        )
        let data = try #require(h1799ResponseData(queried))
        let events = try HKSV1799BufferEventResponse(tlv: data).events
        let error = try #require(events.first(where: { $0.type == HKSV1799BufferEventType.cmafError }))
        #expect(error.error?.cmafError.rawValue == 3)
    }
}

// MARK: - SQLite credentials store

@Suite("SQLite HKSV ingest credentials store")
struct SQLiteHKSVIngestCredentialsStoreTests {
    @Test("round-trips a credential record through the database")
    func roundTrip() async throws {
        let db = try AppDatabase(inMemory: true)
        let store = SQLiteHKSVIngestCredentialsStore(database: db)
        let keyMaterial = try HKSVIngestKeyMaterial.generate()
        var record = HKSVIngestCredentialRecord(keyMaterial: keyMaterial)
        record.publishingPointURL = "https://ingest.example.com/publish"
        record.publishingPointServerCACertificates = [Data([0x30, 0x03, 0x02, 0x01, 0x05])]
        record.keys = [42: Data(repeating: 0xAB, count: 16)]
        record.currentKeyID = 42
        record.clientCertificateDER = Data([0x30, 0x01])
        record.caDER = Data([0x30, 0x02])

        try await store.save(cameraID: "cam-1", record: record)
        let loaded = try #require(try await store.load(cameraID: "cam-1"))
        #expect(loaded == record)

        try await store.delete(cameraID: "cam-1")
        #expect(try await store.load(cameraID: "cam-1") == nil)
    }

    @Test("camera hksvVersion persists through the database")
    func cameraHKSVVersionPersists() throws {
        let db = try AppDatabase(inMemory: true)
        let camera = Camera(id: "cam-1", name: "Porch", model: "Cam", host: "192.168.1.10", codec: "H.264", rtspURL: "rtsp://example.com/stream", hksvVersion: .new17_99)
        try db.saveCamera(camera)
        #expect(try db.fetchCameras().first?.hksvVersion == .new17_99)
        try db.saveCamera(Camera(id: "cam-2", name: "Garden", model: "Cam", host: "192.168.1.11", codec: "H.264", rtspURL: "rtsp://example.com/stream2"))
        #expect(try db.fetchCameras().last?.hksvVersion == .classic)
    }

    @Test("hub NTP timestamps map onto the buffer monotonic clock")
    func hubTimeToBufferTimeMapsNTP() {
        let latest = CMTime(seconds: 100, preferredTimescale: 90_000)
        let ntpNow = UInt64(Date().timeIntervalSince1970 + 2_208_988_800)
        let mapped = HKSV1799RecordingHandler.hubTimeToBufferTime(ntpNow - 5, latest: latest)
        #expect(mapped != nil)
        // 1.25 s tolerance: the test truncates wall-clock NTP to whole seconds.
        #expect(abs(CMTimeGetSeconds(mapped!) - 95) < 1.25)
        // Small values pass through as monotonic seconds; no anchor => nil.
        #expect(CMTimeGetSeconds(HKSV1799RecordingHandler.hubTimeToBufferTime(42, latest: latest)!) == 42)
        #expect(HKSV1799RecordingHandler.hubTimeToBufferTime(ntpNow, latest: nil) == nil)
    }
}

