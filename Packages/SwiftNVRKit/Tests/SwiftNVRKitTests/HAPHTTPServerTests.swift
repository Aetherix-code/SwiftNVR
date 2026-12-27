import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP HTTP/1.1 parser and responses")
struct HAPHTTPTests {
    private func parse(_ raw: String) -> HAPHTTPParseResult {
        var parser = HAPHTTPRequestParser()
        parser.append(Data(raw.utf8))
        return parser.next()
    }

    @Test("parses a GET request with query parameters")
    func simpleGET() {
        let raw = "GET /characteristics?id=1.2,1.3&meta=1 HTTP/1.1\r\nHost: bridge.local:51826\r\nContent-Length: 0\r\n\r\n"
        guard case .request(let request) = parse(raw) else {
            Issue.record("expected a complete request")
            return
        }
        #expect(request.method == "GET")
        #expect(request.target == "/characteristics?id=1.2,1.3&meta=1")
        #expect(request.path == "/characteristics")
        #expect(request.query == "id=1.2,1.3&meta=1")
        #expect(request.version == "HTTP/1.1")
        #expect(request.header("host") == "bridge.local:51826")
        #expect(request.header("HOST") == "bridge.local:51826")
        #expect(request.queryParameters["id"] == "1.2,1.3")
        #expect(request.queryParameters["meta"] == "1")
        #expect(request.body.isEmpty)
    }

    @Test("parses a body delivered in fragments")
    func fragmentedBody() {
        let body = Data("{\"characteristics\":[{\"aid\":1,\"iid\":2,\"value\":true}]}".utf8)
        let head = "PUT /characteristics HTTP/1.1\r\nContent-Type: application/hap+json\r\nContent-Length: \(body.count)\r\n\r\n"
        var parser = HAPHTTPRequestParser()
        parser.append(Data(head.utf8))
        #expect(parser.next() == .incomplete)
        // Deliver the body one byte at a time.
        var completed: HAPHTTPRequest?
        for byte in body {
            parser.append(Data([byte]))
            if case .request(let request) = parser.next() {
                completed = request
                break
            }
        }
        #expect(completed?.method == "PUT")
        #expect(completed?.body == body)
        #expect(completed?.header("content-type") == "application/hap+json")
        #expect(parser.next() == .incomplete)
    }

    @Test("parses multiple pipelined requests from one buffer")
    func pipelinedRequests() {
        var parser = HAPHTTPRequestParser()
        let raw = "GET /accessories HTTP/1.1\r\n\r\nPOST /identify HTTP/1.1\r\nContent-Length: 0\r\n\r\nGET /pairings HTTP/1.1\r\n\r\n"
        parser.append(Data(raw.utf8))
        var methods: [String] = []
        var paths: [String] = []
        while case .request(let request) = parser.next() {
            methods.append(request.method)
            paths.append(request.path)
        }
        #expect(methods == ["GET", "POST", "GET"])
        #expect(paths == ["/accessories", "/identify", "/pairings"])
        #expect(parser.bufferedByteCount == 0)
    }

    @Test("decodes chunked request bodies")
    func chunkedBody() {
        let raw = "POST /pairings HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\nX-Trailer: ignored\r\n\r\n"
        guard case .request(let request) = parse(raw) else {
            Issue.record("expected a complete chunked request")
            return
        }
        #expect(request.body == Data("hello world".utf8))
        #expect(request.header("transfer-encoding") == "chunked")
    }

    @Test("incomplete chunked body returns incomplete, bad chunk size fails")
    func chunkedIncompleteAndInvalid() {
        #expect(parse("POST /pairings HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel") == .incomplete)
        #expect(parse("POST /pairings HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nZZ\r\nhello\r\n0\r\n\r\n") == .failure)
        #expect(parse("POST /pairings HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX0\r\n\r\n") == .failure)
    }

