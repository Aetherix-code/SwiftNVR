import Foundation
import Testing
@testable import SwiftNVRKit

/// In-memory delegate used by the loopback tests.
actor TestBridgeDelegate: HAPAccessoryDelegate {
    private var database: HAPAccessoryDatabase
    private var writtenValues: [String: HAPCharacteristicValue] = [:]
    private var writes: [HAPCharacteristicWriteRequest] = []
    private var identifies = 0
    private var customRequests: [(request: HAPHTTPRequest, context: HAPRequestContext)] = []
    private var customResponder: (@Sendable (HAPHTTPRequest, HAPRequestContext) -> HAPHTTPResponse?)?

    init(database: HAPAccessoryDatabase) {
        self.database = database
    }

    func setDatabase(_ database: HAPAccessoryDatabase) {
        self.database = database
    }

    func writeRequests() -> [HAPCharacteristicWriteRequest] { writes }
    func identifyCount() -> Int { identifies }
    func recordedCustomRequests() -> [(request: HAPHTTPRequest, context: HAPRequestContext)] { customRequests }

    func setCustomResponder(_ responder: @escaping @Sendable (HAPHTTPRequest, HAPRequestContext) -> HAPHTTPResponse?) {
        customResponder = responder
    }

    func accessoryDatabase() async -> HAPAccessoryDatabase {
        database
    }

    func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult {
        let key = "\(request.aid).\(request.iid)"
        if let value = writtenValues[key] {
            return .success(value)
        }
        if let json = request.characteristic.value, let value = Self.typedValue(from: json, format: request.characteristic.format) {
            return .success(value)
        }
        return .failure(.unableToCommunicate)
    }

    func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        writes.append(request)
        if let value = request.value {
            writtenValues["\(request.aid).\(request.iid)"] = value
        }
        // Simulate a write-response characteristic (SetupDataStreamTransport, type 131).
        if request.characteristic.type == HAPCharacteristicType.setupDataStreamTransport, request.responseRequested {
            return .success(.tlv8(Data([0x01, 0x02, 0x42, 0x07])))
        }
        return .success()
    }

    func identifyPrimaryAccessory() async {
        identifies += 1
    }

    func handleCustomRequest(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> HAPHTTPResponse? {
        customRequests.append((request, context))
        return customResponder?(request, context)
    }

    private static func typedValue(from json: HAPJSONValue, format: HAPCharacteristicFormat) -> HAPCharacteristicValue? {
        switch format {
        case .bool: return json.boolValue.map { .bool($0) }
        case .uint8, .uint16, .uint32, .uint64: return json.intValue.flatMap { $0 >= 0 ? .uint(UInt64($0)) : nil }
        case .int: return json.intValue.flatMap { Int32(exactly: $0) }.map { .int($0) }
        case .float: return json.doubleValue.map { .float($0) }
        case .string: return json.stringValue.map { .string($0) }
        case .tlv8: return json.stringValue.flatMap { Data(base64Encoded: $0) }.map { .tlv8($0) }
        case .data: return json.stringValue.flatMap { Data(base64Encoded: $0) }.map { .data($0) }
        }
    }
}

