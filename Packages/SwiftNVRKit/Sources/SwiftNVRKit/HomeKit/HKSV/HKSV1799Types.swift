import Foundation

// MARK: - Errors

/// Errors thrown while encoding or decoding HKSV 17.99 (new HKSV) TLV8 payloads.
public enum HKSV1799Error: Error, Equatable, Sendable {
    case malformedTLV(String)
    case missingField(String)
    case invalidFieldLength(field: String, expected: String, actual: Int)
    case invalidValue(field: String, value: String)
    case invalidUTF8(field: String)
}

// MARK: - Identifiers

/// HAP service and characteristic UUIDs for the HKSV 17.99 (new HKSV) model.
///
/// All types use the Apple HAP suffix `-0000-1000-8000-0026BB765291`.
/// Short types follow the existing `HAPServiceType` / `HAPCharacteristicType` convention
/// (uppercase hex without leading zeros); full UUIDs are built with `HAPUUID.full`.
public enum HKSV1799Identifiers {
    public static let versionString = "17.99"
    public static let capabilitiesVersion: UInt8 = 1
    public static let cameraZonesVersion: UInt8 = 2
    /// RTP payload type for video streams in multi-tier setups.
    public static let videoPayloadType: UInt8 = 99
    /// RTP payload type for audio streams in multi-tier setups.
    public static let audioPayloadType: UInt8 = 110

    public enum Services {
        /// Camera Capabilities (characteristic `00008011`).
        public static let cameraCapabilities: UUID = UUID(uuidString: HAPUUID.full("8010"))!
        /// Camera Multi-Tier RTP Stream Management (Setup Endpoints, tiers, RTP Streaming Control).
        public static let cameraMultiTierRTPStreamManagement: UUID = UUID(uuidString: HAPUUID.full("8031"))!
        /// Motion Sensor (Contributing Sensors, Motion Enabled).
        public static let motionSensor: UUID = UUID(uuidString: HAPUUID.full("85"))!
        /// Camera Motion Zones (characteristic `00008022`).
        public static let cameraMotionZones: UUID = UUID(uuidString: HAPUUID.full("8021"))!
        /// Camera Buffer Management (buffer upload, events, publishing point, activity).
        public static let cameraBufferManagement: UUID = UUID(uuidString: HAPUUID.full("8000"))!
        /// Camera Multi-Tier WebRTC Stream Management (solicit, answer, control, reoffer, update).
        public static let cameraMultiTierWebRTCStreamManagement: UUID = UUID(uuidString: HAPUUID.full("8033"))!
        /// Camera Recording Management (Active, Recording Audio Active).
        public static let cameraRecordingManagement: UUID = UUID(uuidString: HAPUUID.full("204"))!
        /// Camera Key Management (Camera Key, Camera Key ID).
        public static let cameraKeyManagement: UUID = UUID(uuidString: HAPUUID.full("8050"))!
        /// Camera Client Certificate Management (CSR, certificate, status).
        public static let cameraClientCertificateManagement: UUID = UUID(uuidString: HAPUUID.full("8080"))!
    }

    public enum Characteristics {
        /// Camera Capabilities, TLV8 (service `00008010`).
        public static let cameraCapabilities: UUID = UUID(uuidString: HAPUUID.full("8011"))!
        /// Setup Endpoints (service `00008032`); the characteristic itself is the
        /// classic `00000118` type, shared with `CameraRTPStreamManagement`.
        public static let setupEndpoints: UUID = UUID(uuidString: HAPUUID.full("118"))!
        /// Supported Video Stream Tiers, RTP (service `00008032`).
        public static let supportedVideoStreamTiersRTP: UUID = UUID(uuidString: HAPUUID.full("8043"))!
        /// Supported Audio Stream Tiers, RTP (service `00008032`).
        public static let supportedAudioStreamTiersRTP: UUID = UUID(uuidString: HAPUUID.full("8044"))!
        /// RTP Streaming Control (service `00008032`).
        public static let rtpStreamingControl: UUID = UUID(uuidString: HAPUUID.full("8045"))!
        /// Solicit Offer, WebRTC (service `00008031`).
        public static let solicitOffer: UUID = UUID(uuidString: HAPUUID.full("8053"))!
        /// Provide Answer, WebRTC (service `00008031`).
        public static let provideAnswer: UUID = UUID(uuidString: HAPUUID.full("8054"))!
        /// Streaming Control, WebRTC (service `00008031`).
        public static let webrtcStreamingControl: UUID = UUID(uuidString: HAPUUID.full("8056"))!
        /// Number of Active Sessions, WebRTC, plain uint8 (service `00008031`).
        public static let numberOfActiveSessions: UUID = UUID(uuidString: HAPUUID.full("8057"))!
        /// Reoffer, WebRTC (service `00008031`).
        public static let reoffer: UUID = UUID(uuidString: HAPUUID.full("8058"))!
        /// Supported Video Stream Tiers, WebRTC (service `00008031`). Byte-identical to RTP variant.
        public static let supportedVideoStreamTiersWebRTC: UUID = UUID(uuidString: HAPUUID.full("8059"))!
        /// Supported Audio Stream Tiers, WebRTC (service `00008031`). Byte-identical to RTP variant.
        public static let supportedAudioStreamTiersWebRTC: UUID = UUID(uuidString: HAPUUID.full("805A"))!
        /// Sensor UUID, raw 16-byte data (service `00008033`).
        public static let sensorUUID: UUID = UUID(uuidString: HAPUUID.full("805B"))!
        /// Update Session, WebRTC (service `00008031`).
        public static let updateSession: UUID = UUID(uuidString: HAPUUID.full("805C"))!
        /// Buffer Upload Command, write (service `00008000`).
        public static let bufferUploadCommand: UUID = UUID(uuidString: HAPUUID.full("8013"))!
        /// Buffer Event Command, write (service `00008000`).
        public static let bufferEventCommand: UUID = UUID(uuidString: HAPUUID.full("8014"))!
        /// Buffer Event Sequence Number, plain uint32 (service `00008000`).
        public static let bufferEventSequenceNumber: UUID = UUID(uuidString: HAPUUID.full("8015"))!
        /// Camera Recording Publishing Point (service `00008000`).
        public static let cameraRecordingPublishingPoint: UUID = UUID(uuidString: HAPUUID.full("8016"))!
        /// Buffer Activity Command, write (service `00008000`).
        public static let bufferActivityCommand: UUID = UUID(uuidString: HAPUUID.full("8017"))!
        /// Camera Zones, TLV8 (service `00008021`).
        public static let cameraZones: UUID = UUID(uuidString: HAPUUID.full("8022"))!
        /// Streaming Enabled, plain bool (service `00008033`).
        public static let streamingEnabled: UUID = UUID(uuidString: HAPUUID.full("8041"))!
        /// Camera Key, write (service `00008050`).
        public static let cameraKey: UUID = UUID(uuidString: HAPUUID.full("8051"))!
        /// Camera Key ID (service `00008050`).
        public static let cameraKeyID: UUID = UUID(uuidString: HAPUUID.full("8052"))!
        /// Contributing Sensors, encode-only list (service `00000085`).
        public static let contributingSensors: UUID = UUID(uuidString: HAPUUID.full("8086"))!
        /// Motion Enabled, plain bool (service `00000085`).
        public static let motionEnabled: UUID = UUID(uuidString: HAPUUID.full("8087"))!
        /// Camera Client CSR, write (service `00008080`).
        public static let cameraClientCSR: UUID = UUID(uuidString: HAPUUID.full("8081"))!
        /// Camera Client Certificate, write (service `00008080`).
        public static let cameraClientCertificate: UUID = UUID(uuidString: HAPUUID.full("8082"))!
        /// Camera Client Certificate Status (service `00008080`).
        public static let cameraClientCertificateStatus: UUID = UUID(uuidString: HAPUUID.full("8083"))!
        /// Version string characteristic (`"17.99"`).
        public static let version: UUID = UUID(uuidString: HAPUUID.full("37"))!
        /// Active characteristic (Camera Motion Zones / Camera Recording Management).
        public static let active: UUID = UUID(uuidString: HAPUUID.full("B0"))!
        /// Recording Audio Active characteristic (Camera Recording Management).
        public static let recordingAudioActive: UUID = UUID(uuidString: HAPUUID.full("226"))!
    }
}

/// Namespace for the HKSV 17.99 version constants.
public enum HKSV1799 {
    public static let versionString = HKSV1799Identifiers.versionString
    public static let capabilitiesVersion = HKSV1799Identifiers.capabilitiesVersion
    public static let cameraZonesVersion = HKSV1799Identifiers.cameraZonesVersion
    public static let videoPayloadType = HKSV1799Identifiers.videoPayloadType
    public static let audioPayloadType = HKSV1799Identifiers.audioPayloadType
}

// MARK: - TLV helpers

private enum HKSV1799TLV {
    static let separatorType: UInt8 = 0x00

    static func uint8(_ value: UInt8) -> Data { HAPTLV.uint8(value) }
    static func uint16LE(_ value: UInt16) -> Data { HAPTLV.uint16LE(value) }
    static func uint32LE(_ value: UInt32) -> Data { HAPTLV.uint32LE(value) }
    static func uint64LE(_ value: UInt64) -> Data { HAPTLV.uint64LE(value) }
    static func bool(_ value: Bool) -> Data { HAPTLV.bool(value) }

    static func decode(_ data: Data, field: String) throws -> TLV8 {
        do {
            return try TLV8(data: data)
        } catch {
            throw HKSV1799Error.malformedTLV("\(field): TLV8 data is truncated")
        }
    }

    static func validate(_ tlv: TLV8, allowed: Set<UInt8>, field: String) throws {
        for item in tlv.items {
            if item.type == separatorType {
                guard item.value.isEmpty else {
                    throw HKSV1799Error.malformedTLV("\(field): non-empty type-0 TLV")
                }
                continue
            }
            guard allowed.contains(item.type) else {
                throw HKSV1799Error.malformedTLV("\(field): unexpected TLV type \(item.type)")
            }
        }
    }

    static func singleData(_ tlv: TLV8, _ type: UInt8, _ field: String, required: Bool) throws -> Data? {
        let matching = tlv.items.filter { $0.type == type }
        guard !matching.isEmpty else {
            if required { throw HKSV1799Error.missingField(field) }
            return nil
        }
        guard matching.count == 1 else {
            throw HKSV1799Error.malformedTLV("\(field): duplicate TLV type \(type)")
        }
        return matching[0].value
    }

