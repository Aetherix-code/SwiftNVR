import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP Data Stream codec")
struct HKSVDataStreamCodecTests {
    // MARK: HDS value format

    @Test("HDS value encoding emits the expected tags and little-endian payloads")
    func valueEncoding() throws {
        func hex(_ value: HDSValue) -> String { hexString(HDSCodec.encode(value)) }

        #expect(hex(.null) == "04")
        #expect(hex(.bool(true)) == "01")
        #expect(hex(.bool(false)) == "02")
        #expect(hex(.int(-1)) == "07")
        #expect(hex(.int(0)) == "08")
        #expect(hex(.int(39)) == "2F")
        #expect(hex(.int(40)) == "3028")
        #expect(hex(.int(127)) == "307F")
        #expect(hex(.int(-128)) == "3080")
        #expect(hex(.int(128)) == "318000")
        #expect(hex(.int(-32768)) == "310080")
        #expect(hex(.int(100_000)) == "32A0860100")
        #expect(hex(.double(1.5)) == "36000000000000F83F")
        // 2^40 = 0x0000_0100_0000_0000
        #expect(hex(.int(1 << 40)) == "330000000000010000")

        #expect(hex(.string("")) == "40")
        #expect(hex(.string("abc")) == "43616263")
        let string32 = String(repeating: "a", count: 32)
        #expect(hex(.string(string32)) == "60" + String(repeating: "61", count: 32))
        let string33 = String(repeating: "a", count: 33)
        #expect(hex(.string(string33)) == "6121" + String(repeating: "61", count: 33))
        let string256 = String(repeating: "b", count: 256)
        #expect(hex(.string(string256)) == "620001" + String(repeating: "62", count: 256))
        let string70000 = String(repeating: "c", count: 70_000)
        let encodedString70000 = HDSCodec.encode(.string(string70000))
        #expect(Array(encodedString70000.prefix(5)) == [0x63, 0x70, 0x11, 0x01, 0x00])
        #expect(encodedString70000.count == 5 + 70_000)

        #expect(hex(.data(Data())) == "70")
        #expect(hex(.data(Data([1, 2, 3]))) == "73010203")
        #expect(hex(.data(Data(repeating: 0xAB, count: 33))) == "9121" + String(repeating: "AB", count: 33))
        #expect(hex(.data(Data(repeating: 0xCD, count: 300))) == "922C01" + String(repeating: "CD", count: 300))

        let uuid = UUID(uuidString: "3E1A0001-0000-4000-8000-000000000001")!
        #expect(hex(.uuid(uuid)) == "05" + "3E1A0001000040008000000000000001")
        #expect(hex(.date(Date(timeIntervalSinceReferenceDate: 1.5))) == "36000000000000F83F".replacingOccurrences(of: "36", with: "06", options: [], range: nil))

        // Arrays: inline length up to 12, terminated form above. 1 -> tag 0x09, 2 -> tag 0x0A.
        #expect(hex(.array([])) == "D0")
        #expect(hex(.array([.int(1), .int(2)])) == "D2090A")
        let thirteen = HDSValue.array(Array(repeating: .bool(false), count: 13))
        #expect(hex(thirteen) == "DF" + String(repeating: "02", count: 13) + "03")

        // Dictionaries: keys are emitted in sorted order.
        #expect(hex(.dictionary([:])) == "E0")
        #expect(hex(.dictionary(["b": true, "a": false])) == "E2416102416201")
        var fifteen: [String: HDSValue] = [:]
        for index in 0..<15 { fifteen["k\(index)"] = .int(Int64(index)) }
        let encodedFifteen = HDSCodec.encode(.dictionary(fifteen))
        #expect(encodedFifteen.first == 0xEF)
        #expect(encodedFifteen.last == 0x03)
        #expect(try HDSCodec.decode(encodedFifteen) == .dictionary(fifteen))
    }