/// Accessory database with stable IIDs used by the loopback assertions:
/// - 1.2 Identify (write-only), 1.3 Name, 1.4 Manufacturer, 1.5 Model, 1.6 Serial, 1.7 Firmware
/// - 1.9 Protocol Version
/// - 1.11 Active (uint8 0...1, read/write/notify), 1.12 SetupEndpoints (tlv8 read/write)
/// - 1.13 CameraOperatingModeIndicator (uint8, read/write/notify/timed write)
/// - 1.14 StatusActive (bool read/notify), 1.15 Name (write-only string, maxLen 10)
func makeLoopbackDatabase(identity: HAPBridgeIdentity) -> HAPAccessoryDatabase {
    let info = HAPService(
        iid: 1,
        type: HAPServiceType.accessoryInformation,
        characteristics: [
            HAPCharacteristic(iid: 2, type: HAPCharacteristicType.identify, perms: [.pairedWrite], format: .bool),
            HAPCharacteristic(iid: 3, type: HAPCharacteristicType.name, perms: [.pairedRead], format: .string, value: .string("Bridge Name")),
            HAPCharacteristic(iid: 4, type: HAPCharacteristicType.manufacturer, perms: [.pairedRead], format: .string, value: .string("SwiftNVR")),
            HAPCharacteristic(iid: 5, type: HAPCharacteristicType.model, perms: [.pairedRead], format: .string, value: .string("SwiftNVR")),
            HAPCharacteristic(iid: 6, type: HAPCharacteristicType.serialNumber, perms: [.pairedRead], format: .string, value: .string(identity.deviceID)),
            HAPCharacteristic(iid: 7, type: HAPCharacteristicType.firmwareRevision, perms: [.pairedRead], format: .string, value: .string("1.0.0")),
        ]
    )
    let protocolInfo = HAPService(
        iid: 8,
        type: HAPServiceType.protocolInformation,
        characteristics: [
            HAPCharacteristic(iid: 9, type: HAPCharacteristicType.version, perms: [.pairedRead], format: .string, value: .string("1.1.0")),
        ]
    )
    let camera = HAPService(
        iid: 10,
        type: HAPServiceType.cameraRTPStreamManagement,
        characteristics: [
            HAPCharacteristic(iid: 11, type: HAPCharacteristicType.active, perms: [.pairedRead, .pairedWrite, .notify], format: .uint8, value: .int(0), minValue: 0, maxValue: 1, minStep: 1),
            HAPCharacteristic(iid: 12, type: HAPCharacteristicType.setupEndpoints, perms: [.pairedRead, .pairedWrite], format: .tlv8),
            HAPCharacteristic(iid: 13, type: HAPCharacteristicType.cameraOperatingModeIndicator, perms: [.pairedRead, .pairedWrite, .notify, .timedWrite], format: .uint8, value: .int(0), minValue: 0, maxValue: 1),
            HAPCharacteristic(iid: 14, type: HAPCharacteristicType.statusActive, perms: [.pairedRead, .notify], format: .bool, value: .bool(false)),
            HAPCharacteristic(iid: 15, type: HAPCharacteristicType.name, perms: [.pairedWrite], format: .string, maxLen: 10),
            HAPCharacteristic(iid: 16, type: HAPCharacteristicType.setupDataStreamTransport, perms: [.pairedRead, .pairedWrite, .writeResponse], format: .tlv8),
        ]
    )
    return HAPAccessoryDatabase(accessories: [HAPAccessory(aid: 1, services: [info, protocolInfo, camera])])
}

@Suite("HAP server loopback", .serialized)
struct HAPServerLoopbackTests {
    private func characteristics(_ message: TestHTTPMessage) -> [[String: Any]] {
        (message.json["characteristics"] as? [[String: Any]]) ?? []
    }