    @Test("rejects malformed requests")
    func malformedRequests() {
        #expect(parse("GET /accessories\r\n\r\n") == .failure) // missing version
        #expect(parse("get /accessories HTTP/1.1\r\n\r\n") == .failure) // lowercase method
        #expect(parse("GET accessories HTTP/1.1\r\n\r\n") == .failure) // target must start with /
        #expect(parse("GET /accessories HTTP/2.0\r\n\r\n") == .failure)
        #expect(parse("GET /accessories HTTP/1.1\r\nBadHeader\r\n\r\n") == .failure)
        #expect(parse("POST /pairings HTTP/1.1\r\nContent-Length: abc\r\n\r\n") == .failure)
        #expect(parse("POST /pairings HTTP/1.1\r\nContent-Length: -1\r\n\r\n") == .failure)
        #expect(parse("POST /pairings HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello") == .failure)
        #expect(parse("POST /pairings HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n") == .failure)
        #expect(parse("GET /accessories HTTP/1.1\r\n") == .incomplete)
        // Headers larger than 64 KiB without a terminator fail.
        var parser = HAPHTTPRequestParser()
        parser.append(Data(repeating: 0x41, count: 70 * 1024))
        #expect(parser.next() == .failure)
    }

    @Test("parses HTTP/1.0 and optional Content-Length")
    func optionalLength() {
        guard case .request(let request) = parse("POST /identify HTTP/1.0\r\n\r\n") else {
            Issue.record("expected HTTP/1.0 request without Content-Length")
            return
        }
        #expect(request.version == "HTTP/1.0")
        #expect(request.body.isEmpty)
        #expect(request.path == "/identify")
    }

    @Test("serializes responses with status lines, headers and Content-Length")
    func responseSerialization() {
        #expect(String(decoding: HAPHTTPResponse.noContent().serialized, as: UTF8.self) == "HTTP/1.1 204 No Content\r\n\r\n")
        #expect(String(decoding: HAPHTTPResponse.badRequest().serialized, as: UTF8.self) == "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n")
        #expect(String(decoding: HAPHTTPResponse.methodNotAllowed().serialized, as: UTF8.self) == "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\n\r\n")
        #expect(String(decoding: HAPHTTPResponse.connectionAuthorizationRequired().serialized, as: UTF8.self) == "HTTP/1.1 470 Connection Authorization Required\r\nContent-Length: 0\r\n\r\n")

        let body = Data("{\"a\":1}".utf8)
        let json = String(decoding: HAPHTTPResponse.hapJSON(body, status: 207).serialized, as: UTF8.self)
        #expect(json == "HTTP/1.1 207 Multi-Status\r\nContent-Type: application/hap+json\r\nContent-Length: 7\r\n\r\n{\"a\":1}")

        let tlv = String(decoding: HAPHTTPResponse.tlv8(Data([0x06, 0x01, 0x02])).serialized, as: UTF8.self)
        #expect(tlv == "HTTP/1.1 200 OK\r\nContent-Type: application/pairing+tlv8\r\nContent-Length: 3\r\n\r\n\u{06}\u{01}\u{02}")

        let status = String(decoding: HAPHTTPResponse.hapStatus(.insufficientPrivileges, httpStatus: 400).serialized, as: UTF8.self)
        #expect(status == "HTTP/1.1 400 Bad Request\r\nContent-Type: application/hap+json\r\nContent-Length: 17\r\n\r\n{\"status\":-70401}")
    }
}

/// App-style delegate confined to the main actor; verifies that `@MainActor` app models can
/// conform to ``HAPAccessoryDelegate`` under Swift 6 strict concurrency.
@MainActor
private final class MainActorBridgeModel: HAPAccessoryDelegate {
    var database = HAPAccessoryDatabase()
    private(set) var readCount = 0
    private(set) var identifyCount = 0

    func accessoryDatabase() async -> HAPAccessoryDatabase { database }

    func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult {
        readCount += 1
        return .success(.bool(true))
    }

    func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        .success()
    }

    func identifyPrimaryAccessory() async {
        identifyCount += 1
    }
}

