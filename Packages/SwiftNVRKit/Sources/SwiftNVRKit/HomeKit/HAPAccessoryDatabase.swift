import Foundation

// MARK: - UUID helpers

/// Conversion between short HAP type identifiers (`"110"`, `"3E"`) and full HAP UUIDs
/// (`"00000110-0000-1000-8000-0026BB765291"`).
public enum HAPUUID {
    public static let baseSuffix = "-0000-1000-8000-0026BB765291"

    /// Canonical HAP JSON form: short uppercase hex without leading zeros for Apple-defined types,
    /// otherwise the trimmed input.
    public static func canonical(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var upper = trimmed.uppercased()
        if upper.hasPrefix("0X") {
            upper.removeFirst(2)
        }
        if upper.hasSuffix(baseSuffix) {
            let prefix = String(upper.dropLast(baseSuffix.count))
            if prefix.count == 8, let value = UInt32(prefix, radix: 16) {
                return String(value, radix: 16, uppercase: true)
            }
            return upper
        }
        if upper.count <= 8, let value = UInt32(upper, radix: 16) {
            return String(value, radix: 16, uppercase: true)
        }
        return trimmed
    }

    /// Full HAP UUID string for a short or full type identifier.
    public static func full(_ raw: String) -> String {
        let canonical = canonical(raw)
        if canonical.count <= 8, let value = UInt32(canonical, radix: 16) {
            return String(format: "%08X", value) + baseSuffix
        }
        return canonical
    }
}

/// Apple-defined HAP service types used by the bridge and camera profiles.
public enum HAPServiceType {
    public static let accessoryInformation = "3E"
    public static let protocolInformation = "A2"
    public static let cameraRTPStreamManagement = "110"
    public static let cameraRecordingManagement = "204"
    public static let cameraOperatingMode = "21A"
    /// HKSV 17.99 Camera Global Operating Mode (guide §3.2).
    public static let cameraGlobalOperatingMode = "8032"
    public static let dataStreamTransportManagement = "129"
    public static let motionSensor = "85"
    public static let microphone = "112"
    public static let speaker = "113"
    public static let doorbell = "121"
}

/// Apple-defined HAP characteristic types used by the bridge and camera profiles.
public enum HAPCharacteristicType {
    // Accessory Information / Protocol Information
    public static let identify = "14"
    public static let manufacturer = "20"
    public static let model = "21"
    public static let name = "23"
    public static let serialNumber = "30"
    public static let version = "37"
    public static let firmwareRevision = "52"
    public static let hardwareRevision = "53"
    public static let softwareRevision = "54"

    // Generic
    public static let active = "B0"
    public static let statusActive = "75"
    public static let motionDetected = "22"
    public static let programmableSwitchEvent = "73"

    // Camera RTP Stream Management
    public static let supportedVideoStreamConfiguration = "114"
    public static let supportedAudioStreamConfiguration = "115"
    public static let supportedRTPConfiguration = "116"
    public static let selectedRTPStreamConfiguration = "117"
    public static let setupEndpoints = "118"
    public static let streamingStatus = "120"

    // Camera Operating Mode
    public static let homeKitCameraActive = "21B"
    public static let thirdPartyCameraActive = "21C"
    public static let cameraOperatingModeIndicator = "21D"
    public static let eventSnapshotsActive = "223"
    public static let diagonalFieldOfView = "224"
    public static let periodicSnapshotsActive = "225"
    public static let nightVision = "11B"
    public static let manuallyDisabled = "227"

    // Camera Recording Management
    public static let supportedCameraRecordingConfiguration = "205"
    public static let supportedVideoRecordingConfiguration = "206"
    public static let supportedAudioRecordingConfiguration = "207"
    public static let selectedCameraRecordingConfiguration = "209"
    public static let recordingAudioActive = "226"

    // Data Stream Transport Management
    public static let supportedDataStreamTransportConfiguration = "130"
    public static let setupDataStreamTransport = "131"

    // Audio
    public static let mute = "11A"
    public static let volume = "119"
}

// MARK: - HAP status codes

/// HAP status codes used in `/characteristics` responses and as top-level `{"status": ...}` errors.
public enum HAPStatus: Int, Sendable, Equatable, Error, Codable {
    case success = 0
    case insufficientPrivileges = -70401
    case unableToCommunicate = -70402
    case busy = -70403
    case readOnly = -70404
    case writeOnly = -70405
    case notificationNotSupported = -70406
    case outOfResources = -70407
    case operationTimedOut = -70408
    case resourceDoesNotExist = -70409
    case invalidValueInRequest = -70410
    case insufficientAuthorization = -70411
}