    @Test("unsecured routes, Pair Setup, Pair Verify, encrypted characteristics, events and /pairings over TCP")
    func fullLoopbackSession() async throws {
        let identity = makeTestIdentity(name: "Loopback Bridge", setupCode: "518-08-582")
        let store = HAPInMemoryPairingStore(identity: identity)
        let delegate = TestBridgeDelegate(database: makeLoopbackDatabase(identity: identity))
        let server = HAPServer(store: store, configuration: HAPServerConfiguration(port: 0), delegate: delegate)
        try await server.start()
        defer { Task { await server.stop() } }

        var status = await server.currentStatus()
        #expect(status.isRunning)
        let port = try #require(status.port)
        #expect(status.deviceID == identity.deviceID)
        #expect(status.setupURI == identity.setupPayload)
        #expect(status.setupCode == "518-08-582")
        #expect(status.setupID == "7OSX")
        #expect(status.setupHash == "XIonQA==")
        #expect(!status.isPaired)

        let client = try TestHAPClient(port: port)
        defer { client.close() }

        // MARK: Unsecured connection behavior

        let noAuthAccessories = try client.request("GET", "/accessories")
        #expect(noAuthAccessories.status == 470)
        #expect(noAuthAccessories.contentType == "application/hap+json")
        #expect(noAuthAccessories.body == Data("{\"status\":-70411}".utf8))

        let noAuthCharacteristics = try client.request("GET", "/characteristics?id=1.3")
        #expect(noAuthCharacteristics.status == 470)
        #expect(noAuthCharacteristics.body == Data("{\"status\":-70411}".utf8))

        let noAuthWrite = try client.request("PUT", "/characteristics", body: Data("{\"characteristics\":[]}".utf8))
        #expect(noAuthWrite.status == 470)
        #expect(noAuthWrite.body == Data("{\"status\":-70411}".utf8))

        let noAuthPairings = try client.request("POST", "/pairings", body: Data())
        #expect(noAuthPairings.status == 470)
        #expect(noAuthPairings.body.isEmpty)

        let noAuthUnknown = try client.request("GET", "/resource")
        #expect(noAuthUnknown.status == 470)
        #expect(noAuthUnknown.body.isEmpty)

        #expect(try client.request("GET", "/pair-setup").status == 405)
        #expect(try client.request("GET", "/pair-verify").status == 405)
        #expect(try client.request("GET", "/identify").status == 405)
        #expect(try client.request("POST", "/accessories", body: Data()).status == 470)
        #expect(try client.request("POST", "/configured", body: Data()).status == 470)

        // Malformed Pair Setup TLV -> 400 Bad Request.
        #expect(try client.request("POST", "/pair-setup", body: Data([0x06, 0x05, 0x01])).status == 400)

        // POST /identify while unpaired succeeds and reaches the delegate.
        let identify = try client.request("POST", "/identify", body: Data())
        #expect(identify.status == 204)
        #expect(identify.body.isEmpty)
        #expect(await delegate.identifyCount() == 1)

        // MARK: Pair Setup M1-M6 over HTTP

        var setupController = TestControllerPairSetup(setupCode: "518-08-582", pairingIdentifier: "loopback-controller")
        let (m2Message, m2) = try client.postTLV("/pair-setup", setupController.makeM1())
        #expect(m2Message.status == 200)
        #expect(m2Message.contentType == "application/pairing+tlv8")
        #expect(m2.byte(ofType: HAPTLVType.state) == 2)
        #expect(m2.byte(ofType: HAPTLVType.error) == nil)

        let setupM3 = try setupController.handleM2(m2Message.body)
        let (m4Message, m4) = try client.postTLV("/pair-setup", setupM3)
        #expect(m4Message.status == 200)
        #expect(m4.byte(ofType: HAPTLVType.state) == 4)
        #expect(m4.byte(ofType: HAPTLVType.error) == nil)

        let setupM5 = try setupController.handleM4(m4Message.body)
        let (m6Message, m6) = try client.postTLV("/pair-setup", setupM5)
        #expect(m6Message.status == 200)
        #expect(m6.byte(ofType: HAPTLVType.state) == 6)
        #expect(m6.byte(ofType: HAPTLVType.error) == nil)

        let accessoryCredentials = try setupController.handleM6(m6Message.body)
        #expect(accessoryCredentials.identifier == identity.deviceID)
        #expect(accessoryCredentials.ltpk == identity.longTermPublicKey)

        status = await server.currentStatus()
        #expect(status.isPaired)
        #expect(status.pairingCount == 1)
        #expect(await server.listPairings().map(\.identifier) == ["loopback-controller"])
        #expect(try await store.pairing(withIdentifier: "loopback-controller")?.permissions == .admin)

        // Pair Setup is unavailable once paired; POST /identify now needs a paired controller.
        var secondSetup = TestControllerPairSetup(setupCode: "518-08-582", pairingIdentifier: "other-controller")
        let (_, m2Again) = try client.postTLV("/pair-setup", secondSetup.makeM1())
        #expect(m2Again.byte(ofType: HAPTLVType.state) == 2)
        #expect(m2Again.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.unavailable.rawValue)
        let identifyWhilePaired = try client.request("POST", "/identify", body: Data())
        #expect(identifyWhilePaired.status == 400)
        #expect(identifyWhilePaired.body == Data("{\"status\":-70401}".utf8))

        // MARK: Pair Verify M1-M4, then encrypted framing on the same connection

        let keys = try pairVerifyOverHTTP(
            client: client,
            identity: identity,
            pairingIdentifier: "loopback-controller",
            seed: setupController.ltskSeed
        )
        #expect(keys.pairingIdentifier == "loopback-controller")

        // Pair Setup / Pair Verify are rejected on an already secured connection.
        #expect(try client.request("POST", "/pair-setup", body: setupController.makeM1()).status == 400)
        #expect(try client.request("POST", "/pair-verify", body: Data()).status == 400)

        // GET /accessories
        let accessories = try client.request("GET", "/accessories")
        #expect(accessories.status == 200)
        #expect(accessories.contentType == "application/hap+json")
        let accessoryList = try #require(accessories.json["accessories"] as? [[String: Any]])
        #expect(accessoryList.count == 1)
        #expect(accessoryList[0]["aid"] as? Int == 1)
        #expect((accessoryList[0]["services"] as? [[String: Any]])?.count == 3)

        // GET /characteristics with a partial failure -> 207 and status on every entry.
        let partialRead = try client.request("GET", "/characteristics?id=1.3,1.999,1.11")
        #expect(partialRead.status == 207)
        let partial = characteristics(partialRead)
        #expect(partial.count == 3)
        #expect(partial[0]["aid"] as? Int == 1)
        #expect(partial[0]["iid"] as? Int == 3)
        #expect(partial[0]["value"] as? String == "Bridge Name")
        #expect(partial[1]["iid"] as? Int == 999)
        #expect(partial[1]["status"] as? Int == HAPStatus.resourceDoesNotExist.rawValue)
        #expect(partial[1]["value"] == nil)
        #expect(partial[2]["iid"] as? Int == 11)
        #expect(partial[2]["value"] as? Int == 0)
        #expect(partial[2]["status"] as? Int == 0)

        // Successful read with every query flag; no "status" key when all reads succeed.
        let detailed = try client.request("GET", "/characteristics?id=1.3,1.11,1.15&meta=1&perms=1&type=1&ev=1")
        #expect(detailed.status == 207) // 1.15 is write-only
        let detailedChars = characteristics(detailed)
        #expect(detailedChars.count == 3)
        #expect(detailedChars[0]["iid"] as? Int == 3)
        #expect(detailedChars[0]["status"] as? Int == 0)
        #expect(detailedChars[0]["value"] as? String == "Bridge Name")
        #expect(detailedChars[0]["type"] as? String == "23")
        #expect(detailedChars[0]["perms"] as? [String] == ["pr"])
        #expect(detailedChars[0]["format"] as? String == "string")
        #expect(detailedChars[0]["ev"] as? Bool == false)
        #expect(detailedChars[1]["iid"] as? Int == 11)
        #expect(detailedChars[1]["value"] as? Int == 0)
        #expect(detailedChars[1]["type"] as? String == "B0")
        #expect(detailedChars[1]["perms"] as? [String] == ["pr", "pw", "ev"])
        #expect(detailedChars[1]["format"] as? String == "uint8")
        #expect(detailedChars[1]["minValue"] as? Int == 0)
        #expect(detailedChars[1]["maxValue"] as? Int == 1)
        #expect(detailedChars[1]["minStep"] as? Int == 1)
        #expect(detailedChars[2]["iid"] as? Int == 15)
        #expect(detailedChars[2]["status"] as? Int == HAPStatus.writeOnly.rawValue)
        #expect(detailedChars[2]["perms"] as? [String] == ["pw"])
        #expect(detailedChars[2]["maxLen"] as? Int == 10)

        let singleRead = try client.request("GET", "/characteristics?id=1.3,1.14&type=1&ev=1")
        #expect(singleRead.status == 200)
        let singleChars = characteristics(singleRead)
        #expect(singleChars.allSatisfy { $0["status"] == nil })
        #expect(singleChars[1]["value"] as? Bool == false)
        #expect(singleChars[1]["format"] == nil) // meta was not requested

        // Invalid GET queries.
        #expect(try client.request("GET", "/characteristics").status == 400)
        #expect(try client.request("GET", "/characteristics?id=abc").status == 400)
        #expect(try client.request("GET", "/characteristics?id=1.3,1").status == 400)
        #expect(try client.request("GET", "/characteristics?id=").status == 204)

        // MARK: PUT /characteristics

        let writeOK = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":11,\"value\":1}]}".utf8),
            headers: ["Content-Type": "application/hap+json"]
        )
        #expect(writeOK.status == 204)
        #expect(writeOK.body.isEmpty)
        #expect(await delegate.writeRequests().count == 1)
        #expect(await delegate.writeRequests().first?.value == .uint(1))
        #expect(await delegate.writeRequests().first?.isTimedWrite == false)
        let readBack = try client.request("GET", "/characteristics?id=1.11")
        #expect(characteristics(readBack).first?["value"] as? Int == 1)

        // Mixed success / read-only / invalid value / missing characteristic -> 207 Multi-Status.
        let mixed = try client.request(
            "PUT", "/characteristics",
            body: Data("""
                {"characteristics":[
                  {"aid":1,"iid":11,"value":0},
                  {"aid":1,"iid":3,"value":"nope"},
                  {"aid":1,"iid":11,"value":5},
                  {"aid":1,"iid":999,"value":true}
                ]}
                """.utf8)
        )
        #expect(mixed.status == 207)
        #expect(mixed.contentType == "application/hap+json")
        let mixedChars = characteristics(mixed)
        #expect(mixedChars.map { $0["status"] as? Int } == [0, HAPStatus.readOnly.rawValue, HAPStatus.invalidValueInRequest.rawValue, HAPStatus.resourceDoesNotExist.rawValue])
        #expect(mixedChars.allSatisfy { $0["value"] == nil })
        #expect(await delegate.writeRequests().count == 2)

        // Write to a write-only string characteristic and validation of maxLen.
        let writeOnly = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":15,\"value\":\"hello\"}]}".utf8)
        )
        #expect(writeOnly.status == 204)
        let writeTooLong = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":15,\"value\":\"0123456789abc\"}]}".utf8)
        )
        #expect(writeTooLong.status == 207)
        #expect(characteristics(writeTooLong).first?["status"] as? Int == HAPStatus.invalidValueInRequest.rawValue)

        // TLV8 writes accept Base64 data.
        let tlvPayload = Data([0x01, 0x02, 0xAA, 0xBB, 0x05, 0x01, 0x00])
        let tlvWrite = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":12,\"value\":\"\(tlvPayload.base64EncodedString())\"}]}".utf8)
        )
        #expect(tlvWrite.status == 204)
        #expect(await delegate.writeRequests().last?.value == .tlv8(tlvPayload))
        let tlvRead = try client.request("GET", "/characteristics?id=1.12")
        #expect(characteristics(tlvRead).first?["value"] as? String == tlvPayload.base64EncodedString())

        // Write-response characteristic (SetupDataStreamTransport): with "r": true the delegate's
        // value comes back in a 207 body; without "r" the write is a plain 204.
        let writeResponse = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":16,\"value\":\"AQIA\",\"r\":true}]}".utf8)
        )
        #expect(writeResponse.status == 207)
        let writeResponseChars = characteristics(writeResponse)
        #expect(writeResponseChars.count == 1)
        #expect(writeResponseChars[0]["status"] as? Int == 0)
        #expect(writeResponseChars[0]["value"] as? String == Data([0x01, 0x02, 0x42, 0x07]).base64EncodedString())
        #expect(await delegate.writeRequests().last?.responseRequested == true)
        let noWriteResponse = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":16,\"value\":\"AQIA\"}]}".utf8)
        )
        #expect(noWriteResponse.status == 204)
        #expect(await delegate.writeRequests().last?.responseRequested == false)

        // Malformed write bodies -> 400 with HAP status -70410.
        let badJSON = try client.request("PUT", "/characteristics", body: Data("{not json".utf8))
        #expect(badJSON.status == 400)
        #expect(badJSON.body == Data("{\"status\":-70410}".utf8))
        let emptyList = try client.request("PUT", "/characteristics", body: Data("{\"characteristics\":[]}".utf8))
        #expect(emptyList.status == 400)
        let noValueOrEv = try client.request("PUT", "/characteristics", body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":11}]}".utf8))
        #expect(noValueOrEv.status == 400)

        // MARK: Event subscriptions and EVENT/1.0 notifications

        let subscribe = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":11,\"ev\":true}]}".utf8)
        )
        #expect(subscribe.status == 204)
        let evRead = try client.request("GET", "/characteristics?id=1.11,1.14&ev=1")
        let evChars = characteristics(evRead)
        #expect(evChars[0]["ev"] as? Bool == true)
        #expect(evChars[1]["ev"] as? Bool == false)

        let subscribeUnsupported = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":3,\"ev\":true}]}".utf8)
        )
        #expect(subscribeUnsupported.status == 207)
        #expect(characteristics(subscribeUnsupported).first?["status"] as? Int == HAPStatus.notificationNotSupported.rawValue)

        await server.notify(aid: 1, iid: 14, value: .bool(true)) // not subscribed: no event
        await server.notify(aid: 1, iid: 11, value: .uint(1))
        let event = try client.readMessage()
        #expect(event.isEvent)
        #expect(event.status == 200)
        #expect(event.contentType == "application/hap+json")
        let eventChars = characteristics(event)
        #expect(eventChars.count == 1)
        #expect(eventChars[0]["aid"] as? Int == 1)
        #expect(eventChars[0]["iid"] as? Int == 11)
        #expect(eventChars[0]["value"] as? Int == 1)

        // Unsubscribing stops notifications.
        let unsubscribe = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":11,\"ev\":false}]}".utf8)
        )
        #expect(unsubscribe.status == 204)

        // MARK: Timed writes (PUT /prepare)

        let unprepared = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":13,\"value\":1}]}".utf8)
        )
        #expect(unprepared.status == 207)
        #expect(characteristics(unprepared).first?["status"] as? Int == HAPStatus.invalidValueInRequest.rawValue)

        let badPrepare = try client.request("PUT", "/prepare", body: Data("{\"ttl\":0,\"pid\":7}".utf8))
        #expect(badPrepare.status == 400)
        #expect(badPrepare.body == Data("{\"status\":-70410}".utf8))
        let prepare = try client.request("PUT", "/prepare", body: Data("{\"ttl\":10000,\"pid\":4242}".utf8))
        #expect(prepare.status == 200)
        #expect(prepare.body == Data("{\"status\":0}".utf8))
        // Wrong pid is rejected.
        let wrongPID = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":13,\"value\":1,\"pid\":1}]}".utf8)
        )
        #expect(characteristics(wrongPID).first?["status"] as? Int == HAPStatus.invalidValueInRequest.rawValue)
        let timedWrite = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":13,\"value\":1,\"pid\":4242}]}".utf8)
        )
        #expect(timedWrite.status == 204)
        #expect(await delegate.writeRequests().last?.isTimedWrite == true)
        // The timed write transaction is consumed by the write.
        let reusedPID = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":13,\"value\":0,\"pid\":4242}]}".utf8)
        )
        #expect(characteristics(reusedPID).first?["status"] as? Int == HAPStatus.invalidValueInRequest.rawValue)

        // Apple controllers send `pid` at the top level of the write body (not inside each
        // characteristic) and use the full unsigned 64-bit range.
        let largePID: UInt64 = 15_128_095_967_579_587_449
        let largePrepare = try client.request("PUT", "/prepare", body: Data("{\"ttl\":5000,\"pid\":\(largePID)}".utf8))
        #expect(largePrepare.status == 200)
        let topLevelTimedWrite = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":13,\"value\":1}],\"pid\":\(largePID)}".utf8)
        )
        #expect(topLevelTimedWrite.status == 204)
        #expect(await delegate.writeRequests().last?.isTimedWrite == true)
        let consumedTopLevelPID = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":13,\"value\":0}],\"pid\":\(largePID)}".utf8)
        )
        #expect(characteristics(consumedTopLevelPID).first?["status"] as? Int == HAPStatus.invalidValueInRequest.rawValue)

        // Apple controllers send JSON booleans for 0/1-valued uint8 characteristics.
        let boolUintWrite = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":11,\"value\":true}]}".utf8)
        )
        #expect(boolUintWrite.status == 204)
        #expect(await delegate.writeRequests().last?.iid == 11)
        #expect(await delegate.writeRequests().last?.value == .uint(1))

        // MARK: /pairings, custom hooks and connection revocation

        func pairingsTLV(method: HAPPairingMethod, identifier: String? = nil, publicKey: Data? = nil, permissions: UInt8? = nil) -> Data {
            var tlv = TLV8([
                TLV8.Item(type: HAPTLVType.state, value: Data([1])),
                TLV8.Item(type: HAPTLVType.method, value: Data([method.rawValue])),
            ])
            if let identifier { tlv.append(HAPTLVType.identifier, Data(identifier.utf8)) }
            if let publicKey { tlv.append(HAPTLVType.publicKey, publicKey) }
            if let permissions { tlv.append(HAPTLVType.permissions, Data([permissions])) }
            return tlv.encoded
        }

        let (_, listed) = try client.postTLV("/pairings", pairingsTLV(method: .listPairings))
        #expect(listed.byte(ofType: HAPTLVType.state) == 2)
        #expect(listed.byte(ofType: HAPTLVType.error) == nil)
        #expect(listed.values(ofType: HAPTLVType.identifier).map { String(decoding: $0, as: UTF8.self) } == ["loopback-controller"])

        // Add a second, non-admin controller.
        let userSeed = HAPCrypto.randomBytes(32)
        let userLTPK = HAPCrypto.ed25519PublicKey(forSeed: userSeed)!
        let (_, added) = try client.postTLV("/pairings", pairingsTLV(method: .addPairing, identifier: "second-controller", publicKey: userLTPK, permissions: 0))
        #expect(added.byte(ofType: HAPTLVType.state) == 2)
        #expect(added.byte(ofType: HAPTLVType.error) == nil)

        // Same identifier with a different public key -> Error.Unknown.
        let (_, mismatch) = try client.postTLV("/pairings", pairingsTLV(method: .addPairing, identifier: "second-controller", publicKey: Data(repeating: 9, count: 32), permissions: 1))
        #expect(mismatch.byte(ofType: HAPTLVType.state) == 2)
        #expect(mismatch.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.unknown.rawValue)

        // Second controller: Pair Verify succeeds, regular reads work, /pairings is denied.
        let secondClient = try TestHAPClient(port: port)
        defer { secondClient.close() }
        _ = try pairVerifyOverHTTP(client: secondClient, identity: identity, pairingIdentifier: "second-controller", seed: userSeed)
        let secondAccessories = try secondClient.request("GET", "/accessories")
        #expect(secondAccessories.status == 200)
        let (_, deniedList) = try secondClient.postTLV("/pairings", pairingsTLV(method: .listPairings))
        #expect(deniedList.byte(ofType: HAPTLVType.state) == 2)
        #expect(deniedList.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        let (_, deniedAdd) = try secondClient.postTLV("/pairings", pairingsTLV(method: .addPairing, identifier: "third", publicKey: Data(repeating: 7, count: 32), permissions: 1))
        #expect(deniedAdd.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        let (_, deniedRemove) = try secondClient.postTLV("/pairings", pairingsTLV(method: .removePairing, identifier: "loopback-controller"))
        #expect(deniedRemove.byte(ofType: HAPTLVType.error) == HAPPairingErrorCode.authentication.rawValue)
        #expect(try await store.listPairings().count == 2)

        // Custom hook receives unmatched paths on encrypted connections with the request context.
        await delegate.setCustomResponder { request, context in
            guard request.path == "/resource" else { return nil }
            return HAPHTTPResponse(
                status: 200,
                headers: ["Content-Length": "2"],
                body: Data("{}".utf8)
            )
        }
        let custom = try secondClient.request("GET", "/resource?camera=1&kind=snapshot")
        #expect(custom.status == 200)
        #expect(custom.body == Data("{}".utf8))
        let recorded = await delegate.recordedCustomRequests()
        #expect(recorded.last?.request.path == "/resource")
        #expect(recorded.last?.request.query == "camera=1&kind=snapshot")
        #expect(recorded.last?.context.pairingIdentifier == "second-controller")
        #expect(recorded.last?.context.isAdmin == false)
        #expect(recorded.last?.context.isEncrypted == true)
        // Unmatched path without a responder -> 404; wrong method on a built-in path -> 405.
        #expect(try secondClient.request("GET", "/not-a-real-route").status == 404)
        #expect(try client.request("DELETE", "/accessories").status == 405)
        #expect(try client.request("GET", "/pairings").status == 405)
        #expect(try client.request("POST", "/configured", body: Data()).status == 204)
        #expect(try client.request("DELETE", "/characteristics").status == 405)
        #expect(try client.request("POST", "/prepare", body: Data()).status == 405)

        // A subscribed admin receives events; the unsubscribed second client does not.
        let resubscribe = try client.request(
            "PUT", "/characteristics",
            body: Data("{\"characteristics\":[{\"aid\":1,\"iid\":11,\"ev\":true}]}".utf8)
        )
        #expect(resubscribe.status == 204)
        await server.notify(aid: 1, iid: 11, value: .uint(0))
        let secondEvent = try client.readMessage()
        #expect(secondEvent.isEvent)
        #expect(characteristics(secondEvent).first?["value"] as? Int == 0)
        let secondStillWorks = try secondClient.request("GET", "/characteristics?id=1.11")
        #expect(secondStillWorks.status == 200)

        // Admin removes the second controller: its connection is closed by the server.
        let (_, removed) = try client.postTLV("/pairings", pairingsTLV(method: .removePairing, identifier: "second-controller"))
        #expect(removed.byte(ofType: HAPTLVType.state) == 2)
        #expect(removed.byte(ofType: HAPTLVType.error) == nil)
        #expect(try await store.listPairings().map(\.identifier) == ["loopback-controller"])
        #expect(throws: TestClientError.self) {
            _ = try secondClient.request("GET", "/accessories")
        }

        // Removing a nonexistent pairing still succeeds.
        let (_, removedMissing) = try client.postTLV("/pairings", pairingsTLV(method: .removePairing, identifier: "ghost"))
        #expect(removedMissing.byte(ofType: HAPTLVType.state) == 2)
        #expect(removedMissing.byte(ofType: HAPTLVType.error) == nil)

        // Admin removes itself: the response arrives, then the connection is closed and the bridge
        // becomes unpaired.
        let (removeSelfMessage, removeSelf) = try client.postTLV("/pairings", pairingsTLV(method: .removePairing, identifier: "loopback-controller"))
        #expect(removeSelfMessage.status == 200)
        #expect(removeSelf.byte(ofType: HAPTLVType.state) == 2)
        #expect(removeSelf.byte(ofType: HAPTLVType.error) == nil)
        #expect(throws: TestClientError.self) {
            _ = try client.request("GET", "/accessories")
        }
        status = await server.currentStatus()
        #expect(!status.isPaired)
        #expect(status.pairingCount == 0)
        #expect(try await store.listPairings().isEmpty)

        // With no pairings left, POST /identify works again on a fresh plaintext connection.
        let freshClient = try TestHAPClient(port: port)
        defer { freshClient.close() }
        #expect(try freshClient.request("POST", "/identify", body: Data()).status == 204)
        #expect(await delegate.identifyCount() == 2)
    }

    @Test("malformed HTTP requests receive 400 and the connection is closed")
    func malformedHTTP() async throws {
        let identity = makeTestIdentity()
        let store = HAPInMemoryPairingStore(identity: identity)
        let server = HAPServer(store: store, configuration: HAPServerConfiguration(port: 0), delegate: TestBridgeDelegate(database: makeLoopbackDatabase(identity: identity)))
        try await server.start()
        defer { Task { await server.stop() } }
        let port = try #require(await server.currentStatus().port)

        let client = try TestHAPClient(port: port)
        defer { client.close() }
        try client.sendRaw(Data("NOT-HTTP\r\n\r\n".utf8))
        let response = try client.readMessage()
        #expect(response.status == 400)
        #expect(throws: TestClientError.self) {
            _ = try client.readMessage()
        }
    }

    @Test("tampered encrypted frames close the connection")
    func tamperedFrameClosesConnection() async throws {
        let identity = makeTestIdentity()
        let controllerSeed = HAPCrypto.randomBytes(32)
        let controllerLTPK = HAPCrypto.ed25519PublicKey(forSeed: controllerSeed)!
        let store = HAPInMemoryPairingStore(identity: identity, pairings: [
            HAPPairing(identifier: "controller-1", publicKey: controllerLTPK, permissions: .admin),
        ])
        let server = HAPServer(store: store, configuration: HAPServerConfiguration(port: 0), delegate: TestBridgeDelegate(database: makeLoopbackDatabase(identity: identity)))
        try await server.start()
        defer { Task { await server.stop() } }
        let port = try #require(await server.currentStatus().port)

        let client = try TestHAPClient(port: port)
        defer { client.close() }
        _ = try pairVerifyOverHTTP(client: client, identity: identity, pairingIdentifier: "controller-1", seed: controllerSeed)
        #expect(try client.request("GET", "/accessories").status == 200)

        // Send a frame with a corrupted tag: the server must close the connection.
        let request = Data("GET /accessories HTTP/1.1\r\nHost: x\r\n\r\n".utf8)
        var wrongKeyCipher = try HAPSessionCipher(
            readKey: Data(repeating: 0, count: 32),
            writeKey: Data(repeating: 0, count: 32)
        )
        var tampered = try wrongKeyCipher.encryptMessage(request)
        tampered[tampered.count - 1] ^= 0xFF
        // The frame above uses the wrong key entirely, so authentication fails regardless; this
        // checks that the server terminates the connection instead of answering.
        try client.sendRaw(tampered)
        #expect(throws: TestClientError.self) {
            _ = try client.readMessage()
        }
    }
}