@Suite("HAP delegate integration")
struct HAPDelegateIntegrationTests {
    @Test("@MainActor app models can conform to HAPAccessoryDelegate")
    @MainActor
    func mainActorDelegate() async {
        let model = MainActorBridgeModel()
        let characteristic = HAPCharacteristic(iid: 2, type: "B0", perms: [.pairedRead], format: .bool)
        let result = await model.readCharacteristic(HAPCharacteristicReadRequest(aid: 1, iid: 2, characteristic: characteristic))
        #expect(result == .success(.bool(true)))
        await model.identifyPrimaryAccessory()
        #expect(model.readCount == 1)
        #expect(model.identifyCount == 1)
        #expect(await model.accessoryDatabase() == HAPAccessoryDatabase())
    }
}

@Suite("HAP Bonjour advertisement helpers")
struct HAPBonjourTests {
    @Test("TXT record contains every required _hap._tcp key")
    func txtDictionary() {
        let identity = makeTestIdentity()
        let unpaired = HAPBonjour.txtDictionary(identity: identity, isPaired: false)
        #expect(unpaired == [
            "c#": "1",
            "ff": "0",
            "id": "AA:BB:CC:DD:EE:FF",
            "md": "SwiftNVR",
            "pv": "1.1",
            "s#": "1",
            "sf": "1",
            "ci": "2",
            "sh": "XIonQA==",
        ])
        let paired = HAPBonjour.txtDictionary(identity: identity, isPaired: true)
        #expect(paired["sf"] == "0")
        #expect(HAPBonjour.serviceType == "_hap._tcp")
    }

    @Test("TXT record wire data round trips and uses length-prefixed key=value strings")
    func txtRecordWireFormat() throws {
        let identity = makeTestIdentity()
        let data = HAPBonjour.txtRecordData(identity: identity, isPaired: false)
        let parsed = HAPBonjour.parseTXTRecordData(data)
        #expect(parsed == HAPBonjour.txtDictionary(identity: identity, isPaired: false))
        // First entry: length byte followed by ASCII "c#=1".
        #expect(data.first == 4)
        #expect(String(decoding: data.prefix(5).dropFirst(), as: UTF8.self) == "c#=1")
        // Every length prefix is consistent and total size matches.
        let bytes = [UInt8](data)
        var index = 0
        var entries: [String] = []
        while index < bytes.count {
            let length = Int(bytes[index])
            entries.append(String(decoding: bytes[(index + 1)..<(index + 1 + length)], as: UTF8.self))
            index += 1 + length
        }
        #expect(index == bytes.count)
        #expect(entries.contains("id=AA:BB:CC:DD:EE:FF"))
        #expect(entries.contains("sh=XIonQA=="))
        #expect(entries.contains("pv=1.1"))

        // Modified identity fields are reflected.
        var custom = identity
        custom.configurationNumber = 7
        custom.category = HAPAccessoryCategory.ipCamera
        let dict = HAPBonjour.txtDictionary(identity: custom, isPaired: true)
        #expect(dict["c#"] == "7")
        #expect(dict["ci"] == "17")
        #expect(dict["sf"] == "0")
    }
}

@Suite("HAP server lifecycle", .serialized)
struct HAPServerLifecycleTests {
    private struct EmptyDelegate: HAPAccessoryDelegate {
        func accessoryDatabase() async -> HAPAccessoryDatabase { HAPAccessoryDatabase() }
        func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult { .failure(.resourceDoesNotExist) }
        func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult { .failure(.readOnly) }
    }

    @Test("start generates and persists an identity, stop is clean, restart reuses it")
    func startStopRestart() async throws {
        let store = HAPInMemoryPairingStore()
        let server = HAPServer(store: store, configuration: HAPServerConfiguration(name: "Lifecycle Bridge", port: 0), delegate: EmptyDelegate())
        #expect(await server.currentStatus() == .stopped)

        try await server.start()
        let firstStatus = await server.currentStatus()
        #expect(firstStatus.isRunning)
        #expect(firstStatus.port != nil)
        #expect(firstStatus.name == "Lifecycle Bridge")
        #expect(firstStatus.isPaired == false)
        #expect(firstStatus.pairingCount == 0)
        #expect(firstStatus.setupCode != nil)
        #expect(firstStatus.setupID?.count == 4)
        #expect(firstStatus.setupURI?.hasPrefix("X-HM://") == true)
        #expect(firstStatus.setupHash?.hasSuffix("==") == true)
        #expect(firstStatus.connectionAddresses.count == firstStatus.addresses.count)

        // The generated identity was persisted with the configured name.
        let stored = try #require(try await store.loadIdentity())
        #expect(stored.name == "Lifecycle Bridge")
        #expect(stored.deviceID == firstStatus.deviceID)
        #expect(stored.setupCode == firstStatus.setupCode)
        #expect(stored.isValid)

        // Starting twice is rejected.
        await #expect(throws: HAPServerError.alreadyRunning) {
            try await server.start()
        }