    static func requireData(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Data {
        try singleData(tlv, type, field, required: true)!
    }

    static func optionalData(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Data? {
        try singleData(tlv, type, field, required: false)
    }

    static func requireUInt8(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt8 {
        let data = try requireData(tlv, type, field)
        guard data.count == 1, let byte = data.first else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "1", actual: data.count)
        }
        return byte
    }

    static func optionalUInt8(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt8? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        guard data.count == 1, let byte = data.first else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "1", actual: data.count)
        }
        return byte
    }

    static func requireUInt16LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt16 {
        let data = try requireData(tlv, type, field)
        guard data.count == 2 else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "2", actual: data.count)
        }
        return HAPTLV.littleEndian(UInt16.self, data)
    }

    static func optionalUInt16LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt16? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        guard data.count == 2 else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "2", actual: data.count)
        }
        return HAPTLV.littleEndian(UInt16.self, data)
    }

    /// HAP TLV integers are variable-length little-endian (1...N bytes,
    /// zero-extended); controllers send e.g. stream tier IDs as one byte.
    static func littleEndianInteger(_ data: Data, maxBytes: Int, field: String) throws -> UInt64 {
        guard !data.isEmpty, data.count <= maxBytes else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "1...\(maxBytes)", actual: data.count)
        }
        var value: UInt64 = 0
        for byte in data.reversed() {
            value = (value << 8) | UInt64(byte)
        }
        return value
    }

    static func requireUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32 {
        let data = try requireData(tlv, type, field)
        return UInt32(try littleEndianInteger(data, maxBytes: 4, field: field))
    }

    static func optionalUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        return UInt32(try littleEndianInteger(data, maxBytes: 4, field: field))
    }

    static func requireUInt64LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt64 {
        let data = try requireData(tlv, type, field)
        return try littleEndianInteger(data, maxBytes: 8, field: field)
    }

    static func optionalUInt64LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt64? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        return try littleEndianInteger(data, maxBytes: 8, field: field)
    }

    /// HAP booleans: any non-zero byte is `true` (the encoder always emits a single `0`/`1` byte).
    static func requireBool(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Bool {
        let data = try requireData(tlv, type, field)
        guard !data.isEmpty else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: ">=1", actual: 0)
        }
        return data.contains { $0 != 0 }
    }

    static func optionalBool(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Bool? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        guard !data.isEmpty else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: ">=1", actual: 0)
        }
        return data.contains { $0 != 0 }
    }

    static func requireString(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> String {
        let data = try requireData(tlv, type, field)
        guard let string = String(data: data, encoding: .utf8) else {
            throw HKSV1799Error.invalidUTF8(field: field)
        }
        return string
    }

    static func optionalString(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> String? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        guard let string = String(data: data, encoding: .utf8) else {
            throw HKSV1799Error.invalidUTF8(field: field)
        }
        return string
    }

    static func requireUUID(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UUID {
        let data = try requireData(tlv, type, field)
        guard let uuid = HAPUUIDBytes.uuid(from: data) else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "16", actual: data.count)
        }
        return uuid
    }

    static func optionalUUID(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UUID? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        guard let uuid = HAPUUIDBytes.uuid(from: data) else {
            throw HKSV1799Error.invalidFieldLength(field: field, expected: "16", actual: data.count)
        }
        return uuid
    }

    /// Decodes an enumerated `u8` field, preserving unknown raw values.
    static func requireEnum<T>(_ tlv: TLV8, _ type: UInt8, _ field: String, _ make: (UInt8) -> T) throws -> T {
        make(try requireUInt8(tlv, type, field))
    }

    static func optionalEnum<T>(
        _ tlv: TLV8, _ type: UInt8, _ field: String, _ make: (UInt8) -> T
    ) throws -> T? {
        guard let raw = try optionalUInt8(tlv, type, field) else { return nil }
        return make(raw)
    }

    static func listItems(_ type: UInt8, _ values: [Data]) -> [TLV8.Item] {
        HAPTLV.listItems(type, values)
    }

    /// Raw values of a repeated field, skipping empty type-0 separators.
    static func listValues(from tlv: TLV8, type: UInt8, field: String) throws -> [Data] {
        var values: [Data] = []
        var previousWasSeparator = false
        for item in tlv.items {
            if item.type == separatorType {
                guard item.value.isEmpty else {
                    throw HKSV1799Error.malformedTLV("\(field): non-empty type-0 TLV")
                }
                previousWasSeparator = true
                continue
            }
            guard item.type == type else { continue }
            if !values.isEmpty && !previousWasSeparator {
                throw HKSV1799Error.malformedTLV(
                    "\(field): missing type-0 separator between repeated type \(type) TLVs"
                )
            }
            values.append(item.value)
            previousWasSeparator = false
        }
        return values
    }

    /// Nested-TLV list entries: one entry per `type` item, with empty type-0 items acting
    /// as separators between consecutive entries. Each non-empty value is exactly one
    /// nested TLV (entries may themselves contain separator-joined sub-lists, so values
    /// are never split further). A missing field or a zero-length item yields `[]`.
    static func nestedListEntries(from tlv: TLV8, type: UInt8, field: String) throws -> [TLV8] {
        guard tlv.contains(type: type) else { return [] }
        let rawValues = try listValues(from: tlv, type: type, field: field)
        var entries: [TLV8] = []
        for raw in rawValues {
            if raw.isEmpty { continue }
            entries.append(try decode(raw, field: field))
        }
        return entries
    }

    static func requireNested<T>(
        _ tlv: TLV8, _ type: UInt8, _ field: String, _ decode: (Data) throws -> T
    ) throws -> T {
        try decode(try requireData(tlv, type, field))
    }

    static func optionalNested<T>(
        _ tlv: TLV8, _ type: UInt8, _ field: String, _ decode: (Data) throws -> T
    ) throws -> T? {
        guard let data = try optionalData(tlv, type, field) else { return nil }
        return try decode(data)
    }
}

// MARK: - Enumerations (unknown values decode as `.unknownValue(raw)` and re-encode verbatim)