    @Test("HDS values round-trip through the binary format")
    func valueRoundTrip() throws {
        let uuid = UUID(uuidString: "B1CDEF02-1234-4567-89AB-CDEF01234567")!
        let values: [HDSValue] = [
            .null, .bool(true), .bool(false),
            .int(-1), .int(0), .int(39), .int(40), .int(-128), .int(127), .int(128),
            .int(-32768), .int(32767), .int(100_000), .int(Int64.min), .int(Int64.max),
            .double(0), .double(3.14159), .double(-1.25e100),
            .string(""), .string("hello"), .string(String(repeating: "x", count: 1000)),
            .data(Data()), .data(Data([0, 1, 2, 255])), .data(Data(repeating: 0x5A, count: 70_000)),
            .uuid(uuid), .date(Date(timeIntervalSinceReferenceDate: 123_456_789.5)),
            .array([.int(1), .string("two"), .array([.bool(true)])]),
            .dictionary(["protocol": "dataSend", "streamId": 7, "packets": []]),
        ]
        for value in values {
            let encoded = HDSCodec.encode(value)
            #expect(try HDSCodec.decode(encoded) == value)
        }

        // Nested containers beyond the inline lengths (terminated forms).
        var bigArray: [HDSValue] = []
        for index in 0..<20 { bigArray.append(.int(Int64(index * 5))) }
        #expect(try HDSCodec.decode(HDSCodec.encode(.array(bigArray))) == .array(bigArray))

        var bigDictionary: [String: HDSValue] = [:]
        for index in 0..<25 { bigDictionary["key-\(index)"] = .string("value-\(index)") }
        #expect(try HDSCodec.decode(HDSCodec.encode(.dictionary(bigDictionary))) == .dictionary(bigDictionary))
    }

    @Test("HDS decoder resolves back-references and terminated strings/data")
    func valueCompressionAndAlternateTags() throws {
        // Array of 35 strings. The first 34 are literal; the last references tracked value 33
        // through the extended one-byte reference tag 0xC1.
        var bytes: [UInt8] = [0xDF]
        for index in 0..<34 {
            let text = Array("s\(index)".utf8)
            bytes.append(0x40 + UInt8(text.count))
            bytes.append(contentsOf: text)
        }
        bytes.append(contentsOf: [0xC1, 0x21, 0x03])
        let decoded = try HDSCodec.decode(Data(bytes))
        let array = try #require(decoded.arrayValue)
        #expect(array.count == 35)
        #expect(array[0] == .string("s0"))
        #expect(array[33] == .string("s33"))
        #expect(array[34] == .string("s33"))

        // Short direct back-reference: 0xA0 refers to tracked value 0.
        let compressed = Data([0xD2, 0x48] + Array("dataSend".utf8) + [0xA0])
        let decodedCompressed = try HDSCodec.decode(compressed)
        #expect(decodedCompressed == .array([.string("dataSend"), .string("dataSend")]))

        // NUL-terminated string (0x6F) and terminator-delimited data (0x9F).
        let decodedNulString = try HDSCodec.decode(Data([0x6F] + Array("abc".utf8) + [0x00]))
        #expect(decodedNulString == .string("abc"))
        let decodedTerminatedData = try HDSCodec.decode(Data([0x9F, 1, 2, 4, 0x03]))
        #expect(decodedTerminatedData == .data(Data([1, 2, 4])))

        // float32 (0x35).
        var floatBytes: [UInt8] = [0x35]
        withUnsafeBytes(of: Float(2.5).bitPattern.littleEndian) { floatBytes.append(contentsOf: $0) }
        let decodedFloat = try HDSCodec.decode(Data(floatBytes))
        #expect(decodedFloat == .double(2.5))
    }