        await server.stop()
        let stopped = await server.currentStatus()
        #expect(!stopped.isRunning)
        #expect(stopped.port == nil)
        #expect(stopped.deviceID == stored.deviceID)
        #expect(stopped.setupCode == stored.setupCode)

        // Restarting keeps the same identity and setup code.
        try await server.start()
        let secondStatus = await server.currentStatus()
        #expect(secondStatus.isRunning)
        #expect(secondStatus.deviceID == stored.deviceID)
        #expect(secondStatus.setupCode == stored.setupCode)
        #expect(secondStatus.setupID == stored.setupID)
        await server.stop()
    }

    @Test("status reflects pre-existing pairings and factoryReset rotates the identity")
    func factoryReset() async throws {
        let identity = makeTestIdentity(name: "Reset Bridge")
        let store = HAPInMemoryPairingStore(identity: identity, pairings: [
            HAPPairing(identifier: "controller-1", publicKey: Data(repeating: 1, count: 32), permissions: .admin),
        ])
        let server = HAPServer(store: store, configuration: HAPServerConfiguration(port: 0), delegate: EmptyDelegate())
        try await server.start()
        defer { Task { await server.stop() } }

        var status = await server.currentStatus()
        #expect(status.isPaired)
        #expect(status.pairingCount == 1)
        #expect(status.name == "Reset Bridge")
        #expect(status.deviceID == identity.deviceID)

        let listed = await server.listPairings()
        #expect(listed.map(\.identifier) == ["controller-1"])

        // Factory reset with a new setup code.
        try await server.factoryReset()
        status = await server.currentStatus()
        let rotated = try #require(try await store.loadIdentity())
        #expect(status.isRunning)
        #expect(status.isPaired == false)
        #expect(status.pairingCount == 0)
        #expect(status.deviceID == rotated.deviceID)
        #expect(status.deviceID != identity.deviceID)
        #expect(status.setupID == rotated.setupID)
        #expect(status.setupURI == rotated.setupPayload)
        #expect(rotated.isValid)
        #expect(try await store.listPairings().isEmpty)
        #expect(await server.listPairings().isEmpty)

        // Factory reset while keeping the setup code.
        let codeBefore = rotated.setupCode
        try await server.factoryReset(keepSetupCode: true)
        status = await server.currentStatus()
        let rotatedAgain = try #require(try await store.loadIdentity())
        #expect(status.setupCode == codeBefore)
        #expect(rotatedAgain.setupCode == codeBefore)
        #expect(rotatedAgain.deviceID != rotated.deviceID)
        #expect(status.deviceID == rotatedAgain.deviceID)
    }

    @Test("removeAllPairings clears the store and updates status")
    func removeAllPairings() async throws {
        let identity = makeTestIdentity()
        let store = HAPInMemoryPairingStore(identity: identity, pairings: [
            HAPPairing(identifier: "a", publicKey: Data(repeating: 1, count: 32), permissions: .admin),
            HAPPairing(identifier: "b", publicKey: Data(repeating: 2, count: 32), permissions: .regular),
        ])
        let server = HAPServer(store: store, configuration: HAPServerConfiguration(port: 0), delegate: EmptyDelegate())
        try await server.start()
        defer { Task { await server.stop() } }
        #expect(await server.currentStatus().pairingCount == 2)
        try await server.removePairing(identifier: "b")
        #expect(await server.listPairings().map(\.identifier) == ["a"])
        try await server.removeAllPairings()
        #expect(await server.listPairings().isEmpty)
        #expect(await server.currentStatus().isPaired == false)
        #expect(await server.currentStatus().pairingCount == 0)
    }
}