public enum HKSV1799SensorType: Sendable, Equatable {
    case unknown
    case primary
    case generic
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .unknown: return 0
        case .primary: return 1
        case .generic: return 255
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .unknown
        case 1: self = .primary
        case 255: self = .generic
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799SensorIntent: Sendable, Equatable {
    case unknown
    case main
    case package
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .unknown: return 0
        case .main: return 1
        case .package: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .unknown
        case 1: self = .main
        case 2: self = .package
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799Quality: Sendable, Equatable {
    case highest
    case high
    case medium
    case low
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .highest: return 1
        case .high: return 2
        case .medium: return 3
        case .low: return 4
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .highest
        case 2: self = .high
        case 3: self = .medium
        case 4: self = .low
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799VideoCodec: Sendable, Equatable {
    case h264
    case h265
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .h264: return 1
        case .h265: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .h264
        case 2: self = .h265
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799AudioCodec: Sendable, Equatable {
    case opus
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .opus: return 3
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 3: self = .opus
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799AudioSampleRate: Sendable, Equatable {
    case khz16
    case khz24
    case khz32
    case khz48
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .khz16: return 1
        case .khz24: return 2
        case .khz32: return 3
        case .khz48: return 4
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .khz16
        case 2: self = .khz24
        case 3: self = .khz32
        case 4: self = .khz48
        default: self = .unknownValue(rawValue)
        }
    }

    public var hertz: Int? {
        switch self {
        case .khz16: return 16_000
        case .khz24: return 24_000
        case .khz32: return 32_000
        case .khz48: return 48_000
        case .unknownValue: return nil
        }
    }
}

public enum HKSV1799AudioBitDepth: Sendable, Equatable {
    case bits8
    case bits16
    case bits24
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .bits8: return 1
        case .bits16: return 2
        case .bits24: return 3
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .bits8
        case 2: self = .bits16
        case 3: self = .bits24
        default: self = .unknownValue(rawValue)
        }
    }

    public var bits: Int? {
        switch self {
        case .bits8: return 8
        case .bits16: return 16
        case .bits24: return 24
        case .unknownValue: return nil
        }
    }
}

public enum HKSV1799ZoneMethod: Sendable, Equatable {
    case normal
    case inverted
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .normal: return 1
        case .inverted: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .normal
        case 2: self = .inverted
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799BufferUploadAction: Sendable, Equatable {
    case start
    case startAndStop
    case stop
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .start: return 1
        case .startAndStop: return 2
        case .stop: return 3
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .start
        case 2: self = .startAndStop
        case 3: self = .stop
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799BufferUploadStopAction: Sendable, Equatable {
    case pause
    case finalize
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .pause: return 1
        case .finalize: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .pause
        case 2: self = .finalize
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799BufferActivity: Sendable, Equatable {
    case shouldRecord
    case shouldNotRecord
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .shouldRecord: return 1
        case .shouldNotRecord: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .shouldRecord
        case 2: self = .shouldNotRecord
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799BufferEventCommandKind: Sendable, Equatable {
    case query
    case acknowledge
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .query: return 1
        case .acknowledge: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .query
        case 2: self = .acknowledge
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799BufferEventType: Sendable, Equatable {
    case cmafSessionStart
    case cmafSessionStop
    case motion
    case cmafError
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .cmafSessionStart: return 1
        case .cmafSessionStop: return 2
        case .motion: return 3
        case .cmafError: return 4
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .cmafSessionStart
        case 2: self = .cmafSessionStop
        case 3: self = .motion
        case 4: self = .cmafError
        default: self = .unknownValue(rawValue)
        }
    }
}

/// CMAF error codes carried in a buffer-event error payload. Only the endpoints named in the
/// guide (`0` None, `26` HTTP Camera Zone Does Not Exist) are given cases; all other values
/// round-trip as `.unknownValue(raw)`.
public enum HKSV1799CMAFError: Sendable, Equatable {
    case none
    case httpCameraZoneDoesNotExist
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .none: return 0
        case .httpCameraZoneDoesNotExist: return 26
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .none
        case 26: self = .httpCameraZoneDoesNotExist
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799SRTPProfile: Sendable, Equatable {
    case aesCM128HMACSHA180
    case aes256CMHMACSHA180
    case disabled
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .aesCM128HMACSHA180: return 0
        case .aes256CMHMACSHA180: return 1
        case .disabled: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .aesCM128HMACSHA180
        case 1: self = .aes256CMHMACSHA180
        case 2: self = .disabled
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799SetupEndpointsStatus: Sendable, Equatable {
    case success
    case busy
    case error
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .success: return 0
        case .busy: return 1
        case .error: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .success
        case 1: self = .busy
        case 2: self = .error
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799RTPStreamingCommand: Sendable, Equatable {
    case end
    case start
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .end: return 1
        case .start: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .end
        case 2: self = .start
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799RTPStreamingStatus: Sendable, Equatable {
    case success
    case unknownSession
    case noSuchStream
    case busy
    case error
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .success: return 0
        case .unknownSession: return 1
        case .noSuchStream: return 2
        case .busy: return 3
        case .error: return 4
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .success
        case 1: self = .unknownSession
        case 2: self = .noSuchStream
        case 3: self = .busy
        case 4: self = .error
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799WebRTCSolicitStatus: Sendable, Equatable {
    case success
    case privacyModeActive
    case error
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .success: return 0
        case .privacyModeActive: return 1
        case .error: return 2
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .success
        case 1: self = .privacyModeActive
        case 2: self = .error
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799WebRTCStatus: Sendable, Equatable {
    case success
    case unknownSession
    case busy
    case error
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .success: return 0
        case .unknownSession: return 1
        case .busy: return 2
        case .error: return 3
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 0: self = .success
        case 1: self = .unknownSession
        case 2: self = .busy
        case 3: self = .error
        default: self = .unknownValue(rawValue)
        }
    }
}

public enum HKSV1799WebRTCCommand: Sendable, Equatable {
    case end
    case unknownValue(UInt8)

    public var rawValue: UInt8 {
        switch self {
        case .end: return 1
        case .unknownValue(let raw): return raw
        }
    }

    public init(rawValue: UInt8) {
        switch rawValue {
        case 1: self = .end
        default: self = .unknownValue(rawValue)
        }
    }
}

// MARK: - Plain (non-TLV) characteristics

/// Codecs for the 17.99 characteristics whose values are not TLV8: plain booleans
/// (Motion Enabled, Streaming Enabled), plain integers (Buffer Event Sequence Number,
/// Number of Active Sessions) and raw 16-byte Sensor UUID data.
public enum HKSV1799PlainCharacteristics {
    public static func encodeBool(_ value: Bool) -> Data { HAPTLV.bool(value) }

    /// Any non-zero byte decodes as `true`; an empty value is malformed.
    public static func decodeBool(_ data: Data) throws -> Bool {
        guard !data.isEmpty else {
            throw HKSV1799Error.invalidFieldLength(field: "Boolean", expected: ">=1", actual: 0)
        }
        return data.contains { $0 != 0 }
    }

    public static func encodeUInt8(_ value: UInt8) -> Data { HAPTLV.uint8(value) }

    public static func decodeUInt8(_ data: Data) throws -> UInt8 {
        guard data.count == 1, let byte = data.first else {
            throw HKSV1799Error.invalidFieldLength(field: "UInt8", expected: "1", actual: data.count)
        }
        return byte
    }

    public static func encodeUInt32(_ value: UInt32) -> Data { HAPTLV.uint32LE(value) }

    public static func decodeUInt32(_ data: Data) throws -> UInt32 {
        guard data.count == 4 else {
            throw HKSV1799Error.invalidFieldLength(field: "UInt32", expected: "4", actual: data.count)
        }
        return HAPTLV.littleEndian(UInt32.self, data)
    }

    /// Sensor UUID characteristic: raw 16-byte UUID data, not TLV8.
    public static func encodeSensorUUID(_ uuid: UUID) -> Data { HAPUUIDBytes.data(from: uuid) }

    public static func decodeSensorUUID(_ data: Data) throws -> UUID {
        guard let uuid = HAPUUIDBytes.uuid(from: data) else {
            throw HKSV1799Error.invalidFieldLength(field: "Sensor UUID", expected: "16", actual: data.count)
        }
        return uuid
    }
}

// MARK: - Camera Capabilities (00008011)

/// Sensor dimensions nested TLV: type 1 width (uint16 LE), type 2 height (uint16 LE).
public struct HKSV1799SensorDimensions: Sendable, Equatable {
    public var width: UInt16
    public var height: UInt16

    public init(width: UInt16, height: UInt16) {
        self.width = width
        self.height = height
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint16LE(width)),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint16LE(height)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Sensor Dimensions"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            width: try HKSV1799TLV.requireUInt16LE(tlv, 0x01, "\(field).Width"),
            height: try HKSV1799TLV.requireUInt16LE(tlv, 0x02, "\(field).Height")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SensorDimensions {
        try HKSV1799SensorDimensions(tlv: data)
    }
}

/// One video stream capability inside a sensor capability: type 1 identifier (16-byte UUID),
/// type 2 quality, type 3 width, type 4 height, type 5 frame rate, type 6 average bitrate
/// (kbps), type 7 peak bitrate (kbps).
public struct HKSV1799VideoStreamCapability: Sendable, Equatable {
    public var identifier: UUID
    public var quality: HKSV1799Quality
    public var width: UInt16
    public var height: UInt16
    public var frameRate: UInt8
    public var averageBitrateKbps: UInt32
    public var peakBitrateKbps: UInt32

    public init(
        identifier: UUID,
        quality: HKSV1799Quality,
        width: UInt16,
        height: UInt16,
        frameRate: UInt8,
        averageBitrateKbps: UInt32,
        peakBitrateKbps: UInt32
    ) {
        self.identifier = identifier
        self.quality = quality
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.averageBitrateKbps = averageBitrateKbps
        self.peakBitrateKbps = peakBitrateKbps
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: identifier)),
            TLV8.Item(type: 0x02, byte: quality.rawValue),
            TLV8.Item(type: 0x03, value: HKSV1799TLV.uint16LE(width)),
            TLV8.Item(type: 0x04, value: HKSV1799TLV.uint16LE(height)),
            TLV8.Item(type: 0x05, byte: frameRate),
            TLV8.Item(type: 0x06, value: HKSV1799TLV.uint32LE(averageBitrateKbps)),
            TLV8.Item(type: 0x07, value: HKSV1799TLV.uint32LE(peakBitrateKbps)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Video Stream Capability"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07], field: field)
        self.init(
            identifier: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Identifier"),
            quality: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Quality", HKSV1799Quality.init(rawValue:)),
            width: try HKSV1799TLV.requireUInt16LE(tlv, 0x03, "\(field).Width"),
            height: try HKSV1799TLV.requireUInt16LE(tlv, 0x04, "\(field).Height"),
            frameRate: try HKSV1799TLV.requireUInt8(tlv, 0x05, "\(field).Frame Rate"),
            averageBitrateKbps: try HKSV1799TLV.requireUInt32LE(tlv, 0x06, "\(field).Average Bitrate"),
            peakBitrateKbps: try HKSV1799TLV.requireUInt32LE(tlv, 0x07, "\(field).Peak Bitrate")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799VideoStreamCapability {
        try HKSV1799VideoStreamCapability(tlv: data)
    }
}

/// One sensor capability: type 1 dimensions (nested), type 2 sensor UUID (raw 16 bytes),
/// type 3 sensor type, type 4 intent, type 5 video streams (list).
public struct HKSV1799SensorCapability: Sendable, Equatable {
    public var dimensions: HKSV1799SensorDimensions
    public var sensorUUID: UUID
    public var sensorType: HKSV1799SensorType
    public var intent: HKSV1799SensorIntent
    public var videoStreams: [HKSV1799VideoStreamCapability]

    public init(
        dimensions: HKSV1799SensorDimensions,
        sensorUUID: UUID,
        sensorType: HKSV1799SensorType,
        intent: HKSV1799SensorIntent,
        videoStreams: [HKSV1799VideoStreamCapability]
    ) {
        self.dimensions = dimensions
        self.sensorUUID = sensorUUID
        self.sensorType = sensorType
        self.intent = intent
        self.videoStreams = videoStreams
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: dimensions.encoded),
            TLV8.Item(type: 0x02, value: HAPUUIDBytes.data(from: sensorUUID)),
            TLV8.Item(type: 0x03, byte: sensorType.rawValue),
            TLV8.Item(type: 0x04, byte: intent.rawValue),
        ]
        items.append(contentsOf: HKSV1799TLV.listItems(0x05, videoStreams.map(\.encoded)))
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Sensor Capability"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05], field: field)
        let streams = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x05, field: "\(field).Video Streams")
            .map { try HKSV1799VideoStreamCapability(tlv: $0.encoded) }
        self.init(
            dimensions: try HKSV1799SensorDimensions(
                tlv: HKSV1799TLV.requireData(tlv, 0x01, "\(field).Dimensions")
            ),
            sensorUUID: try HKSV1799TLV.requireUUID(tlv, 0x02, "\(field).Sensor UUID"),
            sensorType: try HKSV1799TLV.requireEnum(tlv, 0x03, "\(field).Sensor Type", HKSV1799SensorType.init(rawValue:)),
            intent: try HKSV1799TLV.requireEnum(tlv, 0x04, "\(field).Intent", HKSV1799SensorIntent.init(rawValue:)),
            videoStreams: streams
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SensorCapability {
        try HKSV1799SensorCapability(tlv: data)
    }
}

/// Camera Capabilities (characteristic `00008011`): type 1 version (uint8, `1`), type 2 sensors (list).
public struct HKSV1799CameraCapabilities: Sendable, Equatable {
    public var version: UInt8
    public var sensors: [HKSV1799SensorCapability]

    public init(version: UInt8 = HKSV1799Identifiers.capabilitiesVersion, sensors: [HKSV1799SensorCapability]) {
        self.version = version
        self.sensors = sensors
    }

    public var encoded: Data {
        // Type 2 carries a list of type-1 sensor entries (HAP-python
        // CameraCapabilities.encode): the sensor TLVs are nested inside
        // type-1 items, not written directly under type 2.
        let sensorList = TLV8(HKSV1799TLV.listItems(0x01, sensors.map(\.encoded))).encoded
        return TLV8([
            TLV8.Item(type: 0x01, byte: version),
            TLV8.Item(type: 0x02, value: sensorList),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Capabilities"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        // Type 2's value is a TLV list of type-1 sensor entries.
        let sensorList = try HKSV1799TLV.requireData(tlv, 0x02, "\(field).Sensors")
        let inner = try HKSV1799TLV.decode(sensorList, field: "\(field).Sensors")
        let sensors = try HKSV1799TLV.nestedListEntries(from: inner, type: 0x01, field: "\(field).Sensors")
            .map { try HKSV1799SensorCapability(tlv: $0.encoded) }
        self.init(
            version: try HKSV1799TLV.optionalUInt8(tlv, 0x01, "\(field).Version") ?? HKSV1799Identifiers.capabilitiesVersion,
            sensors: sensors
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraCapabilities {
        try HKSV1799CameraCapabilities(tlv: data)
    }
}

// MARK: - Supported stream tiers (00008043 / 00008059 video, 00008044 / 0000805A audio)

/// One video stream tier: type 1 id (uint32), type 2 quality, type 3 target bitrate (kbps),
/// type 4 width, type 5 height, type 6 frame rate.
public struct HKSV1799VideoStreamTier: Sendable, Equatable {
    public var id: UInt32
    public var quality: HKSV1799Quality
    public var targetBitrateKbps: UInt32
    public var width: UInt16
    public var height: UInt16
    public var frameRate: UInt8

    public init(
        id: UInt32,
        quality: HKSV1799Quality,
        targetBitrateKbps: UInt32,
        width: UInt16,
        height: UInt16,
        frameRate: UInt8
    ) {
        self.id = id
        self.quality = quality
        self.targetBitrateKbps = targetBitrateKbps
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint32LE(id)),
            TLV8.Item(type: 0x02, byte: quality.rawValue),
            TLV8.Item(type: 0x03, value: HKSV1799TLV.uint32LE(targetBitrateKbps)),
            TLV8.Item(type: 0x04, value: HKSV1799TLV.uint16LE(width)),
            TLV8.Item(type: 0x05, value: HKSV1799TLV.uint16LE(height)),
            TLV8.Item(type: 0x06, byte: frameRate),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Video Stream Tier"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06], field: field)
        self.init(
            id: try HKSV1799TLV.requireUInt32LE(tlv, 0x01, "\(field).ID"),
            quality: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Quality", HKSV1799Quality.init(rawValue:)),
            targetBitrateKbps: try HKSV1799TLV.requireUInt32LE(tlv, 0x03, "\(field).Target Bitrate"),
            width: try HKSV1799TLV.requireUInt16LE(tlv, 0x04, "\(field).Width"),
            height: try HKSV1799TLV.requireUInt16LE(tlv, 0x05, "\(field).Height"),
            frameRate: try HKSV1799TLV.requireUInt8(tlv, 0x06, "\(field).Frame Rate")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799VideoStreamTier {
        try HKSV1799VideoStreamTier(tlv: data)
    }
}

/// Supported Video Stream Tiers (RTP `00008043` / WebRTC `00008059`, identical bytes):
/// type 1 codec, type 2 payload type, type 3 tiers (list).
public struct HKSV1799SupportedVideoStreamTiers: Sendable, Equatable {
    public var codec: HKSV1799VideoCodec
    public var payloadType: UInt8
    public var tiers: [HKSV1799VideoStreamTier]

    public init(codec: HKSV1799VideoCodec, payloadType: UInt8, tiers: [HKSV1799VideoStreamTier]) {
        self.codec = codec
        self.payloadType = payloadType
        self.tiers = tiers
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: codec.rawValue),
            TLV8.Item(type: 0x02, byte: payloadType),
        ] + HKSV1799TLV.listItems(0x03, tiers.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Supported Video Stream Tiers"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        let tiers = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x03, field: "\(field).Tiers")
            .map { try HKSV1799VideoStreamTier(tlv: $0.encoded) }
        self.init(
            codec: try HKSV1799TLV.requireEnum(tlv, 0x01, "\(field).Codec", HKSV1799VideoCodec.init(rawValue:)),
            payloadType: try HKSV1799TLV.requireUInt8(tlv, 0x02, "\(field).Payload Type"),
            tiers: tiers
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SupportedVideoStreamTiers {
        try HKSV1799SupportedVideoStreamTiers(tlv: data)
    }
}

/// One audio stream tier: type 1 id (uint32), type 2 target bitrate (bps), type 3 sample rate,
/// type 4 bit depth, type 5 packet time (ms), type 6 channels.
public struct HKSV1799AudioStreamTier: Sendable, Equatable {
    public var id: UInt32
    public var targetBitrateBps: UInt32
    public var sampleRate: HKSV1799AudioSampleRate
    public var bitDepth: HKSV1799AudioBitDepth
    public var packetTimeMs: UInt8
    public var channels: UInt8

    public init(
        id: UInt32,
        targetBitrateBps: UInt32,
        sampleRate: HKSV1799AudioSampleRate,
        bitDepth: HKSV1799AudioBitDepth,
        packetTimeMs: UInt8 = 20,
        channels: UInt8 = 1
    ) {
        self.id = id
        self.targetBitrateBps = targetBitrateBps
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.packetTimeMs = packetTimeMs
        self.channels = channels
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint32LE(id)),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint32LE(targetBitrateBps)),
            TLV8.Item(type: 0x03, byte: sampleRate.rawValue),
            TLV8.Item(type: 0x04, byte: bitDepth.rawValue),
            TLV8.Item(type: 0x05, byte: packetTimeMs),
            TLV8.Item(type: 0x06, byte: channels),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Audio Stream Tier"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06], field: field)
        self.init(
            id: try HKSV1799TLV.requireUInt32LE(tlv, 0x01, "\(field).ID"),
            targetBitrateBps: try HKSV1799TLV.requireUInt32LE(tlv, 0x02, "\(field).Target Bitrate"),
            sampleRate: try HKSV1799TLV.requireEnum(tlv, 0x03, "\(field).Sample Rate", HKSV1799AudioSampleRate.init(rawValue:)),
            bitDepth: try HKSV1799TLV.requireEnum(tlv, 0x04, "\(field).Bit Depth", HKSV1799AudioBitDepth.init(rawValue:)),
            packetTimeMs: try HKSV1799TLV.requireUInt8(tlv, 0x05, "\(field).Packet Time"),
            channels: try HKSV1799TLV.requireUInt8(tlv, 0x06, "\(field).Channels")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799AudioStreamTier {
        try HKSV1799AudioStreamTier(tlv: data)
    }
}

/// Supported Audio Stream Tiers (RTP `00008044` / WebRTC `0000805A`, identical bytes):
/// type 1 codec (Opus only), type 2 payload type, type 3 tiers (list).
public struct HKSV1799SupportedAudioStreamTiers: Sendable, Equatable {
    public var codec: HKSV1799AudioCodec
    public var payloadType: UInt8
    public var tiers: [HKSV1799AudioStreamTier]

    public init(codec: HKSV1799AudioCodec, payloadType: UInt8, tiers: [HKSV1799AudioStreamTier]) {
        self.codec = codec
        self.payloadType = payloadType
        self.tiers = tiers
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: codec.rawValue),
            TLV8.Item(type: 0x02, byte: payloadType),
        ] + HKSV1799TLV.listItems(0x03, tiers.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Supported Audio Stream Tiers"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        let tiers = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x03, field: "\(field).Tiers")
            .map { try HKSV1799AudioStreamTier(tlv: $0.encoded) }
        self.init(
            codec: try HKSV1799TLV.requireEnum(tlv, 0x01, "\(field).Codec", HKSV1799AudioCodec.init(rawValue:)),
            payloadType: try HKSV1799TLV.requireUInt8(tlv, 0x02, "\(field).Payload Type"),
            tiers: tiers
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SupportedAudioStreamTiers {
        try HKSV1799SupportedAudioStreamTiers(tlv: data)
    }
}

// MARK: - Contributing Sensors (00008086, encode-only)

/// One contributing sensor entry: nested TLV with type 1 sensor UUID (raw 16 bytes).
public struct HKSV1799ContributingSensor: Sendable, Equatable {
    public var sensorUUID: UUID

    public init(sensorUUID: UUID) {
        self.sensorUUID = sensorUUID
    }

    /// The nested entry TLV carried as the value of a type-1 list item.
    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sensorUUID))]).encoded
    }

    public func encode() -> Data { encoded }

    /// Encodes the full Contributing Sensors characteristic value: a list of type-1 items,
    /// each holding one nested sensor entry, separated by empty type-0 items.
    public static func encodeList(_ sensors: [HKSV1799ContributingSensor]) -> Data {
        TLV8(HKSV1799TLV.listItems(0x01, sensors.map(\.encoded))).encoded
    }
}

// MARK: - Camera Zones (00008022)

/// One zone vertex (packed as uint16 LE x, uint16 LE y in the polygon vertices data).
public struct HKSV1799ZoneVertex: Sendable, Equatable {
    public var x: UInt16
    public var y: UInt16

    public init(x: UInt16, y: UInt16) {
        self.x = x
        self.y = y
    }
}

/// One zone polygon: type 1 identifier (16-byte UUID, optional), type 3 vertices (packed
/// uint16 LE x/y pairs). Type 2 is not used by this version.
public struct HKSV1799ZonePolygon: Sendable, Equatable {
    public var identifier: UUID?
    public var vertices: [HKSV1799ZoneVertex]

    public init(identifier: UUID? = nil, vertices: [HKSV1799ZoneVertex]) {
        self.identifier = identifier
        self.vertices = vertices
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let identifier {
            items.append(TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: identifier)))
        }
        var packed = Data()
        for vertex in vertices {
            packed.append(HKSV1799TLV.uint16LE(vertex.x))
            packed.append(HKSV1799TLV.uint16LE(vertex.y))
        }
        items.append(TLV8.Item(type: 0x03, value: packed))
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Zone Polygon"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x03], field: field)
        let packed = try HKSV1799TLV.requireData(tlv, 0x03, "\(field).Vertices")
        guard packed.count % 4 == 0 else {
            throw HKSV1799Error.invalidFieldLength(field: "\(field).Vertices", expected: "multiple of 4", actual: packed.count)
        }
        var vertices: [HKSV1799ZoneVertex] = []
        var offset = packed.startIndex
        while offset < packed.endIndex {
            let x = HAPTLV.littleEndian(UInt16.self, packed[offset..<(offset + 2)])
            let y = HAPTLV.littleEndian(UInt16.self, packed[(offset + 2)..<(offset + 4)])
            vertices.append(HKSV1799ZoneVertex(x: x, y: y))
            offset = packed.index(offset, offsetBy: 4)
        }
        self.init(
            identifier: try HKSV1799TLV.optionalUUID(tlv, 0x01, "\(field).Identifier"),
            vertices: vertices
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799ZonePolygon {
        try HKSV1799ZonePolygon(tlv: data)
    }
}

/// One camera zone: type 1 method (missing decodes as Normal), type 3 polygons (list).
public struct HKSV1799CameraZone: Sendable, Equatable {
    public var method: HKSV1799ZoneMethod
    public var polygons: [HKSV1799ZonePolygon]

    public init(method: HKSV1799ZoneMethod = .normal, polygons: [HKSV1799ZonePolygon]) {
        self.method = method
        self.polygons = polygons
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: method.rawValue),
        ] + HKSV1799TLV.listItems(0x03, polygons.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Zone"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x03], field: field)
        let polygons = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x03, field: "\(field).Polygons")
            .map { try HKSV1799ZonePolygon(tlv: $0.encoded) }
        self.init(
            method: try HKSV1799TLV.optionalEnum(tlv, 0x01, "\(field).Method", HKSV1799ZoneMethod.init(rawValue:)) ?? .normal,
            polygons: polygons
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraZone {
        try HKSV1799CameraZone(tlv: data)
    }
}

/// Camera Zones (characteristic `00008022`): type 1 version (uint8, `2`), type 2 zones (list).
/// Only version 2 is understood; any other version decodes as an empty zone list.
public struct HKSV1799CameraZones: Sendable, Equatable {
    public var version: UInt8
    public var zones: [HKSV1799CameraZone]

    public init(version: UInt8 = HKSV1799Identifiers.cameraZonesVersion, zones: [HKSV1799CameraZone]) {
        self.version = version
        self.zones = zones
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: version),
        ] + HKSV1799TLV.listItems(0x02, zones.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Zones"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        let version = try HKSV1799TLV.optionalUInt8(tlv, 0x01, "\(field).Version") ?? 0
        guard version == HKSV1799Identifiers.cameraZonesVersion else {
            self.init(version: version, zones: [])
            return
        }
        let zones = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x02, field: "\(field).Zones")
            .map { try HKSV1799CameraZone(tlv: $0.encoded) }
        self.init(version: version, zones: zones)
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraZones {
        try HKSV1799CameraZones(tlv: data)
    }
}

// MARK: - Buffer upload / activity (00008013, 00008017)

/** Buffer Upload Command (characteristic `00008013`, write): type 1 session ID (uint64),
    type 2 command, type 3 start (uint64), type 4 stop (uint64), type 5 stop action. */
public struct HKSV1799BufferUploadCommand: Sendable, Equatable {
    public var sessionID: UInt64
    public var command: HKSV1799BufferUploadAction
    public var start: UInt64?
    public var stop: UInt64?
    public var stopAction: HKSV1799BufferUploadStopAction?

    public init(
        sessionID: UInt64,
        command: HKSV1799BufferUploadAction,
        start: UInt64? = nil,
        stop: UInt64? = nil,
        stopAction: HKSV1799BufferUploadStopAction? = nil
    ) {
        self.sessionID = sessionID
        self.command = command
        self.start = start
        self.stop = stop
        self.stopAction = stopAction
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(sessionID)),
            TLV8.Item(type: 0x02, byte: command.rawValue),
        ]
        if let start { items.append(TLV8.Item(type: 0x03, value: HKSV1799TLV.uint64LE(start))) }
        if let stop { items.append(TLV8.Item(type: 0x04, value: HKSV1799TLV.uint64LE(stop))) }
        if let stopAction { items.append(TLV8.Item(type: 0x05, byte: stopAction.rawValue)) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Upload Command"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05], field: field)
        self.init(
            sessionID: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Session ID"),
            command: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Command", HKSV1799BufferUploadAction.init(rawValue:)),
            start: try HKSV1799TLV.optionalUInt64LE(tlv, 0x03, "\(field).Start"),
            stop: try HKSV1799TLV.optionalUInt64LE(tlv, 0x04, "\(field).Stop"),
            stopAction: try HKSV1799TLV.optionalEnum(tlv, 0x05, "\(field).Stop Action", HKSV1799BufferUploadStopAction.init(rawValue:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferUploadCommand {
        try HKSV1799BufferUploadCommand(tlv: data)
    }
}

/// Buffer Upload Command response: type 1 clip ID (uint64).
public struct HKSV1799BufferUploadResponse: Sendable, Equatable {
    public var clipID: UInt64

    public init(clipID: UInt64) {
        self.clipID = clipID
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(clipID))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Upload Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(clipID: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Clip ID"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferUploadResponse {
        try HKSV1799BufferUploadResponse(tlv: data)
    }
}

/// Buffer Activity Command (characteristic `00008017`, write): type 1 start (uint64 NTP),
/// type 2 duration (uint64 ms), type 3 activity.
public struct HKSV1799BufferActivityCommand: Sendable, Equatable {
    public var start: UInt64
    public var durationMs: UInt64
    public var activity: HKSV1799BufferActivity

    public init(start: UInt64, durationMs: UInt64, activity: HKSV1799BufferActivity) {
        self.start = start
        self.durationMs = durationMs
        self.activity = activity
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(start)),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint64LE(durationMs)),
            TLV8.Item(type: 0x03, byte: activity.rawValue),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Activity Command"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            start: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Start"),
            durationMs: try HKSV1799TLV.requireUInt64LE(tlv, 0x02, "\(field).Duration"),
            activity: try HKSV1799TLV.requireEnum(tlv, 0x03, "\(field).Activity", HKSV1799BufferActivity.init(rawValue:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferActivityCommand {
        try HKSV1799BufferActivityCommand(tlv: data)
    }
}

// MARK: - Buffer events (00008014, 00008015)

/// Session-start payload of a buffer event: type 1 session ID (uint64).
public struct HKSV1799BufferEventSessionStart: Sendable, Equatable {
    public var sessionID: UInt64

    public init(sessionID: UInt64) {
        self.sessionID = sessionID
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(sessionID))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Event Session Start"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(sessionID: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Session ID"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferEventSessionStart {
        try HKSV1799BufferEventSessionStart(tlv: data)
    }
}

/// Session-stop payload of a buffer event: type 1 session ID (uint64).
public struct HKSV1799BufferEventSessionStop: Sendable, Equatable {
    public var sessionID: UInt64

    public init(sessionID: UInt64) {
        self.sessionID = sessionID
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(sessionID))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Event Session Stop"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(sessionID: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Session ID"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferEventSessionStop {
        try HKSV1799BufferEventSessionStop(tlv: data)
    }
}

/// Motion payload of a buffer event: type 1 active (bool).
public struct HKSV1799BufferEventMotion: Sendable, Equatable {
    public var active: Bool

    public init(active: Bool) {
        self.active = active
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.bool(active))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Event Motion"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(active: try HKSV1799TLV.requireBool(tlv, 0x01, "\(field).Active"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferEventMotion {
        try HKSV1799BufferEventMotion(tlv: data)
    }
}

/// Error payload of a buffer event: type 1 session ID (uint64), type 2 CMAF error.
public struct HKSV1799BufferEventError: Sendable, Equatable {
    public var sessionID: UInt64
    public var cmafError: HKSV1799CMAFError

    public init(sessionID: UInt64, cmafError: HKSV1799CMAFError) {
        self.sessionID = sessionID
        self.cmafError = cmafError
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(sessionID)),
            TLV8.Item(type: 0x02, byte: cmafError.rawValue),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Event Error"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            sessionID: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Session ID"),
            cmafError: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).CMAF Error", HKSV1799CMAFError.init(rawValue:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferEventError {
        try HKSV1799BufferEventError(tlv: data)
    }
}

/// One camera buffer event: type 1 sequence number (uint64), type 2 event type, then the
/// type-specific payload at type 3 (session start), 4 (session stop), 5 (motion) or
/// 6 (error). Payloads absent for the event's type decode as `nil`.
public struct HKSV1799CameraBufferEvent: Sendable, Equatable {
    public var sequenceNumber: UInt64
    public var type: HKSV1799BufferEventType
    public var sessionStart: HKSV1799BufferEventSessionStart?
    public var sessionStop: HKSV1799BufferEventSessionStop?
    public var motion: HKSV1799BufferEventMotion?
    public var error: HKSV1799BufferEventError?

    public init(
        sequenceNumber: UInt64,
        type: HKSV1799BufferEventType,
        sessionStart: HKSV1799BufferEventSessionStart? = nil,
        sessionStop: HKSV1799BufferEventSessionStop? = nil,
        motion: HKSV1799BufferEventMotion? = nil,
        error: HKSV1799BufferEventError? = nil
    ) {
        self.sequenceNumber = sequenceNumber
        self.type = type
        self.sessionStart = sessionStart
        self.sessionStop = sessionStop
        self.motion = motion
        self.error = error
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(sequenceNumber)),
            TLV8.Item(type: 0x02, byte: type.rawValue),
        ]
        if let sessionStart { items.append(TLV8.Item(type: 0x03, value: sessionStart.encoded)) }
        if let sessionStop { items.append(TLV8.Item(type: 0x04, value: sessionStop.encoded)) }
        if let motion { items.append(TLV8.Item(type: 0x05, value: motion.encoded)) }
        if let error { items.append(TLV8.Item(type: 0x06, value: error.encoded)) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Buffer Event"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06], field: field)
        self.init(
            sequenceNumber: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Sequence Number"),
            type: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Type", HKSV1799BufferEventType.init(rawValue:)),
            sessionStart: try HKSV1799TLV.optionalNested(tlv, 0x03, "\(field).Session Start", HKSV1799BufferEventSessionStart.init(tlv:)),
            sessionStop: try HKSV1799TLV.optionalNested(tlv, 0x04, "\(field).Session Stop", HKSV1799BufferEventSessionStop.init(tlv:)),
            motion: try HKSV1799TLV.optionalNested(tlv, 0x05, "\(field).Motion", HKSV1799BufferEventMotion.init(tlv:)),
            error: try HKSV1799TLV.optionalNested(tlv, 0x06, "\(field).Error", HKSV1799BufferEventError.init(tlv:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraBufferEvent {
        try HKSV1799CameraBufferEvent(tlv: data)
    }
}

/// Buffer Event Command (characteristic `00008014`, write): type 1 command,
/// type 2 sequence number (uint64), type 3 limit (uint64).
public struct HKSV1799BufferEventCommand: Sendable, Equatable {
    public var command: HKSV1799BufferEventCommandKind
    public var sequenceNumber: UInt64
    public var limit: UInt64

    public init(command: HKSV1799BufferEventCommandKind, sequenceNumber: UInt64, limit: UInt64) {
        self.command = command
        self.sequenceNumber = sequenceNumber
        self.limit = limit
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: command.rawValue),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint64LE(sequenceNumber)),
            TLV8.Item(type: 0x03, value: HKSV1799TLV.uint64LE(limit)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Event Command"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            command: try HKSV1799TLV.requireEnum(tlv, 0x01, "\(field).Command", HKSV1799BufferEventCommandKind.init(rawValue:)),
            sequenceNumber: try HKSV1799TLV.requireUInt64LE(tlv, 0x02, "\(field).Sequence Number"),
            limit: try HKSV1799TLV.requireUInt64LE(tlv, 0x03, "\(field).Limit")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferEventCommand {
        try HKSV1799BufferEventCommand(tlv: data)
    }
}

/// Buffer Event Command response: type 1 events (list).
public struct HKSV1799BufferEventResponse: Sendable, Equatable {
    public var events: [HKSV1799CameraBufferEvent]

    public init(events: [HKSV1799CameraBufferEvent]) {
        self.events = events
    }

    public var encoded: Data {
        TLV8(HKSV1799TLV.listItems(0x01, events.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Buffer Event Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        let events = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x01, field: "\(field).Events")
            .map { try HKSV1799CameraBufferEvent(tlv: $0.encoded) }
        self.init(events: events)
    }

    public static func decode(_ data: Data) throws -> HKSV1799BufferEventResponse {
        try HKSV1799BufferEventResponse(tlv: data)
    }
}

// MARK: - Camera Recording Publishing Point (00008016)

/// One server CA certificate entry: type 1 certificate (DER data).
public struct HKSV1799ServerCACertificate: Sendable, Equatable {
    public var certificate: Data

    public init(certificate: Data) {
        self.certificate = certificate
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: certificate)]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Server CA Certificate"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(certificate: try HKSV1799TLV.requireData(tlv, 0x01, "\(field).Certificate"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799ServerCACertificate {
        try HKSV1799ServerCACertificate(tlv: data)
    }
}

/// Camera Recording Publishing Point (characteristic `00008016`): type 1 URL (string, must end
/// with a trailing slash), type 2 server CA certificates (list).
public struct HKSV1799CameraRecordingPublishingPoint: Sendable, Equatable {
    public var url: String
    public var serverCACertificates: [HKSV1799ServerCACertificate]

    public init(url: String, serverCACertificates: [HKSV1799ServerCACertificate] = []) {
        self.url = url
        self.serverCACertificates = serverCACertificates
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, string: url),
        ] + HKSV1799TLV.listItems(0x02, serverCACertificates.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Recording Publishing Point"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        let url = try HKSV1799TLV.requireString(tlv, 0x01, "\(field).URL")
        guard url.hasSuffix("/") else {
            throw HKSV1799Error.invalidValue(field: "\(field).URL", value: "missing trailing slash")
        }
        let certificates = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x02, field: "\(field).Server CA Certificates")
            .map { try HKSV1799ServerCACertificate(tlv: $0.encoded) }
        self.init(url: url, serverCACertificates: certificates)
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraRecordingPublishingPoint {
        try HKSV1799CameraRecordingPublishingPoint(tlv: data)
    }
}

// MARK: - Setup Endpoints, multi-tier (characteristic `00000118`, service `00008032`)

/// Endpoint address nested TLV: type 1 is IPv6 (uint8), type 2 address (string),
/// type 3 video port (uint16), type 4 audio port (uint16).
public struct HKSV1799EndpointAddress: Sendable, Equatable {
    public var isIPv6: Bool
    public var address: String
    public var videoPort: UInt16
    public var audioPort: UInt16

    public init(isIPv6: Bool, address: String, videoPort: UInt16, audioPort: UInt16) {
        self.isIPv6 = isIPv6
        self.address = address
        self.videoPort = videoPort
        self.audioPort = audioPort
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: isIPv6 ? 1 : 0),
            TLV8.Item(type: 0x02, string: address),
            TLV8.Item(type: 0x03, value: HKSV1799TLV.uint16LE(videoPort)),
            TLV8.Item(type: 0x04, value: HKSV1799TLV.uint16LE(audioPort)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Endpoint Address"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04], field: field)
        self.init(
            isIPv6: try HKSV1799TLV.requireBool(tlv, 0x01, "\(field).Is IPv6"),
            address: try HKSV1799TLV.requireString(tlv, 0x02, "\(field).Address"),
            videoPort: try HKSV1799TLV.requireUInt16LE(tlv, 0x03, "\(field).Video Port"),
            audioPort: try HKSV1799TLV.requireUInt16LE(tlv, 0x04, "\(field).Audio Port")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799EndpointAddress {
        try HKSV1799EndpointAddress(tlv: data)
    }
}

/// SRTP keying material nested TLV: type 1 suite, type 2 master key (data),
/// type 3 master salt (data).
public struct HKSV1799SRTPKeyingMaterial: Sendable, Equatable {
    public var suite: HKSV1799SRTPProfile
    public var masterKey: Data
    public var masterSalt: Data

    public init(suite: HKSV1799SRTPProfile, masterKey: Data, masterSalt: Data) {
        self.suite = suite
        self.masterKey = masterKey
        self.masterSalt = masterSalt
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, byte: suite.rawValue),
            TLV8.Item(type: 0x02, value: masterKey),
            TLV8.Item(type: 0x03, value: masterSalt),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "SRTP Keying Material"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            suite: try HKSV1799TLV.requireEnum(tlv, 0x01, "\(field).Suite", HKSV1799SRTPProfile.init(rawValue:)),
            masterKey: try HKSV1799TLV.requireData(tlv, 0x02, "\(field).Master Key"),
            masterSalt: try HKSV1799TLV.requireData(tlv, 0x03, "\(field).Master Salt")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SRTPKeyingMaterial {
        try HKSV1799SRTPKeyingMaterial(tlv: data)
    }
}

/// Setup Endpoints request (multi-tier): type 1 session ID (16-byte UUID), type 3 endpoint
/// address (nested), type 4 video SRTP (nested), type 5 audio SRTP (nested). Type 2 is unused.
public struct HKSV1799SetupEndpointsRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var endpointAddress: HKSV1799EndpointAddress
    public var videoSRTP: HKSV1799SRTPKeyingMaterial
    public var audioSRTP: HKSV1799SRTPKeyingMaterial

    public init(
        sessionID: UUID,
        endpointAddress: HKSV1799EndpointAddress,
        videoSRTP: HKSV1799SRTPKeyingMaterial,
        audioSRTP: HKSV1799SRTPKeyingMaterial
    ) {
        self.sessionID = sessionID
        self.endpointAddress = endpointAddress
        self.videoSRTP = videoSRTP
        self.audioSRTP = audioSRTP
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID)),
            TLV8.Item(type: 0x03, value: endpointAddress.encoded),
            TLV8.Item(type: 0x04, value: videoSRTP.encoded),
            TLV8.Item(type: 0x05, value: audioSRTP.encoded),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Setup Endpoints Request"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x03, 0x04, 0x05], field: field)
        self.init(
            sessionID: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Session ID"),
            endpointAddress: try HKSV1799EndpointAddress(
                tlv: HKSV1799TLV.requireData(tlv, 0x03, "\(field).Endpoint Address")
            ),
            videoSRTP: try HKSV1799SRTPKeyingMaterial(
                tlv: HKSV1799TLV.requireData(tlv, 0x04, "\(field).Video SRTP")
            ),
            audioSRTP: try HKSV1799SRTPKeyingMaterial(
                tlv: HKSV1799TLV.requireData(tlv, 0x05, "\(field).Audio SRTP")
            )
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SetupEndpointsRequest {
        try HKSV1799SetupEndpointsRequest(tlv: data)
    }
}

/// Setup Endpoints response (multi-tier): type 1 session ID (optional), type 2 status,
/// type 3 endpoint address, type 4 video SRTP, type 5 audio SRTP, type 6 video SSRC,
/// type 7 audio SSRC. The success fields (3-7) are present only on success; failures carry
/// tags 1 and 2 only.
public struct HKSV1799SetupEndpointsResponse: Sendable, Equatable {
    public var sessionID: UUID?
    public var status: HKSV1799SetupEndpointsStatus
    public var endpointAddress: HKSV1799EndpointAddress?
    public var videoSRTP: HKSV1799SRTPKeyingMaterial?
    public var audioSRTP: HKSV1799SRTPKeyingMaterial?
    public var videoSSRC: UInt32?
    public var audioSSRC: UInt32?

    public init(
        sessionID: UUID? = nil,
        status: HKSV1799SetupEndpointsStatus,
        endpointAddress: HKSV1799EndpointAddress? = nil,
        videoSRTP: HKSV1799SRTPKeyingMaterial? = nil,
        audioSRTP: HKSV1799SRTPKeyingMaterial? = nil,
        videoSSRC: UInt32? = nil,
        audioSSRC: UInt32? = nil
    ) {
        self.sessionID = sessionID
        self.status = status
        self.endpointAddress = endpointAddress
        self.videoSRTP = videoSRTP
        self.audioSRTP = audioSRTP
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
    }

    /// Failure response carrying only session ID and status.
    public static func failure(sessionID: UUID?, status: HKSV1799SetupEndpointsStatus) -> HKSV1799SetupEndpointsResponse {
        HKSV1799SetupEndpointsResponse(sessionID: sessionID, status: status)
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let sessionID { items.append(TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID))) }
        items.append(TLV8.Item(type: 0x02, byte: status.rawValue))
        if let endpointAddress { items.append(TLV8.Item(type: 0x03, value: endpointAddress.encoded)) }
        if let videoSRTP { items.append(TLV8.Item(type: 0x04, value: videoSRTP.encoded)) }
        if let audioSRTP { items.append(TLV8.Item(type: 0x05, value: audioSRTP.encoded)) }
        if let videoSSRC { items.append(TLV8.Item(type: 0x06, value: HKSV1799TLV.uint32LE(videoSSRC))) }
        if let audioSSRC { items.append(TLV8.Item(type: 0x07, value: HKSV1799TLV.uint32LE(audioSSRC))) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Setup Endpoints Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07], field: field)
        self.init(
            sessionID: try HKSV1799TLV.optionalUUID(tlv, 0x01, "\(field).Session ID"),
            status: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Status", HKSV1799SetupEndpointsStatus.init(rawValue:)),
            endpointAddress: try HKSV1799TLV.optionalNested(tlv, 0x03, "\(field).Endpoint Address", HKSV1799EndpointAddress.init(tlv:)),
            videoSRTP: try HKSV1799TLV.optionalNested(tlv, 0x04, "\(field).Video SRTP", HKSV1799SRTPKeyingMaterial.init(tlv:)),
            audioSRTP: try HKSV1799TLV.optionalNested(tlv, 0x05, "\(field).Audio SRTP", HKSV1799SRTPKeyingMaterial.init(tlv:)),
            videoSSRC: try HKSV1799TLV.optionalUInt32LE(tlv, 0x06, "\(field).Video SSRC"),
            audioSSRC: try HKSV1799TLV.optionalUInt32LE(tlv, 0x07, "\(field).Audio SSRC")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SetupEndpointsResponse {
        try HKSV1799SetupEndpointsResponse(tlv: data)
    }
}

// MARK: - RTP Streaming Control (00008045)

/// RTP Streaming Control write: type 1 session ID (16-byte UUID), type 2 command, type 3 video
/// tier (uint32), type 4 video SSRC (uint32), type 5 audio tier (uint32), type 6 audio SSRC
/// (uint32). Tier and SSRC fields are present only on Start.
public struct HKSV1799RTPStreamingControlCommand: Sendable, Equatable {
    public var sessionID: UUID
    public var command: HKSV1799RTPStreamingCommand
    public var videoTier: UInt32?
    public var videoSSRC: UInt32?
    public var audioTier: UInt32?
    public var audioSSRC: UInt32?

    public init(
        sessionID: UUID,
        command: HKSV1799RTPStreamingCommand,
        videoTier: UInt32? = nil,
        videoSSRC: UInt32? = nil,
        audioTier: UInt32? = nil,
        audioSSRC: UInt32? = nil
    ) {
        self.sessionID = sessionID
        self.command = command
        self.videoTier = videoTier
        self.videoSSRC = videoSSRC
        self.audioTier = audioTier
        self.audioSSRC = audioSSRC
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID)),
            TLV8.Item(type: 0x02, byte: command.rawValue),
        ]
        if let videoTier { items.append(TLV8.Item(type: 0x03, value: HKSV1799TLV.uint32LE(videoTier))) }
        if let videoSSRC { items.append(TLV8.Item(type: 0x04, value: HKSV1799TLV.uint32LE(videoSSRC))) }
        if let audioTier { items.append(TLV8.Item(type: 0x05, value: HKSV1799TLV.uint32LE(audioTier))) }
        if let audioSSRC { items.append(TLV8.Item(type: 0x06, value: HKSV1799TLV.uint32LE(audioSSRC))) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "RTP Streaming Control"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05, 0x06], field: field)
        self.init(
            sessionID: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Session ID"),
            command: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Command", HKSV1799RTPStreamingCommand.init(rawValue:)),
            videoTier: try HKSV1799TLV.optionalUInt32LE(tlv, 0x03, "\(field).Video Tier"),
            videoSSRC: try HKSV1799TLV.optionalUInt32LE(tlv, 0x04, "\(field).Video SSRC"),
            audioTier: try HKSV1799TLV.optionalUInt32LE(tlv, 0x05, "\(field).Audio Tier"),
            audioSSRC: try HKSV1799TLV.optionalUInt32LE(tlv, 0x06, "\(field).Audio SSRC")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799RTPStreamingControlCommand {
        try HKSV1799RTPStreamingControlCommand(tlv: data)
    }
}

/// RTP Streaming Control read/response: type 1 session ID (optional), type 2 status.
public struct HKSV1799RTPStreamingControlResponse: Sendable, Equatable {
    public var sessionID: UUID?
    public var status: HKSV1799RTPStreamingStatus

    public init(sessionID: UUID? = nil, status: HKSV1799RTPStreamingStatus) {
        self.sessionID = sessionID
        self.status = status
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let sessionID { items.append(TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID))) }
        items.append(TLV8.Item(type: 0x02, byte: status.rawValue))
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "RTP Streaming Control Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            sessionID: try HKSV1799TLV.optionalUUID(tlv, 0x01, "\(field).Session ID"),
            status: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Status", HKSV1799RTPStreamingStatus.init(rawValue:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799RTPStreamingControlResponse {
        try HKSV1799RTPStreamingControlResponse(tlv: data)
    }
}

// MARK: - WebRTC

/// Solicit Offer / Reoffer options nested TLV: type 1 SFrame enabled (bool).
public struct HKSV1799SolicitOfferOptions: Sendable, Equatable {
    public var sframeEnabled: Bool

    public init(sframeEnabled: Bool) {
        self.sframeEnabled = sframeEnabled
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.bool(sframeEnabled))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Solicit Offer Options"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        // An empty options TLV (or a missing flag) leaves SFrame enabled:
        // the accessory always offers an SFrame configuration.
        self.init(sframeEnabled: try HKSV1799TLV.optionalBool(tlv, 0x01, "\(field).SFrame Enabled") ?? true)
    }

    public static func decode(_ data: Data) throws -> HKSV1799SolicitOfferOptions {
        try HKSV1799SolicitOfferOptions(tlv: data)
    }
}

/// Solicit Offer write (characteristic `00008053`): type 1 options (nested).
public struct HKSV1799SolicitOfferRequest: Sendable, Equatable {
    public var options: HKSV1799SolicitOfferOptions

    public init(options: HKSV1799SolicitOfferOptions) {
        self.options = options
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: options.encoded)]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Solicit Offer Request"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        // Hubs send an empty solicit (no type 1); treat it as default
        // options instead of rejecting the write.
        guard let optionsData = try HKSV1799TLV.optionalData(tlv, 0x01, "\(field).Options") else {
            self.init(options: HKSV1799SolicitOfferOptions(sframeEnabled: true))
            return
        }
        self.init(options: try HKSV1799SolicitOfferOptions(tlv: optionsData))
    }

    public static func decode(_ data: Data) throws -> HKSV1799SolicitOfferRequest {
        try HKSV1799SolicitOfferRequest(tlv: data)
    }
}

/// One ICE candidate: type 1 candidate (string), type 2 SDP mid (string, optional),
/// type 3 SDP m-line index (uint16, optional).
public struct HKSV1799IceCandidate: Sendable, Equatable {
    public var candidate: String
    public var sdpMid: String?
    public var sdpMLineIndex: UInt16?

