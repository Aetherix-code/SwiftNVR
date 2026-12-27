import Foundation

/// A TLV8 value as used throughout the HomeKit Accessory Protocol (pair setup, pair verify,
/// `/pairings`, and the TLV8-encoded camera characteristics).
///
/// Wire format of a single item: one byte type, one byte length, then `length` value bytes.
/// Values longer than 255 bytes are fragmented into consecutive TLVs of the same type, each
/// carrying at most 255 bytes. When decoding, consecutive fragments of the same type are joined
/// again as long as every fragment except the last one is exactly 255 bytes long. A zero-length
/// item therefore always starts a new item, which makes it usable as a list delimiter
/// (type `0xFF` for `/pairings`, type `0x00` inside the nested camera TLVs).
public struct TLV8: Sendable, Equatable {
    /// Maximum number of value bytes carried by one wire fragment.
    public static let maximumFragmentLength = 255

    /// One logical TLV item (possibly reassembled from several wire fragments).
    public struct Item: Sendable, Equatable {
        public var type: UInt8
        public var value: Data

        public init(type: UInt8, value: Data = Data()) {
            self.type = type
            self.value = value
        }

        public init(type: UInt8, byte: UInt8) {
            self.type = type
            self.value = Data([byte])
        }

        public init(type: UInt8, string: String) {
            self.type = type
            self.value = Data(string.utf8)
        }
    }

    public var items: [Item]

    public init(items: [Item] = []) {
        self.items = items
    }

    public init(_ items: [Item]) {
        self.items = items
    }

    // MARK: - Encoding

    /// Encodes the items, fragmenting any value longer than 255 bytes.
    public var encoded: Data {
        Self.encode(items)
    }

    /// Encodes a list of logical items into TLV8 wire bytes.
    public static func encode(_ items: [Item]) -> Data {
        var data = Data()
        for item in items {
            if item.value.isEmpty {
                data.append(item.type)
                data.append(0)
                continue
            }
            var offset = item.value.startIndex
            let end = item.value.endIndex
            while offset < end {
                let remaining = item.value.distance(from: offset, to: end)
                let chunkLength = min(remaining, maximumFragmentLength)
                let chunkEnd = item.value.index(offset, offsetBy: chunkLength)
                data.append(item.type)
                data.append(UInt8(chunkLength))
                data.append(item.value[offset..<chunkEnd])
                offset = chunkEnd
            }
        }
        return data
    }

    // MARK: - Decoding

    /// Decodes TLV8 wire bytes.
    ///
    /// - Throws: ``TLV8Error/truncated`` when a header or value extends past the end of the data.
    public init(data: Data) throws {
        self = try Self.decode(data)
    }

    /// Decodes TLV8 wire bytes into logical items.
    public static func decode(_ data: Data) throws -> TLV8 {
        let bytes = [UInt8](data)
        var items: [Item] = []
        var index = 0
        var previousFragmentWasFull = false

        while index < bytes.count {
            guard index + 2 <= bytes.count else { throw TLV8Error.truncated }
            let type = bytes[index]
            let length = Int(bytes[index + 1])
            index += 2
            guard index + length <= bytes.count else { throw TLV8Error.truncated }
            let fragment = Data(bytes[index..<(index + length)])
            index += length

            if length > 0,
               previousFragmentWasFull,
               let lastIndex = items.indices.last,
               items[lastIndex].type == type {
                items[lastIndex].value.append(fragment)
            } else {
                items.append(Item(type: type, value: fragment))
            }
            previousFragmentWasFull = length == maximumFragmentLength
        }
        return TLV8(items: items)
    }

    // MARK: - Lookup

    /// The value of the first item with the given type, if any.
    public func value(ofType type: UInt8) -> Data? {
        items.first(where: { $0.type == type })?.value
    }

    /// The single-byte value of the first item with the given type.
    public func byte(ofType type: UInt8) -> UInt8? {
        guard let value = value(ofType: type), value.count == 1 else { return nil }
        return value[value.startIndex]
    }

    /// The UTF-8 string value of the first item with the given type.
    public func string(ofType type: UInt8) -> String? {
        guard let value = value(ofType: type) else { return nil }
        return String(data: value, encoding: .utf8)
    }

    /// All non-empty values of items with the given type, in order.
    public func values(ofType type: UInt8) -> [Data] {
        items.filter { $0.type == type && !$0.value.isEmpty }.map(\.value)
    }

    public func contains(type: UInt8) -> Bool {
        items.contains(where: { $0.type == type })
    }

    // MARK: - Mutation

    /// Replaces the first item of `type` (and drops any further items of that type), or appends one.
    public mutating func set(_ type: UInt8, _ value: Data) {
        items.removeAll(where: { $0.type == type })
        items.append(Item(type: type, value: value))
    }

    public mutating func set(_ type: UInt8, byte: UInt8) {
        set(type, Data([byte]))
    }

    public mutating func set(_ type: UInt8, string: String) {
        set(type, Data(string.utf8))
    }

    /// Appends an item without touching existing items of the same type.
    public mutating func append(_ type: UInt8, _ value: Data) {
        items.append(Item(type: type, value: value))
    }

    public mutating func append(_ type: UInt8, byte: UInt8) {
        items.append(Item(type: type, value: Data([byte])))
    }
}

public enum TLV8Error: Error, Equatable, Sendable {
    /// A TLV header or body runs past the end of the buffer.
    case truncated
}

// MARK: - HAP constants

/// HAP TLV type values (HAP specification, "TLV Values").
public enum HAPTLVType {
    public static let method: UInt8 = 0x00
    public static let identifier: UInt8 = 0x01
    public static let salt: UInt8 = 0x02
    public static let publicKey: UInt8 = 0x03
    public static let proof: UInt8 = 0x04
    public static let encryptedData: UInt8 = 0x05
    public static let state: UInt8 = 0x06
    public static let error: UInt8 = 0x07
    public static let retryDelay: UInt8 = 0x08
    public static let certificate: UInt8 = 0x09
    public static let signature: UInt8 = 0x0A
    public static let permissions: UInt8 = 0x0B
    public static let fragmentData: UInt8 = 0x0C
    public static let fragmentLast: UInt8 = 0x0D
    public static let sessionID: UInt8 = 0x0E
    public static let flags: UInt8 = 0x13
    public static let separator: UInt8 = 0xFF
}

/// HAP pairing methods (TLV type `kTLVType_Method`).
public enum HAPPairingMethod: UInt8, Sendable, Equatable {
    case pairSetup = 0
    case pairSetupWithAuth = 1
    case pairVerify = 2
    case addPairing = 3
    case removePairing = 4
    case listPairings = 5
}

/// HAP pairing error codes (TLV type `kTLVType_Error`).
public enum HAPPairingErrorCode: UInt8, Sendable, Equatable {
    case unknown = 0x01
    case authentication = 0x02
    case backoff = 0x03
    case maxPeers = 0x04
    case maxTries = 0x05
    case unavailable = 0x06
    case busy = 0x07
}

extension TLV8 {
    /// `kTLVType_State` + `kTLVType_Error`.
    public static func pairingError(state: UInt8, _ error: HAPPairingErrorCode) -> Data {
        TLV8([
            Item(type: HAPTLVType.state, value: Data([state])),
            Item(type: HAPTLVType.error, value: Data([error.rawValue])),
        ]).encoded
    }

    /// `kTLVType_State` only.
    public static func pairingState(_ state: UInt8) -> Data {
        TLV8([Item(type: HAPTLVType.state, value: Data([state]))]).encoded
    }
}