// MARK: - JSON value

/// A JSON value as carried in HAP JSON bodies (characteristic values, event payloads, queries).
public enum HAPJSONValue: Sendable, Equatable, Codable, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByNilLiteral {
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case array([HAPJSONValue])
    case object([String: HAPJSONValue])
    case null

    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(nilLiteral: ()) { self = .null }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(UInt64.self) {
            self = .uint(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([HAPJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: HAPJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .uint(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    /// Boolean interpretation: `true`/`false`, or integers/doubles equal to 0 or 1.
    public var boolValue: Bool? {
        switch self {
        case .bool(let value): return value
        case .int(let value) where value == 0 || value == 1: return value == 1
        case .uint(let value) where value == 0 || value == 1: return value == 1
        case .double(let value) where value == 0 || value == 1: return value == 1
        default: return nil
        }
    }

    public var intValue: Int64? {
        switch self {
        case .int(let value): return value
        case .uint(let value) where value <= UInt64(Int64.max): return Int64(value)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .uint(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var arrayValue: [HAPJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: HAPJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> HAPJSONValue? {
        objectValue?[key]
    }
}

// MARK: - Characteristic formats, values and permissions

public enum HAPCharacteristicFormat: String, Codable, Sendable, CaseIterable {
    case bool, uint8, uint16, uint32, uint64, int, float, string, tlv8, data

    /// Validates and converts a JSON value written by a controller into a typed characteristic value.
    ///
    /// Booleans accept `true`/`false` and `0`/`1`; integer formats require an integer in range;
    /// `tlv8` and `data` expect Base64 strings. Violations return ``HAPStatus/invalidValueInRequest``.
    public func decode(_ json: HAPJSONValue, for characteristic: HAPCharacteristic) -> Result<HAPCharacteristicValue, HAPStatus> {
        func fail() -> Result<HAPCharacteristicValue, HAPStatus> { .failure(.invalidValueInRequest) }
        func unsignedValue() -> UInt64? {
            switch json {
            case .int(let value) where value >= 0: return UInt64(value)
            case .uint(let value): return value
            // Apple controllers send JSON booleans for 0/1-valued uint8 characteristics
            // (for example EventSnapshotsActive / PeriodicSnapshotsActive).
            case .bool(let flag): return flag ? 1 : 0
            default: return nil
            }
        }
        func checkRange(_ value: Double) -> Bool {
            if let minimum = characteristic.minValue, value < minimum { return false }
            if let maximum = characteristic.maxValue, value > maximum { return false }
            return true
        }

        switch self {
        case .bool:
            guard let value = json.boolValue else { return fail() }
            return .success(.bool(value))
        case .uint8:
            guard let value = unsignedValue(), value <= UInt64(UInt8.max), checkRange(Double(value)) else { return fail() }
            return .success(.uint(value))
        case .uint16:
            guard let value = unsignedValue(), value <= UInt64(UInt16.max), checkRange(Double(value)) else { return fail() }
            return .success(.uint(value))
        case .uint32:
            guard let value = unsignedValue(), value <= UInt64(UInt32.max), checkRange(Double(value)) else { return fail() }
            return .success(.uint(value))
        case .uint64:
            guard let value = unsignedValue(), checkRange(Double(value)) else { return fail() }
            return .success(.uint(value))
        case .int:
            guard let value = json.intValue, let intValue = Int32(exactly: value), checkRange(Double(intValue)) else { return fail() }
            return .success(.int(intValue))
        case .float:
            guard let value = json.doubleValue, value.isFinite, checkRange(value) else { return fail() }
            return .success(.float(value))
        case .string:
            guard let value = json.stringValue else { return fail() }
            let maximum = characteristic.maxLen ?? 64
            guard value.utf8.count <= maximum else { return fail() }
            return .success(.string(value))
        case .tlv8:
            guard let string = json.stringValue, let data = Data(base64Encoded: string) else { return fail() }
            return .success(.tlv8(data))
        case .data:
            guard let string = json.stringValue, let data = Data(base64Encoded: string) else { return fail() }
            let maximum = characteristic.maxDataLen ?? 2_097_152
            guard data.count <= maximum else { return fail() }
            return .success(.data(data))
        }
    }
}

/// A typed characteristic value exchanged with the accessory delegate.
public enum HAPCharacteristicValue: Sendable, Equatable {
    case bool(Bool)
    case uint(UInt64)
    case int(Int32)
    case float(Double)
    case string(String)
    case tlv8(Data)
    case data(Data)

    /// JSON representation for `/characteristics` and `EVENT` payloads. TLV8 and data values are
    /// Base64-encoded strings.
    public var jsonValue: HAPJSONValue {
        switch self {
        case .bool(let value): return .bool(value)
        case .uint(let value): return value <= UInt64(Int64.max) ? .int(Int64(value)) : .uint(value)
        case .int(let value): return .int(Int64(value))
        case .float(let value): return .double(value)
        case .string(let value): return .string(value)
        case .tlv8(let data), .data(let data): return .string(data.base64EncodedString())
        }
    }
}

/// Characteristic permissions (`perms` in HAP JSON).
public struct HAPCharacteristicPermissions: OptionSet, Sendable, Hashable, Codable {
    public let rawValue: UInt16

    public init(rawValue: UInt16) {
        self.rawValue = rawValue
    }

    public static let pairedRead = HAPCharacteristicPermissions(rawValue: 1 << 0)
    public static let pairedWrite = HAPCharacteristicPermissions(rawValue: 1 << 1)
    public static let notify = HAPCharacteristicPermissions(rawValue: 1 << 2)
    public static let additionalAuthorization = HAPCharacteristicPermissions(rawValue: 1 << 3)
    public static let timedWrite = HAPCharacteristicPermissions(rawValue: 1 << 4)
    public static let writeResponse = HAPCharacteristicPermissions(rawValue: 1 << 5)
    public static let hidden = HAPCharacteristicPermissions(rawValue: 1 << 6)

    private static let ordered: [(HAPCharacteristicPermissions, String)] = [
        (.pairedRead, "pr"), (.pairedWrite, "pw"), (.notify, "ev"), (.additionalAuthorization, "aa"),
        (.timedWrite, "tw"), (.writeResponse, "wr"), (.hidden, "hd"),
    ]

    /// HAP JSON permission strings, for example `["pr", "pw", "ev"]`.
    public var jsonValues: [String] {
        Self.ordered.filter { contains($0.0) }.map(\.1)
    }

    public init(jsonValues: [String]) {
        var permissions: HAPCharacteristicPermissions = []
        for value in jsonValues {
            switch value {
            case "pr": permissions.insert(.pairedRead)
            case "pw": permissions.insert(.pairedWrite)
            case "ev": permissions.insert(.notify)
            case "aa": permissions.insert(.additionalAuthorization)
            case "tw": permissions.insert(.timedWrite)
            case "wr": permissions.insert(.writeResponse)
            case "hd": permissions.insert(.hidden)
            default: break
            }
        }
        self = permissions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(jsonValues: try container.decode([String].self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(jsonValues)
    }
}

// MARK: - Accessory database model

/// One characteristic in the accessory database.
///
/// `iid` is unique among all services and characteristics of its accessory. `type` is stored in
/// canonical short form (`"23"`, `"110"`) for Apple-defined types. Optional metadata (`unit`,
/// `minValue`, ...) is returned for `GET /characteristics?meta=1`.
public struct HAPCharacteristic: Codable, Sendable, Equatable {
    public var iid: Int
    public var type: String
    public var perms: HAPCharacteristicPermissions
    public var format: HAPCharacteristicFormat
    /// Static value included in `/accessories` (for paired-read characteristics) when known.
    /// Dynamic values come from ``HAPAccessoryDelegate/readCharacteristic(_:)``.
    public var value: HAPJSONValue?
    public var unit: String?
    public var minValue: Double?
    public var maxValue: Double?
    public var minStep: Double?
    public var maxLen: Int?
    public var maxDataLen: Int?

    public init(
        iid: Int,
        type: String,
        perms: HAPCharacteristicPermissions,
        format: HAPCharacteristicFormat,
        value: HAPJSONValue? = nil,
        unit: String? = nil,
        minValue: Double? = nil,
        maxValue: Double? = nil,
        minStep: Double? = nil,
        maxLen: Int? = nil,
        maxDataLen: Int? = nil
    ) {
        self.iid = iid
        self.type = HAPUUID.canonical(type)
        self.perms = perms
        self.format = format
        self.value = value
        self.unit = unit
        self.minValue = minValue
        self.maxValue = maxValue
        self.minStep = minStep
        self.maxLen = maxLen
        self.maxDataLen = maxDataLen
    }
}

/// One service in the accessory database.
public struct HAPService: Codable, Sendable, Equatable {
    public var iid: Int
    public var type: String
    public var characteristics: [HAPCharacteristic]
    /// Marks the primary service of an accessory (`"primary": true`).
    public var primary: Bool?
    /// Instance IDs of services linked to this service (`"linked": [iid, ...]`), for example a
    /// camera recording service linked to its MotionSensor and DataStreamTransportManagement.
    public var linkedServices: [Int]

    public init(
        iid: Int,
        type: String,
        characteristics: [HAPCharacteristic],
        primary: Bool? = nil,
        linkedServices: [Int] = []
    ) {
        self.iid = iid
        self.type = HAPUUID.canonical(type)
        self.characteristics = characteristics
        self.primary = primary
        self.linkedServices = linkedServices
    }

    private enum CodingKeys: String, CodingKey {
        case iid, type, characteristics, primary, linkedServices
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.iid = try container.decode(Int.self, forKey: .iid)
        self.type = try container.decode(String.self, forKey: .type)
        self.characteristics = try container.decode([HAPCharacteristic].self, forKey: .characteristics)
        self.primary = try container.decodeIfPresent(Bool.self, forKey: .primary)
        self.linkedServices = try container.decodeIfPresent([Int].self, forKey: .linkedServices) ?? []
    }
}

/// One accessory (the bridge itself is `aid` 1; bridged cameras are `aid` 2, 3, ...).
public struct HAPAccessory: Codable, Sendable, Equatable {
    public var aid: Int
    public var services: [HAPService]

    public init(aid: Int, services: [HAPService]) {
        self.aid = aid
        self.services = services
    }
}

/// The complete accessory database served by `GET /accessories`.
public struct HAPAccessoryDatabase: Codable, Sendable, Equatable {
    public var accessories: [HAPAccessory]

    public init(accessories: [HAPAccessory] = []) {
        self.accessories = accessories
    }

    public func accessory(aid: Int) -> HAPAccessory? {
        accessories.first(where: { $0.aid == aid })
    }

    public func service(aid: Int, iid: Int) -> HAPService? {
        accessory(aid: aid)?.services.first(where: { $0.iid == iid })
    }

    /// Looks up a characteristic by accessory and instance ID. IIDs are unique per accessory across
    /// services, so this matches the HAP addressing scheme.
    public func characteristic(aid: Int, iid: Int) -> HAPCharacteristic? {
        guard let accessory = accessory(aid: aid) else { return nil }
        for service in accessory.services {
            if let characteristic = service.characteristics.first(where: { $0.iid == iid }) {
                return characteristic
            }
        }
        return nil
    }

    /// Encodes the `{"accessories": [...]}` document for `GET /accessories`.
    ///
    /// Characteristic objects carry `iid`, `type`, `perms`, `format`, and `value` (present exactly
    /// when the characteristic is paired-read; `null` when no static value is known).
    public func accessoriesJSONData() throws -> Data {
        let payload = AccessoriesPayload(accessories: accessories.map { accessory in
            AccessoryPayload(aid: accessory.aid, services: accessory.services.map { service in
                ServicePayload(
                    iid: service.iid,
                    type: HAPUUID.canonical(service.type),
                    characteristics: service.characteristics.map { characteristic in
                        // `value` is present exactly for paired-read characteristics; a readable
                        // characteristic without a static value is emitted as JSON `null`.
                        // (Written with an explicit optional because HAPJSONValue is
                        // ExpressibleByNilLiteral, which would otherwise make `nil` ambiguous.)
                        let serializedValue: HAPJSONValue?
                        if characteristic.perms.contains(.pairedRead) {
                            serializedValue = characteristic.value ?? .null
                        } else {
                            serializedValue = nil
                        }
                        return CharacteristicPayload(
                            iid: characteristic.iid,
                            type: HAPUUID.canonical(characteristic.type),
                            perms: characteristic.perms.jsonValues,
                            format: characteristic.format.rawValue,
                            value: serializedValue
                        )
                    },
                    primary: service.primary,
                    linked: service.linkedServices.isEmpty ? nil : service.linkedServices
                )
            })
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(payload)
    }
}

private struct AccessoriesPayload: Encodable {
    let accessories: [AccessoryPayload]
}

private struct AccessoryPayload: Encodable {
    let aid: Int
    let services: [ServicePayload]
}

private struct ServicePayload: Encodable {
    let iid: Int
    let type: String
    let characteristics: [CharacteristicPayload]
    let primary: Bool?
    let linked: [Int]?
}

private struct CharacteristicPayload: Encodable {
    let iid: Int
    let type: String
    let perms: [String]
    let format: String
    let value: HAPJSONValue?
}