    public init(candidate: String, sdpMid: String? = nil, sdpMLineIndex: UInt16? = nil) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [TLV8.Item(type: 0x01, string: candidate)]
        if let sdpMid { items.append(TLV8.Item(type: 0x02, string: sdpMid)) }
        if let sdpMLineIndex { items.append(TLV8.Item(type: 0x03, value: HKSV1799TLV.uint16LE(sdpMLineIndex))) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "ICE Candidate"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            candidate: try HKSV1799TLV.requireString(tlv, 0x01, "\(field).Candidate"),
            sdpMid: try HKSV1799TLV.optionalString(tlv, 0x02, "\(field).SDP Mid"),
            sdpMLineIndex: try HKSV1799TLV.optionalUInt16LE(tlv, 0x03, "\(field).SDP m-line Index")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799IceCandidate {
        try HKSV1799IceCandidate(tlv: data)
    }
}

/// SFrame configuration nested TLV: type 1 key (data), type 2 KID (uint64).
public struct HKSV1799SFrameConfiguration: Sendable, Equatable {
    public var key: Data
    public var kid: UInt64

    public init(key: Data, kid: UInt64) {
        self.key = key
        self.kid = kid
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: key),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint64LE(kid)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "SFrame Configuration"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            key: try HKSV1799TLV.requireData(tlv, 0x01, "\(field).Key"),
            kid: try HKSV1799TLV.requireUInt64LE(tlv, 0x02, "\(field).KID")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SFrameConfiguration {
        try HKSV1799SFrameConfiguration(tlv: data)
    }
}

/// Solicit Offer response: type 1 session ID (optional), type 2 SDP offer (string, optional),
/// type 3 candidates (list), type 4 status, type 5 SFrame configuration (optional).
public struct HKSV1799SolicitOfferResponse: Sendable, Equatable {
    public var sessionID: UUID?
    public var sdpOffer: String?
    public var candidates: [HKSV1799IceCandidate]
    public var status: HKSV1799WebRTCSolicitStatus
    public var sframeConfiguration: HKSV1799SFrameConfiguration?