    @Test("HDS decoder rejects malformed input")
    func valueDecodeErrors() throws {
        func expectError(_ data: Data, _ check: (HAPDataStreamError) -> Bool) {
            do {
                _ = try HDSCodec.decode(data)
                Issue.record("expected HDS decoding error")
            } catch let error as HAPDataStreamError {
                #expect(check(error))
            } catch {
                Issue.record("unexpected error \(error)")
            }
        }
        expectError(Data()) { $0 == .truncated }
        expectError(Data([0x43, 0x61])) { $0 == .truncated }
        expectError(Data([0xFF])) { $0 == .unsupportedTag(0xFF) }
        expectError(Data([0x03])) { if case .invalidPayload = $0 { return true }; return false }
        expectError(Data([0x08, 0x09])) { if case .invalidPayload = $0 { return true }; return false } // trailing bytes
        expectError(Data([0xD1])) { $0 == .truncated }
        expectError(Data([0xA0])) { if case .invalidPayload = $0 { return true }; return false } // no tracked values
        expectError(Data([0xE1, 0x08, 0x08])) { if case .invalidPayload = $0 { return true }; return false } // non-string key
        expectError(Data([0x43, 0xFF, 0xFE, 0xFD])) { if case .invalidPayload = $0 { return true }; return false } // invalid UTF-8

        // Nesting deeper than the 32-level limit.
        var nested = Data()
        for _ in 0..<40 { nested.append(0xD1) }
        nested.append(0x08)
        expectError(nested) { $0 == .nestedTooDeep }
    }

    // MARK: Key derivation and frame layer

