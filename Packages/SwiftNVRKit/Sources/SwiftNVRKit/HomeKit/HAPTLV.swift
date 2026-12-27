import Foundation

/// Errors thrown while encoding or decoding HAP TLV8 payloads (camera configuration, HDS setup).
public enum HAPTLVError: Error, Equatable, Sendable {
    case malformedTLV(String)
    case missingField(String)
    case invalidFieldLength(field: String, expected: String, actual: Int)
    case invalidValue(field: String, value: String)
    case invalidUTF8(field: String)
}

/// Conversions between Swift values and HAP TLV8 items.
///
/// HAP integers inside TLV8 values are little-endian; booleans are a single byte (`0`/`1`); lists
/// of the same TLV type are separated by an empty item of type `0x00` (list delimiter).
public enum HAPTLV {
    // MARK: Encoding primitives

    public static func uint8(_ value: UInt8) -> Data {
        Data([value])
    }

    public static func uint16LE(_ value: UInt16) -> Data {
        littleEndian(value)
    }

    public static func uint32LE(_ value: UInt32) -> Data {
        littleEndian(value)
    }

    public static func uint64LE(_ value: UInt64) -> Data {
        littleEndian(value)
    }

    public static func bool(_ value: Bool) -> Data {
        Data([value ? 1 : 0])
    }

    public static func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0) }
    }

    /// Items of a repeated (list) TLV field at the current TLV level: one item of `type` per
    /// entry with a zero-length type-0 list delimiter between consecutive entries. An empty list
    /// is a single zero-length item of `type`, matching the reference HAP encoder.
    public static func listItems(_ type: UInt8, _ values: [Data]) -> [TLV8.Item] {
        guard !values.isEmpty else { return [TLV8.Item(type: type, value: Data())] }
        var items: [TLV8.Item] = []
        items.reserveCapacity(values.count * 2 - 1)
        for (index, value) in values.enumerated() {
            if index > 0 {
                items.append(TLV8.Item(type: 0x00, value: Data()))
            }
            items.append(TLV8.Item(type: type, value: value))
        }
        return items
    }

    /// Encodes a repeated TLV list as TLV8 items with a zero-length separator between entries.
    public static func list(_ type: UInt8, _ values: [Data]) -> Data {
        TLV8.encode(listItems(type, values))
    }

    // MARK: Decoding primitives

    public static func decode(_ data: Data) throws -> TLV8 {
        do {
            return try TLV8(data: data)
        } catch {
            throw HAPTLVError.malformedTLV("TLV8 data is truncated")
        }
    }

    public static func requireData(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Data {
        guard let value = tlv.value(ofType: type) else { throw HAPTLVError.missingField(field) }
        return value
    }

    public static func requireUInt8(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt8 {
        let data = try requireData(tlv, type, field)
        guard data.count == 1, let byte = data.first else {
            throw HAPTLVError.invalidFieldLength(field: field, expected: "1", actual: data.count)
        }
        return byte
    }

    public static func optionalUInt8(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt8? {
        guard tlv.contains(type: type) else { return nil }
        return try requireUInt8(tlv, type, field)
    }

    public static func requireUInt16LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt16 {
        let data = try requireData(tlv, type, field)
        guard data.count == 2 else {
            throw HAPTLVError.invalidFieldLength(field: field, expected: "2", actual: data.count)
        }
        return littleEndian(UInt16.self, data)
    }

    public static func requireUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32 {
        let data = try requireData(tlv, type, field)
        guard data.count == 4 else {
            throw HAPTLVError.invalidFieldLength(field: field, expected: "4", actual: data.count)
        }
        return littleEndian(UInt32.self, data)
    }

    public static func optionalUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32? {
        guard tlv.contains(type: type) else { return nil }
        return try requireUInt32LE(tlv, type, field)
    }

    public static func requireUInt64LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt64 {
        let data = try requireData(tlv, type, field)
        guard data.count == 8 else {
            throw HAPTLVError.invalidFieldLength(field: field, expected: "8", actual: data.count)
        }
        return littleEndian(UInt64.self, data)
    }

    public static func optionalUInt64LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt64? {
        guard tlv.contains(type: type) else { return nil }
        return try requireUInt64LE(tlv, type, field)
    }

    public static func requireBool(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Bool {
        let byte = try requireUInt8(tlv, type, field)
        guard byte == 0 || byte == 1 else {
            throw HAPTLVError.invalidValue(field: field, value: "\(byte)")
        }
        return byte == 1
    }

    public static func requireString(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> String {
        let data = try requireData(tlv, type, field)
        guard let string = String(data: data, encoding: .utf8) else {
            throw HAPTLVError.invalidUTF8(field: field)
        }
        return string
    }

    public static func littleEndian<T: FixedWidthInteger>(_ type: T.Type, _ data: Data) -> T {
        var value: T = 0
        let byteCount = MemoryLayout<T>.size
        guard data.count >= byteCount else { return 0 }
        _ = withUnsafeMutableBytes(of: &value) { destination in
            data.copyBytes(to: destination, count: byteCount)
        }
        return T(littleEndian: value)
    }
}

/// Conversion between `UUID` values and the 16 raw bytes carried in HAP data/TLV fields.
public enum HAPUUIDBytes {
    public static let byteCount = 16

    public static func data(from uuid: UUID) -> Data {
        var raw = uuid.uuid
        return withUnsafeBytes(of: &raw) { Data($0) }
    }

    public static func uuid(from data: Data) -> UUID? {
        guard data.count == byteCount else { return nil }
        let bytes = [UInt8](data)
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }

    public static func requireUUID(_ data: Data, field: String) throws -> UUID {
        guard let uuid = uuid(from: data) else {
            throw HAPTLVError.invalidFieldLength(field: field, expected: "16", actual: data.count)
        }
        return uuid
    }
}