    public init(
        sessionID: UUID? = nil,
        sdpOffer: String? = nil,
        candidates: [HKSV1799IceCandidate] = [],
        status: HKSV1799WebRTCSolicitStatus,
        sframeConfiguration: HKSV1799SFrameConfiguration? = nil
    ) {
        self.sessionID = sessionID
        self.sdpOffer = sdpOffer
        self.candidates = candidates
        self.status = status
        self.sframeConfiguration = sframeConfiguration
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let sessionID { items.append(TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID))) }
        if let sdpOffer { items.append(TLV8.Item(type: 0x02, string: sdpOffer)) }
        items.append(contentsOf: HKSV1799TLV.listItems(0x03, candidates.map(\.encoded)))
        items.append(TLV8.Item(type: 0x04, byte: status.rawValue))
        if let sframeConfiguration { items.append(TLV8.Item(type: 0x05, value: sframeConfiguration.encoded)) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Solicit Offer Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04, 0x05], field: field)
        let candidates = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x03, field: "\(field).Candidates")
            .map { try HKSV1799IceCandidate(tlv: $0.encoded) }
        self.init(
            sessionID: try HKSV1799TLV.optionalUUID(tlv, 0x01, "\(field).Session ID"),
            sdpOffer: try HKSV1799TLV.optionalString(tlv, 0x02, "\(field).SDP Offer"),
            candidates: candidates,
            status: try HKSV1799TLV.requireEnum(tlv, 0x04, "\(field).Status", HKSV1799WebRTCSolicitStatus.init(rawValue:)),
            sframeConfiguration: try HKSV1799TLV.optionalNested(tlv, 0x05, "\(field).SFrame Configuration", HKSV1799SFrameConfiguration.init(tlv:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799SolicitOfferResponse {
        try HKSV1799SolicitOfferResponse(tlv: data)
    }
}

/// Provide Answer write (characteristic `00008054`): type 1 session ID, type 2 SDP answer,
/// type 3 candidates (list).
public struct HKSV1799ProvideAnswerRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var sdpAnswer: String
    public var candidates: [HKSV1799IceCandidate]

    public init(sessionID: UUID, sdpAnswer: String, candidates: [HKSV1799IceCandidate] = []) {
        self.sessionID = sessionID
        self.sdpAnswer = sdpAnswer
        self.candidates = candidates
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID)),
            TLV8.Item(type: 0x02, string: sdpAnswer),
        ] + HKSV1799TLV.listItems(0x03, candidates.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Provide Answer Request"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        let candidates = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x03, field: "\(field).Candidates")
            .map { try HKSV1799IceCandidate(tlv: $0.encoded) }
        self.init(
            sessionID: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Session ID"),
            sdpAnswer: try HKSV1799TLV.requireString(tlv, 0x02, "\(field).SDP Answer"),
            candidates: candidates
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799ProvideAnswerRequest {
        try HKSV1799ProvideAnswerRequest(tlv: data)
    }
}

/// WebRTC session status response (Provide Answer, Streaming Control, Update Session):
/// type 1 session ID (optional), type 2 status.
public struct HKSV1799WebRTCSessionStatus: Sendable, Equatable {
    public var sessionID: UUID?
    public var status: HKSV1799WebRTCStatus

    public init(sessionID: UUID? = nil, status: HKSV1799WebRTCStatus) {
        self.sessionID = sessionID
        self.status = status
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let sessionID { items.append(TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID))) }
        items.append(TLV8.Item(type: 0x02, byte: status.rawValue))
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "WebRTC Session Status"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            sessionID: try HKSV1799TLV.optionalUUID(tlv, 0x01, "\(field).Session ID"),
            status: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Status", HKSV1799WebRTCStatus.init(rawValue:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCSessionStatus {
        try HKSV1799WebRTCSessionStatus(tlv: data)
    }
}

