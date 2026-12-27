import CryptoKit
import Foundation

// MARK: - Errors

public enum HAPDataStreamError: Error, Equatable, Sendable {
    case invalidKeyLength
    case invalidSaltLength
    case frameTooLarge(Int)
    case invalidFrameType(UInt8)
    case truncated
    case authenticationFailed
    case invalidPayload(String)
    case unsupportedTag(UInt8)
    case nestedTooDeep
    case connectionClosed
    case notIdentified
    case notReady
    case timeout
    case sessionLimitReached
    case internalError(String)
}

// MARK: - SOPACK (HDS value) encoding

/// A value in the binary serialization HomeKit Data Stream uses for message headers and bodies.
///
/// The format (called "OPACK" by the reverse-engineering community; Apple does not document it)
/// encodes dictionaries, arrays, UTF-8 strings, byte strings, integers, floats, booleans, UUIDs
/// and dates as tagged values with little-endian fixed-width payloads.
public enum HDSValue: Sendable, Equatable, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case data(Data)
    case uuid(UUID)
    case date(Date)
    case array([HDSValue])
    case dictionary([String: HDSValue])

    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: HDSValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, HDSValue)...) {
        var dictionary: [String: HDSValue] = [:]
        for (key, value) in elements { dictionary[key] = value }
        self = .dictionary(dictionary)
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value.rounded() == value && abs(value) < 9.0e15: return Int64(value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var dataValue: Data? {
        if case .data(let value) = self { return value }
        return nil
    }

    public var arrayValue: [HDSValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var dictionaryValue: [String: HDSValue]? {
        if case .dictionary(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> HDSValue? {
        dictionaryValue?[key]
    }

    public subscript(index: Int) -> HDSValue? {
        guard let array = arrayValue, array.indices.contains(index) else { return nil }
        return array[index]
    }
}

/// Encoder and decoder for the HDS binary value format.
public enum HDSCodec {
    public static let maxNestingDepth = 32

    // MARK: Encoding

    public static func encode(_ value: HDSValue) -> Data {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        encode(value, into: &bytes)
        return Data(bytes)
    }

    private static func encode(_ value: HDSValue, into bytes: inout [UInt8]) {
        switch value {
        case .null:
            bytes.append(0x04)
        case .bool(let flag):
            bytes.append(flag ? 0x01 : 0x02)
        case .int(let number):
            encodeInteger(number, into: &bytes)
        case .double(let number):
            bytes.append(0x36)
            appendLittleEndian(number.bitPattern, to: &bytes)
        case .string(let string):
            encodeString(string, into: &bytes)
        case .data(let data):
            encodeData(data, into: &bytes)
        case .uuid(let uuid):
            bytes.append(0x05)
            bytes.append(contentsOf: HKSVUUID.data(from: uuid))
        case .date(let date):
            bytes.append(0x06)
            appendLittleEndian(date.timeIntervalSinceReferenceDate.bitPattern, to: &bytes)
        case .array(let elements):
            if elements.count <= 12 {
                bytes.append(0xD0 + UInt8(elements.count))
            } else {
                bytes.append(0xDF)
            }
            for element in elements { encode(element, into: &bytes) }
            if elements.count > 12 { bytes.append(0x03) }
        case .dictionary(let dictionary):
            // Keys are emitted in sorted order for deterministic output; decoders treat dictionaries
            // as unordered.
            let keys = dictionary.keys.sorted()
            if keys.count <= 14 {
                bytes.append(0xE0 + UInt8(keys.count))
            } else {
                bytes.append(0xEF)
            }
            for key in keys {
                encodeString(key, into: &bytes)
                if let entry = dictionary[key] { encode(entry, into: &bytes) }
            }
            if keys.count > 14 { bytes.append(0x03) }
        }
    }

    private static func encodeInteger(_ value: Int64, into bytes: inout [UInt8]) {
        if value == -1 {
            bytes.append(0x07)
        } else if value >= 0 && value <= 39 {
            bytes.append(0x08 + UInt8(value))
        } else if value >= Int64(Int8.min) && value <= Int64(Int8.max) {
            bytes.append(0x30)
            bytes.append(UInt8(bitPattern: Int8(value)))
        } else if value >= Int64(Int16.min) && value <= Int64(Int16.max) {
            bytes.append(0x31)
            appendLittleEndian(UInt16(bitPattern: Int16(value)), to: &bytes)
        } else if value >= Int64(Int32.min) && value <= Int64(Int32.max) {
            bytes.append(0x32)
            appendLittleEndian(UInt32(bitPattern: Int32(value)), to: &bytes)
        } else {
            bytes.append(0x33)
            appendLittleEndian(UInt64(bitPattern: value), to: &bytes)
        }
    }

    private static func encodeString(_ string: String, into bytes: inout [UInt8]) {
        let utf8 = Array(string.utf8)
        let count = utf8.count
        if count <= 32 {
            bytes.append(0x40 + UInt8(count))
        } else if count <= 0xFF {
            bytes.append(0x61)
            bytes.append(UInt8(count))
        } else if count <= 0xFFFF {
            bytes.append(0x62)
            appendLittleEndian(UInt16(count), to: &bytes)
        } else if count <= 0xFFFF_FFFF {
            bytes.append(0x63)
            appendLittleEndian(UInt32(count), to: &bytes)
        } else {
            bytes.append(0x64)
            appendLittleEndian(UInt64(count), to: &bytes)
        }
        bytes.append(contentsOf: utf8)
    }

    private static func encodeData(_ data: Data, into bytes: inout [UInt8]) {
        let count = data.count
        if count <= 32 {
            bytes.append(0x70 + UInt8(count))
        } else if count <= 0xFF {
            bytes.append(0x91)
            bytes.append(UInt8(count))
        } else if count <= 0xFFFF {
            bytes.append(0x92)
            appendLittleEndian(UInt16(count), to: &bytes)
        } else if count <= 0xFFFF_FFFF {
            bytes.append(0x93)
            appendLittleEndian(UInt32(count), to: &bytes)
        } else {
            bytes.append(0x94)
            appendLittleEndian(UInt64(count), to: &bytes)
        }
        bytes.append(contentsOf: data)
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to bytes: inout [UInt8]) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { raw in
            bytes.append(contentsOf: raw)
        }
    }

    // MARK: Decoding

    public static func decode(_ data: Data) throws -> HDSValue {
        var decoder = Decoder(bytes: Array(data))
        let value = try decoder.decodeValue(depth: 0)
        guard decoder.index == decoder.bytes.count else {
            throw HAPDataStreamError.invalidPayload("trailing bytes after HDS value")
        }
        return value
    }

    private struct Decoder {
        let bytes: [UInt8]
        var index = 0
        var tracked: [HDSValue] = []

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func decodeValue(depth: Int) throws -> HDSValue {
            guard let value = try decodeNext(depth: depth) else {
                throw HAPDataStreamError.invalidPayload("unexpected terminator tag in HDS value")
            }
            return value
        }

        /// Decodes one value; returns nil when the next tag is the terminator (`0x03`).
        mutating func decodeNext(depth: Int) throws -> HDSValue? {
            let tag = try readByte()
            switch tag {
            case 0x00:
                throw HAPDataStreamError.invalidPayload("invalid zero tag in HDS value")
            case 0x01:
                return .bool(true)
            case 0x02:
                return .bool(false)
            case 0x03:
                return nil
            case 0x04:
                return .null
            case 0x05:
                let raw = try readBytes(16)
                let uuid = try HKSVUUID.requireUUID(Data(raw), field: "HDS UUID")
                return track(.uuid(uuid))
            case 0x06:
                let bits = try readUnsigned(UInt64.self)
                return track(.date(Date(timeIntervalSinceReferenceDate: Double(bitPattern: bits))))
            case 0x07:
                return .int(-1)
            case 0x08...0x2F:
                return .int(Int64(tag - 0x08))
            case 0x30:
                return track(.int(Int64(Int8(bitPattern: try readByte()))))
            case 0x31:
                return track(.int(Int64(Int16(bitPattern: try readUnsigned(UInt16.self)))))
            case 0x32:
                return track(.int(Int64(Int32(bitPattern: try readUnsigned(UInt32.self)))))
            case 0x33:
                return track(.int(Int64(bitPattern: try readUnsigned(UInt64.self))))
            case 0x35:
                let bits = try readUnsigned(UInt32.self)
                return track(.double(Double(Float(bitPattern: bits))))
            case 0x36:
                let bits = try readUnsigned(UInt64.self)
                return track(.double(Double(bitPattern: bits)))
            case 0x40...0x60:
                let length = Int(tag - 0x40)
                if length == 0 { return .string("") }
                return track(.string(try readString(length: length)))
            case 0x61:
                return track(.string(try readString(length: Int(try readByte()))))
            case 0x62:
                return track(.string(try readString(length: Int(try readUnsigned(UInt16.self)))))
            case 0x63:
                return track(.string(try readString(length: Int(try readUnsigned(UInt32.self)))))
            case 0x64:
                return track(.string(try readString(length: Int(try readUnsigned(UInt64.self)))))
            case 0x6F:
                return track(.string(try readNullTerminatedString()))
            case 0x70...0x90:
                let length = Int(tag - 0x70)
                if length == 0 { return .data(Data()) }
                return track(.data(try readData(length: length)))
            case 0x91:
                return track(.data(try readData(length: Int(try readByte()))))
            case 0x92:
                return track(.data(try readData(length: Int(try readUnsigned(UInt16.self)))))
            case 0x93:
                return track(.data(try readData(length: Int(try readUnsigned(UInt32.self)))))
            case 0x94:
                return track(.data(try readData(length: Int(try readUnsigned(UInt64.self)))))
            case 0x9F:
                return track(.data(try readTerminatedData()))
            case 0xA0...0xC0:
                return try trackedValue(at: Int(tag - 0xA0))
            case 0xC1:
                return try trackedValue(at: Int(try readByte()))
            case 0xC2:
                return try trackedValue(at: Int(try readUnsigned(UInt16.self)))
            case 0xC3:
                return try trackedValue(at: Int(try readUnsigned(UInt32.self)))
            case 0xC4:
                return try trackedValue(at: Int(try readUnsigned(UInt64.self)))
            case 0xD0...0xDF:
                guard depth < HDSCodec.maxNestingDepth else { throw HAPDataStreamError.nestedTooDeep }
                var elements: [HDSValue] = []
                if tag == 0xDF {
                    while let element = try decodeNext(depth: depth + 1) {
                        elements.append(element)
                    }
                } else {
                    let count = Int(tag - 0xD0)
                    elements.reserveCapacity(count)
                    for _ in 0..<count {
                        elements.append(try decodeValue(depth: depth + 1))
                    }
                }
                return .array(elements)
            case 0xE0...0xEF:
                guard depth < HDSCodec.maxNestingDepth else { throw HAPDataStreamError.nestedTooDeep }
                var dictionary: [String: HDSValue] = [:]
                if tag == 0xEF {
                    while let keyValue = try decodeNext(depth: depth + 1) {
                        guard case .string(let key) = keyValue else {
                            throw HAPDataStreamError.invalidPayload("HDS dictionary key is not a string")
                        }
                        dictionary[key] = try decodeValue(depth: depth + 1)
                    }
                } else {
                    let count = Int(tag - 0xE0)
                    for _ in 0..<count {
                        let keyValue = try decodeValue(depth: depth + 1)
                        guard case .string(let key) = keyValue else {
                            throw HAPDataStreamError.invalidPayload("HDS dictionary key is not a string")
                        }
                        dictionary[key] = try decodeValue(depth: depth + 1)
                    }
                }
                return .dictionary(dictionary)
            default:
                throw HAPDataStreamError.unsupportedTag(tag)
            }
        }

        private mutating func track(_ value: HDSValue) -> HDSValue {
            tracked.append(value)
            return value
        }

        private func trackedValue(at index: Int) throws -> HDSValue {
            guard index >= 0, index < tracked.count else {
                throw HAPDataStreamError.invalidPayload("HDS back-reference \(index) is out of range")
            }
            return tracked[index]
        }

        private mutating func readByte() throws -> UInt8 {
            guard index < bytes.count else { throw HAPDataStreamError.truncated }
            defer { index += 1 }
            return bytes[index]
        }

        private mutating func readBytes(_ count: Int) throws -> [UInt8] {
            guard count >= 0, index + count <= bytes.count else { throw HAPDataStreamError.truncated }
            defer { index += count }
            return Array(bytes[index..<(index + count)])
        }

        private mutating func readData(length: Int) throws -> Data {
            guard length >= 0, index + length <= bytes.count else { throw HAPDataStreamError.truncated }
            defer { index += length }
            return Data(bytes[index..<(index + length)])
        }

        private mutating func readString(length: Int) throws -> String {
            let data = try readData(length: length)
            guard let string = String(data: data, encoding: .utf8) else {
                throw HAPDataStreamError.invalidPayload("HDS string is not valid UTF-8")
            }
            return string
        }

        private mutating func readNullTerminatedString() throws -> String {
            guard let end = bytes[index...].firstIndex(of: 0x00) else {
                throw HAPDataStreamError.truncated
            }
            let data = Data(bytes[index..<end])
            index = end + 1
            guard let string = String(data: data, encoding: .utf8) else {
                throw HAPDataStreamError.invalidPayload("HDS string is not valid UTF-8")
            }
            return string
        }

        private mutating func readTerminatedData() throws -> Data {
            guard let end = bytes[index...].firstIndex(of: 0x03) else {
                throw HAPDataStreamError.truncated
            }
            let data = Data(bytes[index..<end])
            index = end + 1
            return data
        }

        private mutating func readUnsigned<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let byteCount = MemoryLayout<T>.size
            guard index + byteCount <= bytes.count else { throw HAPDataStreamError.truncated }
            var value: T = 0
            for offset in 0..<byteCount {
                value |= T(bytes[index + offset]) << T(offset * 8)
            }
            index += byteCount
            return value
        }
    }
}

// MARK: - HDS messages

public enum HDSMessageType: Int, Sendable, Equatable {
    case event = 1
    case request = 2
    case response = 3
}

/// HDS header status codes.
public enum HDSStatus: Int64, Sendable, Equatable, CaseIterable {
    case success = 0
    case outOfMemory = 1
    case timeout = 2
    case headerError = 3
    case payloadError = 4
    case missingProtocol = 5
    case protocolSpecificError = 6
}

/// Protocol-specific `dataSend.close` reasons (and the body `status` of protocol-error responses).
public enum HDSCloseReason: Int64, Sendable, Equatable, CaseIterable {
    case normal = 0
    case notAllowed = 1
    case busy = 2
    case cancelled = 3
    case unsupported = 4
    case unexpectedFailure = 5
    case timeout = 6
    case badData = 7
    case protocolError = 8
    case invalidConfiguration = 9
}

/// Well-known HDS protocol names.
public enum HDSProtocolName {
    public static let control = "control"
    public static let targetControl = "targetControl"
    public static let dataSend = "dataSend"
}

/// Well-known HDS topics.
public enum HDSTopic {
    public static let hello = "hello"
    public static let whoami = "whoami"
    public static let open = "open"
    public static let data = "data"
    public static let ack = "ack"
    public static let close = "close"
}

/// One HomeKit Data Stream message: an OPACK header dictionary followed by an OPACK body.
///
/// On the wire, the plaintext payload of an HDS frame is
/// `[1-byte header length][OPACK header dictionary][OPACK body]`.
/// The header holds `protocol` plus `event` (events), or `request`/`id` (requests), or
/// `response`/`id`/`status` (responses).
public struct HDSMessage: Sendable, Equatable {
    public var type: HDSMessageType
    /// HDS protocol name (`"control"`, `"dataSend"`, ...).
    public var protocolName: String
    /// Event, request or response name (`"hello"`, `"open"`, `"data"`, ...).
    public var topic: String
    public var id: UInt64?
    public var status: HDSStatus?
    /// Message body; normally a dictionary.
    public var body: HDSValue

    public init(
        type: HDSMessageType,
        protocolName: String,
        topic: String,
        id: UInt64? = nil,
        status: HDSStatus? = nil,
        body: HDSValue = .dictionary([:])
    ) {
        self.type = type
        self.protocolName = protocolName
        self.topic = topic
        self.id = id
        self.status = status
        self.body = body
    }

    public static func event(protocolName: String, topic: String, body: HDSValue = .dictionary([:])) -> HDSMessage {
        HDSMessage(type: .event, protocolName: protocolName, topic: topic, body: body)
    }

    public static func request(protocolName: String, topic: String, id: UInt64, body: HDSValue = .dictionary([:])) -> HDSMessage {
        HDSMessage(type: .request, protocolName: protocolName, topic: topic, id: id, body: body)
    }

    public static func response(
        protocolName: String,
        topic: String,
        id: UInt64,
        status: HDSStatus = .success,
        body: HDSValue = .dictionary([:])
    ) -> HDSMessage {
        HDSMessage(type: .response, protocolName: protocolName, topic: topic, id: id, status: status, body: body)
    }

    /// Header dictionary in wire form.
    public var headerValue: HDSValue {
        var header: [String: HDSValue] = [
            "protocol": .string(protocolName),
        ]
        switch type {
        case .event:
            header["event"] = .string(topic)
        case .request:
            header["request"] = .string(topic)
            header["id"] = .int(Int64(bitPattern: id ?? 0))
        case .response:
            header["response"] = .string(topic)
            header["id"] = .int(Int64(bitPattern: id ?? 0))
            header["status"] = .int((status ?? .success).rawValue)
        }
        return .dictionary(header)
    }

    /// Encodes the plaintext frame payload `[header length][header][body]`.
    public var encodedPayload: Data {
        let header = HDSCodec.encode(headerValue)
        let bodyBytes = HDSCodec.encode(body)
        precondition(header.count <= 255, "HDS header exceeds 255 bytes")
        var payload = Data()
        payload.reserveCapacity(1 + header.count + bodyBytes.count)
        payload.append(UInt8(header.count))
        payload.append(header)
        payload.append(bodyBytes)
        return payload
    }

    /// Decodes a plaintext HDS frame payload.
    public init(decodingPayload payload: Data) throws {
        let bytes = Array(payload)
        guard let headerLength = bytes.first else {
            throw HAPDataStreamError.invalidPayload("empty HDS payload")
        }
        guard Int(headerLength) <= bytes.count - 1 else {
            throw HAPDataStreamError.invalidPayload("HDS header length exceeds payload")
        }
        let headerData = Data(bytes[1..<(1 + Int(headerLength))])
        let bodyData = Data(bytes[(1 + Int(headerLength))...])
        let decodedHeader = try HDSCodec.decode(headerData)
        guard let header = decodedHeader.dictionaryValue,
              let protocolName = header["protocol"]?.stringValue else {
            throw HAPDataStreamError.invalidPayload("HDS header is not a dictionary with a protocol")
        }
        let body = try HDSCodec.decode(bodyData)

        if let event = header["event"]?.stringValue {
            self.init(type: .event, protocolName: protocolName, topic: event, body: body)
        } else if let request = header["request"]?.stringValue, let id = header["id"]?.intValue {
            self.init(type: .request, protocolName: protocolName, topic: request, id: UInt64(bitPattern: id), body: body)
        } else if let response = header["response"]?.stringValue, let id = header["id"]?.intValue {
            let statusValue = header["status"]?.intValue
            let status = statusValue.flatMap { HDSStatus(rawValue: $0) }
            self.init(
                type: .response,
                protocolName: protocolName,
                topic: response,
                id: UInt64(bitPattern: id),
                status: status ?? .success,
                body: body
            )
        } else {
            throw HAPDataStreamError.invalidPayload("HDS header is neither an event, request nor response")
        }
    }
}

// MARK: - HDS frame layer

/// Key material for one HomeKit Data Stream connection.
///
/// Derived from the HAP Pair Verify shared secret and the two 32-byte salts exchanged in
/// `SetupDataStreamTransport`:
///
///     salt = controllerKeySalt || accessoryKeySalt
///     accessoryToControllerKey = HKDF-SHA512(sharedSecret, salt, "HDS-Read-Encryption-Key", 32)
///     controllerToAccessoryKey = HKDF-SHA512(sharedSecret, salt, "HDS-Write-Encryption-Key", 32)
public struct HDSKeyMaterial: Sendable, Equatable {
    public static let accessoryToControllerInfo = Data("HDS-Read-Encryption-Key".utf8)
    public static let controllerToAccessoryInfo = Data("HDS-Write-Encryption-Key".utf8)

    /// Key for frames sent by the accessory and decrypted by the controller.
    public let accessoryToControllerKey: Data
    /// Key for frames sent by the controller and decrypted by the accessory.
    public let controllerToAccessoryKey: Data
    public let controllerKeySalt: Data
    public let accessoryKeySalt: Data

    public init(
        accessoryToControllerKey: Data,
        controllerToAccessoryKey: Data,
        controllerKeySalt: Data,
        accessoryKeySalt: Data
    ) {
        self.accessoryToControllerKey = accessoryToControllerKey
        self.controllerToAccessoryKey = controllerToAccessoryKey
        self.controllerKeySalt = controllerKeySalt
        self.accessoryKeySalt = accessoryKeySalt
    }

    public static func derive(
        hapSharedSecret: Data,
        controllerKeySalt: Data,
        accessoryKeySalt: Data
    ) throws -> HDSKeyMaterial {
        guard hapSharedSecret.count == 32 else { throw HAPDataStreamError.invalidKeyLength }
        guard controllerKeySalt.count == 32, accessoryKeySalt.count == 32 else {
            throw HAPDataStreamError.invalidSaltLength
        }
        let salt = controllerKeySalt + accessoryKeySalt
        let readKey = HAPCrypto.hkdfSHA512(
            inputKey: hapSharedSecret, salt: salt, info: accessoryToControllerInfo, outputByteCount: 32
        )
        let writeKey = HAPCrypto.hkdfSHA512(
            inputKey: hapSharedSecret, salt: salt, info: controllerToAccessoryInfo, outputByteCount: 32
        )
        return HDSKeyMaterial(
            accessoryToControllerKey: readKey,
            controllerToAccessoryKey: writeKey,
            controllerKeySalt: controllerKeySalt,
            accessoryKeySalt: accessoryKeySalt
        )
    }
}

/// HDS binary frame codec.
///
/// Frame layout:
///
///     [1-byte payload type = 1][3-byte big-endian plaintext length][ciphertext][16-byte Poly1305 tag]
///
/// The ciphertext is ChaCha20-Poly1305 over the plaintext payload, with the 4-byte frame header as
/// additional authenticated data and a 96-bit nonce of four zero bytes followed by the 64-bit
/// little-endian frame counter. Each direction has its own key and counter, both starting at zero.
public enum HDSFrameCodec {
    public static let payloadType: UInt8 = 1
    public static let headerLength = 4
    public static let tagLength = 16
    /// Maximum plaintext payload length accepted on the wire (20-bit limit used by the reference
    /// implementation, although the 3-byte length field could express more).
    public static let maxPayloadLength = 0xFF_FFFF & 0xF_FFFF
    public static let maxFrameLength = headerLength + maxPayloadLength + tagLength

    public static func encodeFrame(payload: Data, key: Data, counter: UInt64) throws -> Data {
        guard payload.count <= maxPayloadLength else { throw HAPDataStreamError.frameTooLarge(payload.count) }
        guard key.count == 32 else { throw HAPDataStreamError.invalidKeyLength }
        let header = frameHeader(payloadLength: payload.count)
        let nonce = HAPCrypto.frameNonce(counter: counter)
        let sealed = try HAPCrypto.chacha20Poly1305Seal(key: key, nonce: nonce, plaintext: payload, aad: header)
        guard sealed.count == payload.count + tagLength else { throw HAPDataStreamError.authenticationFailed }
        return header + sealed
    }

    /// Decrypts one raw frame. `header` is the 4-byte wire header (used as AAD).
    public static func decryptFrame(
        payloadType: UInt8,
        payloadLength: Int,
        header: Data,
        ciphertextAndTag: Data,
        key: Data,
        counter: UInt64
    ) throws -> Data {
        guard payloadType == Self.payloadType else { throw HAPDataStreamError.invalidFrameType(payloadType) }
        guard payloadLength <= maxPayloadLength else { throw HAPDataStreamError.frameTooLarge(payloadLength) }
        guard ciphertextAndTag.count == payloadLength + tagLength else { throw HAPDataStreamError.truncated }
        guard key.count == 32 else { throw HAPDataStreamError.invalidKeyLength }
        do {
            return try HAPCrypto.chacha20Poly1305Open(
                key: key,
                nonce: HAPCrypto.frameNonce(counter: counter),
                ciphertextAndTag: ciphertextAndTag,
                aad: header
            )
        } catch {
            throw HAPDataStreamError.authenticationFailed
        }
    }

    public static func frameHeader(payloadLength: Int) -> Data {
        Data([
            payloadType,
            UInt8((payloadLength >> 16) & 0xFF),
            UInt8((payloadLength >> 8) & 0xFF),
            UInt8(payloadLength & 0xFF),
        ])
    }

    /// Parses a 4-byte frame header into payload type and plaintext length.
    public static func parseFrameHeader(_ header: Data) throws -> (payloadType: UInt8, payloadLength: Int) {
        let bytes = Array(header)
        guard bytes.count == headerLength else { throw HAPDataStreamError.truncated }
        let length = (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard length <= maxPayloadLength else { throw HAPDataStreamError.frameTooLarge(length) }
        return (bytes[0], length)
    }
}

/// One framed (still encrypted) HDS frame extracted from a TCP byte stream.
public struct HDSRawFrame: Sendable, Equatable {
    public let payloadType: UInt8
    public let payloadLength: Int
    /// The 4-byte frame header, which is also the AEAD additional authenticated data.
    public let header: Data
    /// Ciphertext followed by the 16-byte Poly1305 tag.
    public let ciphertextAndTag: Data

    public init(payloadType: UInt8, payloadLength: Int, header: Data, ciphertextAndTag: Data) {
        self.payloadType = payloadType
        self.payloadLength = payloadLength
        self.header = header
        self.ciphertextAndTag = ciphertextAndTag
    }
}

/// Incremental reassembly of HDS frames from a TCP byte stream.
public struct HDSFrameBuffer: Sendable {
    private var bytes: [UInt8] = []

    public init() {}

    public var bufferedByteCount: Int { bytes.count }

    public mutating func append(_ data: Data) {
        guard !data.isEmpty else { return }
        bytes.append(contentsOf: data)
    }

    /// Removes and returns the next complete frame, or nil when more bytes are needed.
    ///
    /// - Throws: ``HAPDataStreamError/frameTooLarge(_:)`` when the header announces a payload
    ///   larger than ``HDSFrameCodec/maxPayloadLength``.
    public mutating func nextFrame() throws -> HDSRawFrame? {
        guard bytes.count >= HDSFrameCodec.headerLength else { return nil }
        let payloadType = bytes[0]
        let payloadLength = (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
        guard payloadLength <= HDSFrameCodec.maxPayloadLength else {
            throw HAPDataStreamError.frameTooLarge(payloadLength)
        }
        let totalLength = HDSFrameCodec.headerLength + payloadLength + HDSFrameCodec.tagLength
        guard bytes.count >= totalLength else { return nil }
        let header = Data(bytes[0..<HDSFrameCodec.headerLength])
        let body = Data(bytes[HDSFrameCodec.headerLength..<totalLength])
        bytes.removeFirst(totalLength)
        return HDSRawFrame(
            payloadType: payloadType,
            payloadLength: payloadLength,
            header: header,
            ciphertextAndTag: body
        )
    }
}

// MARK: - Setup Data Stream Transport TLV

/// Write value of `Setup Data Stream Transport` (HAP characteristic `0x131`).
///
/// TLV8 layout (`SetupDataStreamSessionTypes`):
/// - `1` Session Command Type (`0` = Start Session)
/// - `2` Transport Type (`0` = HomeKit Data Stream over TCP)
/// - `3` Controller Key Salt (32 bytes)
public struct HAPDataStreamSetupRequest: Sendable, Equatable {
    public enum Command: UInt8, Sendable, Equatable {
        case startSession = 0
    }

    public static let transportTypeHomeKitDataStream: UInt8 = 0
    public static let keySaltLength = 32

    public var command: Command
    public var transportType: UInt8
    public var controllerKeySalt: Data

    public init(
        command: Command = .startSession,
        transportType: UInt8 = HAPDataStreamSetupRequest.transportTypeHomeKitDataStream,
        controllerKeySalt: Data
    ) {
        self.command = command
        self.transportType = transportType
        self.controllerKeySalt = controllerKeySalt
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(command.rawValue)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(transportType)),
            TLV8.Item(type: 0x03, value: controllerKeySalt),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HAPDataStreamSetupRequest {
        let tlv = try HKSVTLV.decode(data)
        let commandRaw = try HKSVTLV.requireUInt8(tlv, 0x01, "Setup Data Stream Transport.Session Command")
        guard let command = Command(rawValue: commandRaw) else {
            throw HKSV2TLVError.invalidValue(field: "Setup Data Stream Transport.Session Command", value: "\(commandRaw)")
        }
        let transportType = try HKSVTLV.requireUInt8(tlv, 0x02, "Setup Data Stream Transport.Transport Type")
        let salt = try HKSVTLV.requireData(tlv, 0x03, "Setup Data Stream Transport.Controller Key Salt")
        guard salt.count == keySaltLength else {
            throw HKSV2TLVError.invalidFieldLength(
                field: "Setup Data Stream Transport.Controller Key Salt", expected: "32", actual: salt.count
            )
        }
        return HAPDataStreamSetupRequest(command: command, transportType: transportType, controllerKeySalt: salt)
    }
}

/// Status in the `Setup Data Stream Transport` write response.
public enum HAPDataStreamSetupStatus: UInt8, Sendable, Equatable {
    case success = 0
    case genericError = 1
    case busy = 2
}

/// Write response of `Setup Data Stream Transport`.
///
/// TLV8 layout:
/// - `1` Status (`0` success, `1` generic error, `2` busy)
/// - `2` Transport Type Session Parameters: nested TLV with `{ 1: TCP listening port (uint16 LE) }`
/// - `3` Accessory Key Salt (32 bytes)
public struct HAPDataStreamSetupResponse: Sendable, Equatable {
    public var status: HAPDataStreamSetupStatus
    public var listeningPort: UInt16?
    public var accessoryKeySalt: Data?

    public init(status: HAPDataStreamSetupStatus, listeningPort: UInt16? = nil, accessoryKeySalt: Data? = nil) {
        self.status = status
        self.listeningPort = listeningPort
        self.accessoryKeySalt = accessoryKeySalt
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [TLV8.Item(type: 0x01, value: HKSVTLV.uint8(status.rawValue))]
        if let listeningPort {
            let parameters = TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.uint16LE(listeningPort))]).encoded
            items.append(TLV8.Item(type: 0x02, value: parameters))
        }
        if let accessoryKeySalt {
            items.append(TLV8.Item(type: 0x03, value: accessoryKeySalt))
        }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HAPDataStreamSetupResponse {
        let tlv = try HKSVTLV.decode(data)
        let statusRaw = try HKSVTLV.requireUInt8(tlv, 0x01, "Setup Data Stream Transport Response.Status")
        guard let status = HAPDataStreamSetupStatus(rawValue: statusRaw) else {
            throw HKSV2TLVError.invalidValue(field: "Setup Data Stream Transport Response.Status", value: "\(statusRaw)")
        }
        var port: UInt16?
        if let parametersData = tlv.value(ofType: 0x02) {
            let parameters = try HKSVTLV.decode(parametersData)
            port = try HKSVTLV.requireUInt16LE(parameters, 0x01, "Transport Session Parameters.TCP Listening Port")
        }
        var salt: Data?
        if let saltData = tlv.value(ofType: 0x03) {
            guard saltData.count == HAPDataStreamSetupRequest.keySaltLength else {
                throw HKSV2TLVError.invalidFieldLength(
                    field: "Setup Data Stream Transport Response.Accessory Key Salt", expected: "32", actual: saltData.count
                )
            }
            salt = saltData
        }
        return HAPDataStreamSetupResponse(status: status, listeningPort: port, accessoryKeySalt: salt)
    }
}