    @Test("HDS key derivation matches an independent HKDF-SHA512 vector")
    func keyDerivation() throws {
        let secret = Data((1...32).map { UInt8($0) })
        let controllerSalt = Data(repeating: 0x11, count: 32)
        let accessorySalt = Data(repeating: 0x22, count: 32)
        let material = try HDSKeyMaterial.derive(
            hapSharedSecret: secret,
            controllerKeySalt: controllerSalt,
            accessoryKeySalt: accessorySalt
        )
        #expect(hexString(material.accessoryToControllerKey).lowercased() == "7ee1723114b1bf452deee2e016a0907544e58ea85b933d4a9d464f9b7a64040c")
        #expect(hexString(material.controllerToAccessoryKey).lowercased() == "b5c8571481c8894fdc836ebe0efc5ddf9ee0443292811b75292cd7a8293c1ee3")
        #expect(HDSKeyMaterial.accessoryToControllerInfo == Data("HDS-Read-Encryption-Key".utf8))
        #expect(HDSKeyMaterial.controllerToAccessoryInfo == Data("HDS-Write-Encryption-Key".utf8))

        #expect(throws: HAPDataStreamError.invalidKeyLength) {
            _ = try HDSKeyMaterial.derive(hapSharedSecret: Data(repeating: 1, count: 16), controllerKeySalt: controllerSalt, accessoryKeySalt: accessorySalt)
        }
        #expect(throws: HAPDataStreamError.invalidSaltLength) {
            _ = try HDSKeyMaterial.derive(hapSharedSecret: secret, controllerKeySalt: Data(repeating: 1, count: 31), accessoryKeySalt: accessorySalt)
        }
    }

    @Test("HDS frame encoding matches an independent ChaCha20-Poly1305 vector")
    func frameVector() throws {
        let key = Data(repeating: 0x33, count: 32)
        let payload = Data("hello hds".utf8)
        let frame = try HDSFrameCodec.encodeFrame(payload: payload, key: key, counter: 5)
        #expect(hexString(frame).lowercased() == "01000009c9353cf9ac5de217481e725a2a85967f0fc07de82164c6afcd")
        // 4-byte header, 9-byte plaintext -> 9-byte ciphertext + 16-byte tag.
        #expect(frame.count == 4 + payload.count + 16)

        let parsed = try HDSFrameCodec.parseFrameHeader(frame.prefix(4))
        #expect(parsed.payloadType == 1)
        #expect(parsed.payloadLength == 9)
        let plaintext = try HDSFrameCodec.decryptFrame(
            payloadType: parsed.payloadType,
            payloadLength: parsed.payloadLength,
            header: Data(frame.prefix(4)),
            ciphertextAndTag: Data(frame.dropFirst(4)),
            key: key,
            counter: 5
        )
        #expect(plaintext == payload)

        // Wrong counter, wrong key, and tampered header all fail authentication.
        let header = Data(frame.prefix(4))
        let body = Data(frame.dropFirst(4))
        #expect(throws: HAPDataStreamError.authenticationFailed) {
            _ = try HDSFrameCodec.decryptFrame(payloadType: 1, payloadLength: 9, header: header, ciphertextAndTag: body, key: key, counter: 4)
        }
        #expect(throws: HAPDataStreamError.authenticationFailed) {
            _ = try HDSFrameCodec.decryptFrame(payloadType: 1, payloadLength: 9, header: header, ciphertextAndTag: body, key: Data(repeating: 0x34, count: 32), counter: 5)
        }
        var tamperedHeader = header
        tamperedHeader[3] = 0x08
        #expect(throws: HAPDataStreamError.authenticationFailed) {
            _ = try HDSFrameCodec.decryptFrame(payloadType: 1, payloadLength: 9, header: tamperedHeader, ciphertextAndTag: body, key: key, counter: 5)
        }
        #expect(throws: HAPDataStreamError.invalidFrameType(2)) {
            _ = try HDSFrameCodec.decryptFrame(payloadType: 2, payloadLength: 9, header: header, ciphertextAndTag: body, key: key, counter: 5)
        }
        #expect(throws: HAPDataStreamError.invalidKeyLength) {
            _ = try HDSFrameCodec.encodeFrame(payload: payload, key: Data(repeating: 0, count: 16), counter: 0)
        }
        // 20-bit payload limit: 0x100000 is rejected even though it fits the 3-byte header.
        #expect(HDSFrameCodec.maxPayloadLength == 0xFFFFF)
        #expect(throws: HAPDataStreamError.frameTooLarge(0x100000)) {
            _ = try HDSFrameCodec.parseFrameHeader(Data([0x01, 0x10, 0x00, 0x00]))
        }
    }

    @Test("frame buffer reassembles frames across arbitrary TCP chunk boundaries")
    func frameBuffer() throws {
        let key = Data(repeating: 0x44, count: 32)
        let first = try HDSFrameCodec.encodeFrame(payload: Data("first".utf8), key: key, counter: 0)
        let second = try HDSFrameCodec.encodeFrame(payload: Data(repeating: 0x7A, count: 5000), key: key, counter: 1)
        let stream = first + second

        // Feed byte by byte.
        var buffer = HDSFrameBuffer()
        var frames: [HDSRawFrame] = []
        for byte in stream {
            buffer.append(Data([byte]))
            if let frame = try buffer.nextFrame() {
                frames.append(frame)
            }
        }
        #expect(frames.count == 2)
        #expect(frames[0].payloadLength == 5)
        #expect(frames[0].payloadType == 1)
        #expect(frames[0].header == Data([0x01, 0x00, 0x00, 0x05]))
        #expect(frames[0].ciphertextAndTag == Data(first.dropFirst(4)))
        #expect(frames[1].payloadLength == 5000)
        #expect(frames[1].ciphertextAndTag == Data(second.dropFirst(4)))
        #expect(buffer.bufferedByteCount == 0)

        // Two frames in one chunk plus a partial third.
        let third = try HDSFrameCodec.encodeFrame(payload: Data("third".utf8), key: key, counter: 2)
        var buffer2 = HDSFrameBuffer()
        buffer2.append(first + second + third.prefix(7))
        #expect(try buffer2.nextFrame() != nil)
        #expect(try buffer2.nextFrame() != nil)
        #expect(try buffer2.nextFrame() == nil)
        buffer2.append(third.dropFirst(7))
        let thirdFrame = try #require(try buffer2.nextFrame())
        #expect(thirdFrame.payloadLength == 5)

        // Oversized length closes the stream before buffering the payload.
        var oversized = HDSFrameBuffer()
        oversized.append(Data([0x01, 0x10, 0x00, 0x00]))
        #expect(throws: HAPDataStreamError.frameTooLarge(0x100000)) {
            _ = try oversized.nextFrame()
        }
    }

    // MARK: Setup Data Stream Transport

    @Test("Setup Data Stream Transport request and response match the TLV layout")
    func setupTLV() throws {
        let controllerSalt = Data(repeating: 0x11, count: 32)
        let accessorySalt = Data(repeating: 0x22, count: 32)
        let request = HAPDataStreamSetupRequest(controllerKeySalt: controllerSalt)
        let expectedRequest = hexData("0101000201000320") + controllerSalt
        #expect(request.encoded == expectedRequest)
        #expect(try HAPDataStreamSetupRequest.decode(expectedRequest) == request)

        let response = HAPDataStreamSetupResponse(status: .success, listeningPort: 0x1234, accessoryKeySalt: accessorySalt)
        let expectedResponse = hexData("0101000204010234120320") + accessorySalt
        #expect(response.encoded == expectedResponse)
        let decoded = try HAPDataStreamSetupResponse.decode(expectedResponse)
        #expect(decoded == response)
        #expect(decoded.listeningPort == 0x1234)
        #expect(decoded.accessoryKeySalt == accessorySalt)
        #expect(decoded.status == .success)

        // Error responses carry only the status.
        let busy = HAPDataStreamSetupResponse(status: .busy)
        #expect(busy.encoded == Data([0x01, 0x01, 0x02]))
        #expect(try HAPDataStreamSetupResponse.decode(busy.encoded).status == .busy)
        #expect(HAPDataStreamSetupStatus.genericError.rawValue == 1)

        // Validation.
        #expect(throws: HKSV2TLVError.self) {
            _ = try HAPDataStreamSetupRequest.decode(hexData("010100020100")) // missing salt
        }
        #expect(throws: HKSV2TLVError.self) {
            _ = try HAPDataStreamSetupRequest.decode(hexData("0101000201000310") + Data(repeating: 0, count: 16)) // short salt
        }
        #expect(throws: HKSV2TLVError.self) {
            _ = try HAPDataStreamSetupRequest.decode(hexData("0101010201000320") + controllerSalt) // unknown command
        }
        #expect(throws: HKSV2TLVError.self) {
            _ = try HAPDataStreamSetupResponse.decode(Data([0x01, 0x01, 0x09])) // unknown status
        }
        #expect(throws: HKSV2TLVError.self) {
            _ = try HAPDataStreamSetupResponse.decode(Data([0x01, 0x01, 0x00, 0x03, 0x02, 0x00, 0x00])) // short salt
        }
    }

    // MARK: HDS messages and dataSend helpers

    @Test("HDS messages encode header length, header and body")
    func messageEncoding() throws {
        let hello = HDSDataSend.helloRequest(id: 7)
        #expect(hello.type == .request)
        #expect(hello.protocolName == "control")
        #expect(hello.topic == "hello")
        #expect(hello.id == 7)
        #expect(hello.headerValue["request"] == .string("hello"))
        #expect(hello.headerValue["id"] == .int(7))
        let helloPayload = hello.encodedPayload
        #expect(Int(helloPayload[helloPayload.startIndex]) == helloPayload.count - 1 - HDSCodec.encode(hello.body).count)
        let decodedHello = try HDSMessage(decodingPayload: helloPayload)
        #expect(decodedHello == hello)

        let helloResponse = HDSDataSend.helloResponse(requestID: 7)
        #expect(helloResponse.type == .response)
        #expect(helloResponse.status == .success)
        #expect(helloResponse.protocolName == "control")
        #expect(helloResponse.topic == "hello")
        #expect(try HDSMessage(decodingPayload: helloResponse.encodedPayload) == helloResponse)

        // Event header carries "event", no id or status.
        let event = HDSDataSend.ackEvent(streamID: 5, endOfStream: true)
        #expect(event.headerValue["event"] == .string("ack"))
        #expect(event.headerValue["protocol"] == .string("dataSend"))
        #expect(event.headerValue["id"] == nil)
        #expect(event.body == .dictionary(["streamId": .int(5), "endOfStream": .bool(true)]))
        #expect(try HDSMessage(decodingPayload: event.encodedPayload) == event)

        // Unknown headers, truncated payloads and non-dictionaries fail.
        #expect(throws: HAPDataStreamError.self) { _ = try HDSMessage(decodingPayload: Data()) }
        #expect(throws: HAPDataStreamError.self) { _ = try HDSMessage(decodingPayload: Data([0x50, 0x01])) }
        let badHeaderBody = HDSCodec.encode(.dictionary(["protocol": "control"]))
        let badPayload = Data([UInt8(badHeaderBody.count)]) + badHeaderBody + HDSCodec.encode(.dictionary([:]))
        #expect(throws: HAPDataStreamError.self) { _ = try HDSMessage(decodingPayload: badPayload) }
    }

    @Test("dataSend open, data, ack and close messages match the protocol")
    func dataSendMessages() throws {
        // Open request with sensor metadata.
        let sensorUUID = UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283")!
        let open = HDSOpenRequest(streamID: 9, reason: "record").message(id: 42, sensorUUID: sensorUUID)
        #expect(open.type == .request)
        #expect(open.protocolName == "dataSend")
        #expect(open.topic == "open")
        #expect(open.id == 42)
        let parsedOpen = try #require(HDSOpenRequest(message: try HDSMessage(decodingPayload: open.encodedPayload)))
        #expect(parsedOpen.streamID == 9)
        #expect(parsedOpen.target == "controller")
        #expect(parsedOpen.type == "ipcamera.recording")
        #expect(parsedOpen.reason == "record")
        #expect(parsedOpen.metadata?["sensorUUID"]?.dataValue == HKSVUUID.data(from: sensorUUID))

        // Snapshot open has no metadata unless given.
        let snapshotOpen = HDSOpenRequest(streamID: 3, type: HDSOpenRequest.cameraSnapshotType, reason: "snapshot")
        #expect(HDSOpenRequest(message: snapshotOpen.message(id: 1))?.metadata == nil)

        let openResponse = HDSDataSend.openResponse(requestID: 42)
        #expect(openResponse.type == .response)
        #expect(openResponse.status == .success)
        #expect(openResponse.body["status"] == .int(0))
        let refused = HDSDataSend.openProtocolErrorResponse(requestID: 42, reason: .busy)
        #expect(refused.status == .protocolSpecificError)
        #expect(refused.body["status"] == .int(HDSCloseReason.busy.rawValue))

        // Data events split init and fragments into chunks.
        let initEvents = HDSDataSend.dataEvents(
            streamID: 9, dataType: .mediaInitialization, dataSequenceNumber: 1,
            data: Data("ftypmoov".utf8), endOfStream: false
        )
        #expect(initEvents.count == 1)
        let initEvent = try #require(HDSDataSend.parseDataEvent(initEvents[0]))
        #expect(initEvent.streamID == 9)
        #expect(initEvent.endOfStream == nil)
        #expect(initEvent.packets.count == 1)
        #expect(initEvent.packets[0].data == Data("ftypmoov".utf8))
        #expect(initEvent.packets[0].dataType == .mediaInitialization)
        #expect(initEvent.packets[0].dataSequenceNumber == 1)
        #expect(initEvent.packets[0].dataChunkSequenceNumber == 1)
        #expect(initEvent.packets[0].isLastDataChunk)
        #expect(initEvent.packets[0].dataTotalSize == 8)

        let fragment = Data([0, 1, 2, 3, 4, 5, 6, 7, 8, 9])
        let fragmentEvents = HDSDataSend.dataEvents(
            streamID: 9, dataType: .mediaFragment, dataSequenceNumber: 2,
            data: fragment, endOfStream: true, maxChunkSize: 4
        )
        #expect(fragmentEvents.count == 3)
        let chunks = try fragmentEvents.map { try #require(HDSDataSend.parseDataEvent($0)) }
        #expect(chunks.map { $0.packets[0].data } == [Data([0, 1, 2, 3]), Data([4, 5, 6, 7]), Data([8, 9])])
        #expect(chunks.map { $0.packets[0].dataChunkSequenceNumber } == [1, 2, 3])
        #expect(chunks.map { $0.packets[0].isLastDataChunk } == [false, false, true])
        #expect(chunks.map { $0.packets[0].dataTotalSize } == [10, nil, nil])
        #expect(chunks.map(\.endOfStream) == [nil, nil, true])
        #expect(chunks.allSatisfy { $0.packets[0].dataType == .mediaFragment && $0.packets[0].dataSequenceNumber == 2 && $0.streamID == 9 })
        #expect(try HDSMessage(decodingPayload: fragmentEvents[2].encodedPayload) == fragmentEvents[2])

        // Empty final data event: one zero-length chunk marked as the end of the stream.
        let emptyEnd = HDSDataSend.dataEvents(
            streamID: 9, dataType: .mediaFragment, dataSequenceNumber: 3, data: Data(), endOfStream: true
        )
        #expect(emptyEnd.count == 1)
        let emptyParsed = try #require(HDSDataSend.parseDataEvent(emptyEnd[0]))
        #expect(emptyParsed.packets[0].data.isEmpty)
        #expect(emptyParsed.packets[0].isLastDataChunk)
        #expect(emptyParsed.packets[0].dataTotalSize == 0)
        #expect(emptyParsed.endOfStream == true)

        // Default chunk size: 256 KiB.
        let large = Data(repeating: 0x5A, count: 600_000)
        let largeEvents = HDSDataSend.dataEvents(
            streamID: 1, dataType: .mediaFragment, dataSequenceNumber: 2, data: large, endOfStream: true
        )
        #expect(largeEvents.count == 3)
        let largeChunks = try largeEvents.map { try #require(HDSDataSend.parseDataEvent($0)) }
        #expect(largeChunks.map { $0.packets[0].data.count } == [0x40000, 0x40000, 600_000 - 0x80000])
        #expect(largeChunks[2].endOfStream == true)
        #expect(largeChunks[0].packets[0].dataTotalSize == 600_000)
        #expect(largeChunks[1].packets[0].dataTotalSize == nil)

        // Snapshot: no dataType, sequence 1, endOfStream true.
        let snapshotEvents = HDSDataSend.snapshotEvents(streamID: 12, jpeg: Data([0xFF, 0xD8, 0xFF, 0xD9]))
        #expect(snapshotEvents.count == 1)
        let snapshot = try #require(HDSDataSend.parseDataEvent(snapshotEvents[0]))
        #expect(snapshot.packets[0].dataType == nil)
        #expect(snapshot.packets[0].dataSequenceNumber == 1)
        #expect(snapshot.packets[0].dataChunkSequenceNumber == 1)
        #expect(snapshot.packets[0].isLastDataChunk)
        #expect(snapshot.packets[0].dataTotalSize == 4)
        #expect(snapshot.endOfStream == true)
        #expect(snapshotEvents[0].body["packets"]?[0]?["metadata"]?["dataType"] == nil)

        // Ack and close events parsed from the hub.
        let ack = try #require(HDSDataSend.parseAckEvent(HDSDataSend.ackEvent(streamID: 9, endOfStream: true)))
        #expect(ack.streamID == 9)
        #expect(ack.endOfStream == true)
        let close = try #require(HDSDataSend.parseCloseEvent(HDSDataSend.closeEvent(streamID: 9, reason: .normal)))
        #expect(close.streamID == 9)
        #expect(close.reason == .normal)
        #expect(HDSCloseReason.allCases.count == 10)
        // Non-numeric reason is treated like a missing one.
        let oddClose = HDSMessage.event(protocolName: "dataSend", topic: "close", body: .dictionary(["streamId": 9, "reason": "because"]))
        #expect(HDSDataSend.parseCloseEvent(oddClose)?.streamID == 9)
        #expect(HDSDataSend.parseCloseEvent(oddClose)?.reason == nil)
        // Wrong message kinds are rejected.
        #expect(HDSDataSend.parseAckEvent(HDSDataSend.closeEvent(streamID: 9, reason: .normal)) == nil)
        #expect(HDSDataSend.parseOpenRequest(HDSDataSend.helloRequest(id: 1)) == nil)
    }
}