/// WebRTC Streaming Control write (characteristic `00008056`): type 1 session ID, type 2 command.
public struct HKSV1799WebRTCStreamingControlCommand: Sendable, Equatable {
    public var sessionID: UUID
    public var command: HKSV1799WebRTCCommand

    public init(sessionID: UUID, command: HKSV1799WebRTCCommand) {
        self.sessionID = sessionID
        self.command = command
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID)),
            TLV8.Item(type: 0x02, byte: command.rawValue),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "WebRTC Streaming Control"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            sessionID: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Session ID"),
            command: try HKSV1799TLV.requireEnum(tlv, 0x02, "\(field).Command", HKSV1799WebRTCCommand.init(rawValue:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCStreamingControlCommand {
        try HKSV1799WebRTCStreamingControlCommand(tlv: data)
    }
}

/// Reoffer write (characteristic `00008058`): type 1 session ID, type 2 SDP offer,
/// type 3 options (nested).
public struct HKSV1799WebRTCReofferRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var sdpOffer: String
    public var options: HKSV1799SolicitOfferOptions

    public init(sessionID: UUID, sdpOffer: String, options: HKSV1799SolicitOfferOptions) {
        self.sessionID = sessionID
        self.sdpOffer = sdpOffer
        self.options = options
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID)),
            TLV8.Item(type: 0x02, string: sdpOffer),
            TLV8.Item(type: 0x03, value: options.encoded),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Reoffer Request"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            sessionID: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Session ID"),
            sdpOffer: try HKSV1799TLV.requireString(tlv, 0x02, "\(field).SDP Offer"),
            // Hubs leave the options out.
            options: try HKSV1799TLV.optionalData(tlv, 0x03, "\(field).Options")
                .map { try HKSV1799SolicitOfferOptions(tlv: $0) } ?? HKSV1799SolicitOfferOptions(sframeEnabled: true)
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCReofferRequest {
        try HKSV1799WebRTCReofferRequest(tlv: data)
    }
}

/// Reoffer response: type 1 session ID (optional), type 2 SDP answer (optional), type 3 status
/// (note: status is tag 3 here), type 4 SFrame configuration (optional).
public struct HKSV1799WebRTCReofferResponse: Sendable, Equatable {
    public var sessionID: UUID?
    public var sdpAnswer: String?
    public var status: HKSV1799WebRTCStatus
    public var sframeConfiguration: HKSV1799SFrameConfiguration?

    public init(
        sessionID: UUID? = nil,
        sdpAnswer: String? = nil,
        status: HKSV1799WebRTCStatus,
        sframeConfiguration: HKSV1799SFrameConfiguration? = nil
    ) {
        self.sessionID = sessionID
        self.sdpAnswer = sdpAnswer
        self.status = status
        self.sframeConfiguration = sframeConfiguration
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let sessionID { items.append(TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID))) }
        if let sdpAnswer { items.append(TLV8.Item(type: 0x02, string: sdpAnswer)) }
        items.append(TLV8.Item(type: 0x03, byte: status.rawValue))
        if let sframeConfiguration { items.append(TLV8.Item(type: 0x04, value: sframeConfiguration.encoded)) }
        return TLV8(items).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Reoffer Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03, 0x04], field: field)
        self.init(
            sessionID: try HKSV1799TLV.optionalUUID(tlv, 0x01, "\(field).Session ID"),
            sdpAnswer: try HKSV1799TLV.optionalString(tlv, 0x02, "\(field).SDP Answer"),
            status: try HKSV1799TLV.requireEnum(tlv, 0x03, "\(field).Status", HKSV1799WebRTCStatus.init(rawValue:)),
            sframeConfiguration: try HKSV1799TLV.optionalNested(tlv, 0x04, "\(field).SFrame Configuration", HKSV1799SFrameConfiguration.init(tlv:))
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCReofferResponse {
        try HKSV1799WebRTCReofferResponse(tlv: data)
    }
}

/// One receive key to add in an Update Session request: type 1 key (data), type 2 KID (uint64).
public struct HKSV1799WebRTCReceiveKey: Sendable, Equatable {
    public var key: Data
    public var kid: UInt64

    public init(key: Data, kid: UInt64) {
        self.key = key
        self.kid = kid
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: key),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint64LE(kid)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "WebRTC Receive Key"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            key: try HKSV1799TLV.requireData(tlv, 0x01, "\(field).Key"),
            kid: try HKSV1799TLV.requireUInt64LE(tlv, 0x02, "\(field).KID")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCReceiveKey {
        try HKSV1799WebRTCReceiveKey(tlv: data)
    }
}

/// One KID to remove in an Update Session request: nested TLV with type 1 KID (uint64).
public struct HKSV1799WebRTCReceiveKeyID: Sendable, Equatable {
    public var kid: UInt64

    public init(kid: UInt64) {
        self.kid = kid
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(kid))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "WebRTC Receive Key ID"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(kid: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).KID"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCReceiveKeyID {
        try HKSV1799WebRTCReceiveKeyID(tlv: data)
    }
}

/// Update Session write (characteristic `0000805C`): type 1 session ID,
/// type 2 receive keys to add (list), type 3 receive KIDs to remove (list).
/// The response is `HKSV1799WebRTCSessionStatus`.
public struct HKSV1799WebRTCUpdateSessionRequest: Sendable, Equatable {
    public var sessionID: UUID
    public var receiveKeysToAdd: [HKSV1799WebRTCReceiveKey]
    public var receiveKIDsToRemove: [HKSV1799WebRTCReceiveKeyID]

    public init(
        sessionID: UUID,
        receiveKeysToAdd: [HKSV1799WebRTCReceiveKey] = [],
        receiveKIDsToRemove: [HKSV1799WebRTCReceiveKeyID] = []
    ) {
        self.sessionID = sessionID
        self.receiveKeysToAdd = receiveKeysToAdd
        self.receiveKIDsToRemove = receiveKIDsToRemove
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HAPUUIDBytes.data(from: sessionID)),
        ] + HKSV1799TLV.listItems(0x02, receiveKeysToAdd.map(\.encoded))
            + HKSV1799TLV.listItems(0x03, receiveKIDsToRemove.map(\.encoded))).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "WebRTC Update Session Request"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        let keysToAdd = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x02, field: "\(field).Receive Keys To Add")
            .map { try HKSV1799WebRTCReceiveKey(tlv: $0.encoded) }
        let kidsToRemove = try HKSV1799TLV.nestedListEntries(from: tlv, type: 0x03, field: "\(field).Receive KIDs To Remove")
            .map { try HKSV1799WebRTCReceiveKeyID(tlv: $0.encoded) }
        self.init(
            sessionID: try HKSV1799TLV.requireUUID(tlv, 0x01, "\(field).Session ID"),
            receiveKeysToAdd: keysToAdd,
            receiveKIDsToRemove: kidsToRemove
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799WebRTCUpdateSessionRequest {
        try HKSV1799WebRTCUpdateSessionRequest(tlv: data)
    }
}

// MARK: - Camera Key (00008051, 00008052)

/// Camera Key (characteristic `00008051`, write): type 1 key (data), type 2 key number (uint64).
public struct HKSV1799CameraKey: Sendable, Equatable {
    public var key: Data
    public var keyNumber: UInt64

    public init(key: Data, keyNumber: UInt64) {
        self.key = key
        self.keyNumber = keyNumber
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: key),
            TLV8.Item(type: 0x02, value: HKSV1799TLV.uint64LE(keyNumber)),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Key"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            key: try HKSV1799TLV.requireData(tlv, 0x01, "\(field).Key"),
            keyNumber: try HKSV1799TLV.requireUInt64LE(tlv, 0x02, "\(field).Key Number")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraKey {
        try HKSV1799CameraKey(tlv: data)
    }
}

/// Camera Key ID (characteristic `00008052`): type 1 key ID (uint64).
public struct HKSV1799CameraKeyID: Sendable, Equatable {
    public var keyID: UInt64

    public init(keyID: UInt64) {
        self.keyID = keyID
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.uint64LE(keyID))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Key ID"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(keyID: try HKSV1799TLV.requireUInt64LE(tlv, 0x01, "\(field).Key ID"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraKeyID {
        try HKSV1799CameraKeyID(tlv: data)
    }
}

// MARK: - Camera Client Certificate Management (00008081-00008083)

/// Camera Client CSR write (characteristic `00008081`): type 1 nonce (32-byte data).
public struct HKSV1799CameraClientCSRRequest: Sendable, Equatable {
    public static let nonceByteCount = 32

    public var nonce: Data

    public init(nonce: Data) {
        self.nonce = nonce
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: nonce)]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Client CSR Request"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        let nonce = try HKSV1799TLV.requireData(tlv, 0x01, "\(field).Nonce")
        guard nonce.count == Self.nonceByteCount else {
            throw HKSV1799Error.invalidFieldLength(field: "\(field).Nonce", expected: "32", actual: nonce.count)
        }
        self.init(nonce: nonce)
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraClientCSRRequest {
        try HKSV1799CameraClientCSRRequest(tlv: data)
    }
}

/// Camera Client CSR response: type 1 CSR (DER data), type 2 nonce signature (data).
public struct HKSV1799CameraClientCSRResponse: Sendable, Equatable {
    public var csr: Data
    public var nonceSignature: Data

    public init(csr: Data, nonceSignature: Data) {
        self.csr = csr
        self.nonceSignature = nonceSignature
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: csr),
            TLV8.Item(type: 0x02, value: nonceSignature),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Client CSR Response"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            csr: try HKSV1799TLV.requireData(tlv, 0x01, "\(field).CSR"),
            nonceSignature: try HKSV1799TLV.requireData(tlv, 0x02, "\(field).Nonce Signature")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraClientCSRResponse {
        try HKSV1799CameraClientCSRResponse(tlv: data)
    }
}

/// Camera Client Certificate write (characteristic `00008082`): type 1 client certificate
/// (DER data), type 2 CA certificate (DER data).
public struct HKSV1799CameraClientCertificate: Sendable, Equatable {
    public var clientCertificate: Data
    public var ca: Data

    public init(clientCertificate: Data, ca: Data) {
        self.clientCertificate = clientCertificate
        self.ca = ca
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: clientCertificate),
            TLV8.Item(type: 0x02, value: ca),
        ]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Client Certificate"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            clientCertificate: try HKSV1799TLV.requireData(tlv, 0x01, "\(field).Client Certificate"),
            ca: try HKSV1799TLV.requireData(tlv, 0x02, "\(field).CA Certificate")
        )
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraClientCertificate {
        try HKSV1799CameraClientCertificate(tlv: data)
    }
}

/// Camera Client Certificate Status (characteristic `00008083`): type 1 needs update (bool).
public struct HKSV1799CameraClientCertificateStatus: Sendable, Equatable {
    public var needsUpdate: Bool

    public init(needsUpdate: Bool) {
        self.needsUpdate = needsUpdate
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSV1799TLV.bool(needsUpdate))]).encoded
    }

    public func encode() -> Data { encoded }

    public init(tlv data: Data) throws {
        let field = "Camera Client Certificate Status"
        let tlv = try HKSV1799TLV.decode(data, field: field)
        try HKSV1799TLV.validate(tlv, allowed: [0x01], field: field)
        self.init(needsUpdate: try HKSV1799TLV.requireBool(tlv, 0x01, "\(field).Needs Update"))
    }

    public static func decode(_ data: Data) throws -> HKSV1799CameraClientCertificateStatus {
        try HKSV1799CameraClientCertificateStatus(tlv: data)
    }
}
