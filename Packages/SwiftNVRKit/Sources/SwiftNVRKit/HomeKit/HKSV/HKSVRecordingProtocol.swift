import Foundation

// MARK: - Errors

/// Errors thrown while encoding or decoding classic HomeKit Secure Video recording configuration TLV8.
public enum HKSVRecordingProtocolError: Error, Equatable, Sendable {
    case malformedTLV(String)
    case missingField(String)
    case invalidFieldLength(field: String, expected: String, actual: Int)
    case invalidValue(field: String, value: String)
    case unsupportedCodec(field: String, rawValue: UInt8)
}

// MARK: - Enumerations

/// Video codec identifier used by the classic Camera Recording Management TLVs.
public enum HKSVVideoCodecType: UInt8, Sendable, Equatable, CaseIterable {
    case h264 = 0
    case hevc = 1

    /// Alias matching the HAP specification's HEVC/H.265 naming.
    public static let h265 = HKSVVideoCodecType.hevc
}

/// Audio codec identifier used by the classic Camera Recording Management TLVs.
public enum HKSVAudioCodecType: UInt8, Sendable, Equatable, CaseIterable {
    case aacLC = 0
    case aacELD = 1
}

/// Audio bitrate mode used by the classic Camera Recording Management TLVs.
public enum HKSVAudioBitrateMode: UInt8, Sendable, Equatable, CaseIterable {
    case variable = 0
    case constant = 1
}

/// Audio sample-rate identifier carried in the classic Camera Recording Management TLVs.
public enum HKSVAudioSampleRate: UInt8, Sendable, Equatable, CaseIterable {
    case khz8 = 0
    case khz16 = 1
    case khz24 = 2
    case khz32 = 3
    case khz44_1 = 4
    case khz48 = 5

    /// Sample rate in hertz.
    public var hertz: Int {
        switch self {
        case .khz8: return 8_000
        case .khz16: return 16_000
        case .khz24: return 24_000
        case .khz32: return 32_000
        case .khz44_1: return 44_100
        case .khz48: return 48_000
        }
    }

    /// Creates a sample-rate identifier from a sample rate in hertz.
    public init?(hertz: Int) {
        switch hertz {
        case 8_000: self = .khz8
        case 16_000: self = .khz16
        case 24_000: self = .khz24
        case 32_000: self = .khz32
        case 44_100: self = .khz44_1
        case 48_000: self = .khz48
        default: return nil
        }
    }
}

// MARK: - TLV helpers

private enum HKSVRecordingTLV {
    static let separatorType: UInt8 = 0x00

    static func uint8(_ value: UInt8) -> Data {
        Data([value])
    }

    static func uint16LE(_ value: UInt16) -> Data {
        littleEndian(value)
    }

    static func uint32LE(_ value: UInt32) -> Data {
        littleEndian(value)
    }

    static func uint64LE(_ value: UInt64) -> Data {
        littleEndian(value)
    }

    static func littleEndian<T: FixedWidthInteger>(_ value: T) -> Data {
        var little = value.littleEndian
        return withUnsafeBytes(of: &little) { Data($0) }
    }

    static func littleEndian<T: FixedWidthInteger>(_ type: T.Type, _ data: Data) -> T {
        var value: T = 0
        let byteCount = MemoryLayout<T>.size
        guard data.count >= byteCount else { return 0 }
        _ = withUnsafeMutableBytes(of: &value) { destination in
            data.copyBytes(to: destination, count: byteCount)
        }
        return T(littleEndian: value)
    }

    /// Repeated TLV list at the current level: one item of `type` per value with a zero-length
    /// type-0 item between consecutive entries. An empty list is one zero-length item of `type`,
    /// matching the HAP-NodeJS reference encoder.
    static func listItems(_ type: UInt8, _ values: [Data]) -> [TLV8.Item] {
        guard !values.isEmpty else { return [TLV8.Item(type: type, value: Data())] }
        var items: [TLV8.Item] = []
        items.reserveCapacity(values.count * 2 - 1)
        for (index, value) in values.enumerated() {
            if index > 0 {
                items.append(TLV8.Item(type: separatorType, value: Data()))
            }
            items.append(TLV8.Item(type: type, value: value))
        }
        return items
    }

    static func list(_ type: UInt8, _ values: [Data]) -> Data {
        TLV8.encode(listItems(type, values))
    }

    static func decode(_ data: Data, field: String) throws -> TLV8 {
        do {
            return try TLV8(data: data)
        } catch {
            throw HKSVRecordingProtocolError.malformedTLV("\(field): TLV8 data is truncated")
        }
    }

    static func validate(_ tlv: TLV8, allowed: Set<UInt8>, field: String) throws {
        for item in tlv.items {
            if item.type == separatorType {
                guard item.value.isEmpty else {
                    throw HKSVRecordingProtocolError.malformedTLV("\(field): non-empty type-0 TLV")
                }
                continue
            }
            guard allowed.contains(item.type) else {
                throw HKSVRecordingProtocolError.malformedTLV("\(field): unexpected TLV type \(item.type)")
            }
        }
    }

    static func requireSingleData(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Data {
        let matching = tlv.items.filter { $0.type == type }
        guard !matching.isEmpty else { throw HKSVRecordingProtocolError.missingField(field) }
        guard matching.count == 1 else {
            throw HKSVRecordingProtocolError.malformedTLV("\(field): duplicate TLV type \(type)")
        }
        return matching[0].value
    }

    static func optionalSingleData(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Data? {
        let matching = tlv.items.filter { $0.type == type }
        guard !matching.isEmpty else { return nil }
        guard matching.count == 1 else {
            throw HKSVRecordingProtocolError.malformedTLV("\(field): duplicate TLV type \(type)")
        }
        return matching[0].value
    }

    static func requireUInt8(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt8 {
        let data = try requireSingleData(tlv, type, field)
        guard data.count == 1, let byte = data.first else {
            throw HKSVRecordingProtocolError.invalidFieldLength(field: field, expected: "1", actual: data.count)
        }
        return byte
    }

    static func requireUInt16LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt16 {
        let data = try requireSingleData(tlv, type, field)
        guard data.count == 2 else {
            throw HKSVRecordingProtocolError.invalidFieldLength(field: field, expected: "2", actual: data.count)
        }
        return littleEndian(UInt16.self, data)
    }

    static func requireUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32 {
        let data = try requireSingleData(tlv, type, field)
        guard data.count == 4 else {
            throw HKSVRecordingProtocolError.invalidFieldLength(field: field, expected: "4", actual: data.count)
        }
        return littleEndian(UInt32.self, data)
    }

    static func optionalUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32? {
        guard let data = try optionalSingleData(tlv, type, field) else { return nil }
        guard data.count == 4 else {
            throw HKSVRecordingProtocolError.invalidFieldLength(field: field, expected: "4", actual: data.count)
        }
        return littleEndian(UInt32.self, data)
    }

    static func requireUInt64LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt64 {
        let data = try requireSingleData(tlv, type, field)
        guard data.count == 8 else {
            throw HKSVRecordingProtocolError.invalidFieldLength(field: field, expected: "8", actual: data.count)
        }
        return littleEndian(UInt64.self, data)
    }

    static func requireEnum<T: RawRepresentable>(
        _ tlv: TLV8,
        _ type: UInt8,
        _ field: String,
        as type_: T.Type
    ) throws -> T where T.RawValue == UInt8 {
        let raw = try requireUInt8(tlv, type, field)
        guard let value = T(rawValue: raw) else {
            throw HKSVRecordingProtocolError.invalidValue(field: field, value: "\(raw)")
        }
        return value
    }

    static func requireVideoCodec(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> HKSVVideoCodecType {
        let raw = try requireUInt8(tlv, type, field)
        guard let value = HKSVVideoCodecType(rawValue: raw) else {
            throw HKSVRecordingProtocolError.unsupportedCodec(field: field, rawValue: raw)
        }
        return value
    }

    static func requireAudioCodec(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> HKSVAudioCodecType {
        let raw = try requireUInt8(tlv, type, field)
        guard let value = HKSVAudioCodecType(rawValue: raw) else {
            throw HKSVRecordingProtocolError.unsupportedCodec(field: field, rawValue: raw)
        }
        return value
    }

    /// Values of a repeated single-byte TLV list of `type`, separated by empty type-0 items.
    ///
    /// Consecutive entries of the same type must be separated by an empty type-0 item; values
    /// longer than 255 bytes were already reassembled by `TLV8` into a single logical item.
    static func listValues(from tlv: TLV8, type: UInt8, field: String) throws -> [Data] {
        var values: [Data] = []
        var previousWasSeparator = false
        for item in tlv.items {
            if item.type == separatorType {
                guard item.value.isEmpty else {
                    throw HKSVRecordingProtocolError.malformedTLV("\(field): non-empty type-0 TLV")
                }
                previousWasSeparator = true
                continue
            }
            guard item.type == type else { continue }
            if !values.isEmpty && !previousWasSeparator {
                throw HKSVRecordingProtocolError.malformedTLV(
                    "\(field): missing type-0 separator between repeated type \(type) TLVs"
                )
            }
            values.append(item.value)
            previousWasSeparator = false
        }
        return values
    }

    static func singleByteListElements(
        from tlv: TLV8,
        type: UInt8,
        field: String
    ) throws -> [UInt8] {
        let values = try listValues(from: tlv, type: type, field: field)
        return try values.map { value in
            guard value.count == 1, let byte = value.first else {
                throw HKSVRecordingProtocolError.invalidFieldLength(field: field, expected: "1", actual: value.count)
            }
            return byte
        }
    }

    /// Splits `data` as a list of nested TLVs encoded either as repeated `type` items at the
    /// outer level or as one `type` value whose nested items are joined by empty type-0 items.
    static func nestedList(from tlv: TLV8, type: UInt8, field: String) throws -> [TLV8] {
        let rawValues = try listValues(from: tlv, type: type, field: field)
        var entries: [TLV8] = []
        for raw in rawValues {
            if raw.isEmpty {
                // A zero-length list item represents an empty list.
                continue
            }
            let nested = try decode(raw, field: field)
            var current: [TLV8.Item] = []
            var sawSeparator = false
            for item in nested.items {
                if item.type == separatorType {
                    guard item.value.isEmpty else {
                        throw HKSVRecordingProtocolError.malformedTLV("\(field): non-empty type-0 TLV")
                    }
                    if !current.isEmpty {
                        entries.append(TLV8(items: current))
                        current = []
                    }
                    sawSeparator = true
                    continue
                }
                current.append(item)
            }
            if !current.isEmpty {
                entries.append(TLV8(items: current))
            } else if !sawSeparator {
                throw HKSVRecordingProtocolError.malformedTLV("\(field): empty nested TLV")
            }
        }
        return entries
    }
}

// MARK: - Media container configuration

/// Media container configuration advertised in `SupportedCameraRecordingConfiguration`.
public struct HKSVMediaContainerConfiguration: Sendable, Equatable {
    /// Container type `0` = fragmented MP4.
    public static let fragmentedMP4ContainerType: UInt8 = 0

    public var containerType: UInt8
    public var fragmentLengthMs: UInt32

    public init(containerType: UInt8 = HKSVMediaContainerConfiguration.fragmentedMP4ContainerType, fragmentLengthMs: UInt32 = 4000) {
        self.containerType = containerType
        self.fragmentLengthMs = fragmentLengthMs
    }

    /// Nested media container TLV: type 1 container type, type 2 container parameters
    /// (nested TLV with type 1 fragment length).
    public var encoded: Data {
        let parameters = TLV8([
            TLV8.Item(type: 0x01, value: HKSVRecordingTLV.uint32LE(fragmentLengthMs)),
        ]).encoded
        return TLV8([
            TLV8.Item(type: 0x01, byte: containerType),
            TLV8.Item(type: 0x02, value: parameters),
        ]).encoded
    }

    public func encode() -> Data {
        encoded
    }

    public init(tlv data: Data) throws {
        let field = "Media Container Configuration"
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01, 0x02], field: field)
        self.init(
            containerType: try HKSVRecordingTLV.requireUInt8(tlv, 0x01, "\(field).Container Type"),
            fragmentLengthMs: try Self.decodeFragmentLength(tlv, field: field)
        )
    }

    public static func decode(_ data: Data) throws -> HKSVMediaContainerConfiguration {
        try HKSVMediaContainerConfiguration(tlv: data)
    }

    private static func decodeFragmentLength(_ tlv: TLV8, field: String) throws -> UInt32 {
        let parametersData = try HKSVRecordingTLV.requireSingleData(tlv, 0x02, "\(field).Container Parameters")
        let parameters = try HKSVRecordingTLV.decode(parametersData, field: "\(field).Container Parameters")
        try HKSVRecordingTLV.validate(parameters, allowed: [0x01], field: "\(field).Container Parameters")
        return try HKSVRecordingTLV.requireUInt32LE(
            parameters,
            0x01,
            "\(field).Container Parameters.Fragment Length"
        )
    }
}

// MARK: - General recording configuration

/// `SupportedCameraRecordingConfiguration` / selected general recording configuration TLV.
public struct HKSVCameraRecordingConfiguration: Sendable, Equatable {
    public var prebufferLengthMs: UInt32
    public var eventTriggerOptions: UInt64
    public var mediaContainers: [HKSVMediaContainerConfiguration]

    public init(
        prebufferLengthMs: UInt32,
        eventTriggerOptions: UInt64,
        mediaContainers: [HKSVMediaContainerConfiguration]
    ) {
        self.prebufferLengthMs = prebufferLengthMs
        self.eventTriggerOptions = eventTriggerOptions
        self.mediaContainers = mediaContainers
    }

    /// Default 1080p HKSV configuration: 4 s prebuffer, motion events, one fragmented-MP4
    /// container with 4 s fragments.
    public static func `default`(prebufferMs: UInt32 = 4000, fragmentMs: UInt32 = 4000) -> HKSVCameraRecordingConfiguration {
        HKSVCameraRecordingConfiguration(
            prebufferLengthMs: prebufferMs,
            eventTriggerOptions: 0x01,
            mediaContainers: [
                HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: fragmentMs),
            ]
        )
    }

    public static var defaultConfiguration: HKSVCameraRecordingConfiguration {
        .default()
    }

    /// Full TLV body: type 1 prebuffer length (uint32 LE), type 2 event trigger options
    /// (uint64 LE), type 3 media container configuration list.
    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVRecordingTLV.uint32LE(prebufferLengthMs)),
            TLV8.Item(type: 0x02, value: HKSVRecordingTLV.uint64LE(eventTriggerOptions)),
        ]
        items.append(contentsOf: HKSVRecordingTLV.listItems(0x03, mediaContainers.map(\.encoded)))
        return TLV8(items).encoded
    }

    public func encode() -> Data {
        encoded
    }

    public init(tlv data: Data) throws {
        let field = "Camera Recording Configuration"
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)

        let prebuffer = try HKSVRecordingTLV.requireUInt32LE(
            tlv,
            0x01,
            "\(field).Prebuffer Length"
        )
        guard prebuffer >= 4000 else {
            throw HKSVRecordingProtocolError.invalidValue(
                field: "\(field).Prebuffer Length",
                value: "\(prebuffer)"
            )
        }

        let eventTriggers = try HKSVRecordingTLV.requireUInt64LE(
            tlv,
            0x02,
            "\(field).Event Trigger Options"
        )

        let containerValues = try HKSVRecordingTLV.listValues(from: tlv, type: 0x03, field: "\(field).Media Container Configurations")
        guard !containerValues.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Media Container Configurations")
        }

        let containers = try HKSVRecordingTLV.nestedList(
            from: tlv,
            type: 0x03,
            field: "\(field).Media Container Configurations"
        ).map { nested in
            try HKSVMediaContainerConfiguration(tlv: nested.encoded)
        }

        self.init(
            prebufferLengthMs: prebuffer,
            eventTriggerOptions: eventTriggers,
            mediaContainers: containers
        )
    }

    public static func decode(_ data: Data) throws -> HKSVCameraRecordingConfiguration {
        try HKSVCameraRecordingConfiguration(tlv: data)
    }
}

// MARK: - Video recording configuration

/// Video attributes (resolution and frame rate) inside a `Video Codec Configuration` TLV.
public struct HKSVVideoAttributes: Sendable, Equatable {
    public var width: UInt16
    public var height: UInt16
    public var frameRate: UInt8

    public init(width: UInt16, height: UInt16, frameRate: UInt8) {
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }

    /// Nested TLV: type 1 width (uint16 LE), type 2 height (uint16 LE), type 3 frame rate (uint8).
    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVRecordingTLV.uint16LE(width)),
            TLV8.Item(type: 0x02, value: HKSVRecordingTLV.uint16LE(height)),
            TLV8.Item(type: 0x03, value: HKSVRecordingTLV.uint8(frameRate)),
        ]).encoded
    }

    public func encode() -> Data {
        encoded
    }

    public init(tlv data: Data) throws {
        let field = "Video Attributes"
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            width: try HKSVRecordingTLV.requireUInt16LE(tlv, 0x01, "\(field).Width"),
            height: try HKSVRecordingTLV.requireUInt16LE(tlv, 0x02, "\(field).Height"),
            frameRate: try HKSVRecordingTLV.requireUInt8(tlv, 0x03, "\(field).Frame Rate")
        )
    }

    public static func decode(_ data: Data) throws -> HKSVVideoAttributes {
        try HKSVVideoAttributes(tlv: data)
    }
}

/// Video codec configuration advertised in `SupportedVideoRecordingConfiguration` or written in
/// `SelectedCameraRecordingConfiguration`.
public struct HKSVVideoRecordingConfiguration: Sendable, Equatable {
    public static let defaultBitrateKbps: UInt32 = 2000
    public static let defaultIframeIntervalMs: UInt32 = 4000

    public var codecType: HKSVVideoCodecType
    public var profiles: [UInt8]
    public var levels: [UInt8]
    public var bitrateKbps: UInt32?
    public var iframeIntervalMs: UInt32?
    public var attributes: [HKSVVideoAttributes]

    public init(
        codecType: HKSVVideoCodecType,
        profiles: [UInt8],
        levels: [UInt8],
        bitrateKbps: UInt32? = nil,
        iframeIntervalMs: UInt32? = nil,
        attributes: [HKSVVideoAttributes]
    ) {
        self.codecType = codecType
        self.profiles = profiles
        self.levels = levels
        self.bitrateKbps = bitrateKbps
        self.iframeIntervalMs = iframeIntervalMs
        self.attributes = attributes
    }

    /// Encodes one `Video Codec Configuration` TLV body for the supported list:
    /// type 1 codec, type 2 parameters (profile list + level list), then one type 3 item per
    /// video attribute, all repeated lists separated by empty type-0 items.
    public func encodeSupported() -> Data {
        let parameters = TLV8(
            HKSVRecordingTLV.listItems(0x01, profiles.map { HKSVRecordingTLV.uint8($0) })
                + HKSVRecordingTLV.listItems(0x02, levels.map { HKSVRecordingTLV.uint8($0) })
        ).encoded
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, byte: codecType.rawValue),
            TLV8.Item(type: 0x02, value: parameters),
        ]
        items.append(contentsOf: HKSVRecordingTLV.listItems(0x03, attributes.map(\.encoded)))
        return TLV8(items).encoded
    }

    /// Encodes one `Video Codec Configuration` TLV body as written in the selected configuration:
    /// single profile/level, bitrate, i-frame interval, and a single video attribute.
    public func encodeSelected() -> Data {
        let profile = profiles.first ?? 0
        let level = levels.first ?? 0
        let parameters = TLV8([
            TLV8.Item(type: 0x01, byte: profile),
            TLV8.Item(type: 0x02, byte: level),
            TLV8.Item(type: 0x03, value: HKSVRecordingTLV.uint32LE(bitrateKbps ?? Self.defaultBitrateKbps)),
            TLV8.Item(type: 0x04, value: HKSVRecordingTLV.uint32LE(iframeIntervalMs ?? Self.defaultIframeIntervalMs)),
        ]).encoded
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, byte: codecType.rawValue),
            TLV8.Item(type: 0x02, value: parameters),
        ]
        if let attribute = attributes.first {
            items.append(TLV8.Item(type: 0x03, value: attribute.encoded))
        }
        return TLV8(items).encoded
    }

    /// Encodes a full `SupportedVideoRecordingConfiguration` characteristic value: each codec
    /// configuration as its own type 1 item, separated by empty type-0 items.
    public static func encodeSupportedList(_ configurations: [HKSVVideoRecordingConfiguration]) -> Data {
        HKSVRecordingTLV.list(0x01, configurations.map { $0.encodeSupported() })
    }

    public static func decodeSupportedList(_ data: Data) throws -> [HKSVVideoRecordingConfiguration] {
        let field = "Supported Video Recording Configuration"
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01], field: field)
        let entries = try HKSVRecordingTLV.listValues(from: tlv, type: 0x01, field: field)
        guard !entries.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Video Codec Configurations")
        }
        return try entries.map { entry in
            try decodeCodecConfiguration(entry, field: "Video Codec Configuration", selected: false)
        }
    }

    public static func decodeSupported(_ data: Data) throws -> HKSVVideoRecordingConfiguration {
        try decodeCodecConfiguration(data, field: "Video Codec Configuration", selected: false)
    }

    public static func decodeSelected(_ data: Data) throws -> HKSVVideoRecordingConfiguration {
        try decodeCodecConfiguration(data, field: "Selected Video Configuration", selected: true)
    }

    private static func decodeCodecConfiguration(
        _ data: Data,
        field: String,
        selected: Bool
    ) throws -> HKSVVideoRecordingConfiguration {
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)

        let codecType = try HKSVRecordingTLV.requireVideoCodec(
            tlv,
            0x01,
            "\(field).Codec Type"
        )

        let parametersData = try HKSVRecordingTLV.requireSingleData(
            tlv,
            0x02,
            "\(field).Codec Parameters"
        )
        let parameters = try HKSVRecordingTLV.decode(parametersData, field: "\(field).Codec Parameters")
        try HKSVRecordingTLV.validate(
            parameters,
            allowed: [0x01, 0x02, 0x03, 0x04],
            field: "\(field).Codec Parameters"
        )

        let profileData = try HKSVRecordingTLV.listValues(
            from: parameters,
            type: 0x01,
            field: "\(field).Codec Parameters.Profile ID"
        )
        guard !profileData.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Codec Parameters.Profile ID")
        }
        let profiles = try profileData.map { value -> UInt8 in
            guard value.count == 1, let byte = value.first else {
                throw HKSVRecordingProtocolError.invalidFieldLength(
                    field: "\(field).Codec Parameters.Profile ID",
                    expected: "1",
                    actual: value.count
                )
            }
            return byte
        }

        let levelData = try HKSVRecordingTLV.listValues(
            from: parameters,
            type: 0x02,
            field: "\(field).Codec Parameters.Level"
        )
        guard !levelData.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Codec Parameters.Level")
        }
        let levels = try levelData.map { value -> UInt8 in
            guard value.count == 1, let byte = value.first else {
                throw HKSVRecordingProtocolError.invalidFieldLength(
                    field: "\(field).Codec Parameters.Level",
                    expected: "1",
                    actual: value.count
                )
            }
            return byte
        }

        if selected {
            guard profiles.count == 1 else {
                throw HKSVRecordingProtocolError.malformedTLV(
                    "\(field).Codec Parameters.Profile ID: selected configuration must carry one profile"
                )
            }
            guard levels.count == 1 else {
                throw HKSVRecordingProtocolError.malformedTLV(
                    "\(field).Codec Parameters.Level: selected configuration must carry one level"
                )
            }
        }

        let bitrateKbps = try HKSVRecordingTLV.optionalUInt32LE(
            parameters,
            0x03,
            "\(field).Codec Parameters.Bitrate"
        )
        let iframeIntervalMs = try HKSVRecordingTLV.optionalUInt32LE(
            parameters,
            0x04,
            "\(field).Codec Parameters.IFrame Interval"
        )

        let attributeData = try HKSVRecordingTLV.listValues(
            from: tlv,
            type: 0x03,
            field: "\(field).Video Attributes"
        )
        guard !attributeData.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Video Attributes")
        }
        let attributes = try attributeData.map { value in
            try HKSVVideoAttributes(tlv: value)
        }

        return HKSVVideoRecordingConfiguration(
            codecType: codecType,
            profiles: profiles,
            levels: levels,
            bitrateKbps: bitrateKbps,
            iframeIntervalMs: iframeIntervalMs,
            attributes: attributes
        )
    }
}

// MARK: - Audio recording configuration

/// Audio codec configuration advertised in `SupportedAudioRecordingConfiguration` or written in
/// `SelectedCameraRecordingConfiguration`.
public struct HKSVAudioRecordingConfiguration: Sendable, Equatable {
    public static let defaultSampleRate: HKSVAudioSampleRate = .khz16
    public static let defaultMaxAudioBitrateKbps: UInt32 = 64

    public var codecType: HKSVAudioCodecType
    public var channels: UInt8
    public var bitrateMode: HKSVAudioBitrateMode
    public var sampleRates: [HKSVAudioSampleRate]
    public var maxAudioBitrateKbps: UInt32?

    public init(
        codecType: HKSVAudioCodecType,
        channels: UInt8,
        bitrateMode: HKSVAudioBitrateMode,
        sampleRates: [HKSVAudioSampleRate],
        maxAudioBitrateKbps: UInt32? = nil
    ) {
        self.codecType = codecType
        self.channels = channels
        self.bitrateMode = bitrateMode
        self.sampleRates = sampleRates
        self.maxAudioBitrateKbps = maxAudioBitrateKbps
    }

    /// Encodes one `Audio Codec Configuration` TLV body for the supported list: type 1 codec,
    /// type 2 parameters (channels, bitrate mode, sample-rate list). No max-bitrate field.
    public func encodeSupported() -> Data {
        let parameters = TLV8([
            TLV8.Item(type: 0x01, byte: channels),
            TLV8.Item(type: 0x02, byte: bitrateMode.rawValue),
        ] + HKSVRecordingTLV.listItems(0x03, sampleRates.map { HKSVRecordingTLV.uint8($0.rawValue) })).encoded
        return TLV8([
            TLV8.Item(type: 0x01, byte: codecType.rawValue),
            TLV8.Item(type: 0x02, value: parameters),
        ]).encoded
    }

    /// Encodes one `Audio Codec Configuration` TLV body as written in the selected
    /// configuration: single sample rate plus max audio bitrate.
    public func encodeSelected() -> Data {
        let sampleRate = sampleRates.first ?? Self.defaultSampleRate
        let parameters = TLV8([
            TLV8.Item(type: 0x01, byte: channels),
            TLV8.Item(type: 0x02, byte: bitrateMode.rawValue),
            TLV8.Item(type: 0x03, byte: sampleRate.rawValue),
            TLV8.Item(
                type: 0x04,
                value: HKSVRecordingTLV.uint32LE(maxAudioBitrateKbps ?? Self.defaultMaxAudioBitrateKbps)
            ),
        ]).encoded
        return TLV8([
            TLV8.Item(type: 0x01, byte: codecType.rawValue),
            TLV8.Item(type: 0x02, value: parameters),
        ]).encoded
    }

    /// Encodes a full `SupportedAudioRecordingConfiguration` characteristic value: each codec
    /// configuration as its own type 1 item, separated by empty type-0 items.
    public static func encodeSupportedList(_ configurations: [HKSVAudioRecordingConfiguration]) -> Data {
        HKSVRecordingTLV.list(0x01, configurations.map { $0.encodeSupported() })
    }

    public static func decodeSupportedList(_ data: Data) throws -> [HKSVAudioRecordingConfiguration] {
        let field = "Supported Audio Recording Configuration"
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01], field: field)
        let entries = try HKSVRecordingTLV.listValues(from: tlv, type: 0x01, field: field)
        guard !entries.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Audio Codec Configurations")
        }
        return try entries.map { entry in
            try decodeCodecConfiguration(entry, field: "Audio Codec Configuration", selected: false)
        }
    }

    public static func decodeSupported(_ data: Data) throws -> HKSVAudioRecordingConfiguration {
        try decodeCodecConfiguration(data, field: "Audio Codec Configuration", selected: false)
    }

    public static func decodeSelected(_ data: Data) throws -> HKSVAudioRecordingConfiguration {
        try decodeCodecConfiguration(data, field: "Selected Audio Configuration", selected: true)
    }

    private static func decodeCodecConfiguration(
        _ data: Data,
        field: String,
        selected: Bool
    ) throws -> HKSVAudioRecordingConfiguration {
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01, 0x02], field: field)

        let codecType = try HKSVRecordingTLV.requireAudioCodec(
            tlv,
            0x01,
            "\(field).Codec Type"
        )

        let parametersData = try HKSVRecordingTLV.requireSingleData(
            tlv,
            0x02,
            "\(field).Codec Parameters"
        )
        let parameters = try HKSVRecordingTLV.decode(parametersData, field: "\(field).Codec Parameters")
        try HKSVRecordingTLV.validate(
            parameters,
            allowed: [0x01, 0x02, 0x03, 0x04],
            field: "\(field).Codec Parameters"
        )

        let channels = try HKSVRecordingTLV.requireUInt8(
            parameters,
            0x01,
            "\(field).Codec Parameters.Channels"
        )
        let bitrateMode = try HKSVRecordingTLV.requireEnum(
            parameters,
            0x02,
            "\(field).Codec Parameters.Bitrate Mode",
            as: HKSVAudioBitrateMode.self
        )

        let sampleRateData = try HKSVRecordingTLV.listValues(
            from: parameters,
            type: 0x03,
            field: "\(field).Codec Parameters.Sample Rate"
        )
        guard !sampleRateData.isEmpty else {
            throw HKSVRecordingProtocolError.missingField("\(field).Codec Parameters.Sample Rate")
        }
        if selected && sampleRateData.count != 1 {
            throw HKSVRecordingProtocolError.malformedTLV(
                "\(field).Codec Parameters.Sample Rate: selected configuration must carry one sample rate"
            )
        }
        let sampleRates = try sampleRateData.map { value -> HKSVAudioSampleRate in
            guard value.count == 1, let byte = value.first else {
                throw HKSVRecordingProtocolError.invalidFieldLength(
                    field: "\(field).Codec Parameters.Sample Rate",
                    expected: "1",
                    actual: value.count
                )
            }
            guard let sampleRate = HKSVAudioSampleRate(rawValue: byte) else {
                throw HKSVRecordingProtocolError.invalidValue(
                    field: "\(field).Codec Parameters.Sample Rate",
                    value: "\(byte)"
                )
            }
            return sampleRate
        }

        let maxAudioBitrateKbps = try HKSVRecordingTLV.optionalUInt32LE(
            parameters,
            0x04,
            "\(field).Codec Parameters.Max Audio Bitrate"
        )

        return HKSVAudioRecordingConfiguration(
            codecType: codecType,
            channels: channels,
            bitrateMode: bitrateMode,
            sampleRates: sampleRates,
            maxAudioBitrateKbps: maxAudioBitrateKbps
        )
    }
}

// MARK: - Selected recording configuration

/// `SelectedCameraRecordingConfiguration` written by the HomeKit controller.
public struct HKSVSelectedRecordingConfiguration: Sendable, Equatable {
    public static let defaultVideoBitrateKbps: UInt32 = 2000
    public static let defaultKeyFrameIntervalMs: UInt32 = 4000
    public static let defaultAudioMaxBitrateKbps: UInt32 = 64
    public static let defaultPrebufferLengthMs: UInt32 = 4000
    public static let defaultFragmentLengthMs: UInt32 = 4000

    public var recording: HKSVCameraRecordingConfiguration
    public var video: HKSVVideoRecordingConfiguration
    public var audio: HKSVAudioRecordingConfiguration

    public init(
        recording: HKSVCameraRecordingConfiguration,
        video: HKSVVideoRecordingConfiguration,
        audio: HKSVAudioRecordingConfiguration
    ) {
        self.recording = recording
        self.video = video
        self.audio = audio
    }

    public init(tlv data: Data) throws {
        let field = "Selected Recording Configuration"
        let tlv = try HKSVRecordingTLV.decode(data, field: field)
        try HKSVRecordingTLV.validate(tlv, allowed: [0x01, 0x02, 0x03], field: field)
        self.init(
            recording: try HKSVCameraRecordingConfiguration(
                tlv: try HKSVRecordingTLV.requireSingleData(tlv, 0x01, "\(field).Selected Recording Configuration")
            ),
            video: try HKSVVideoRecordingConfiguration.decodeSelected(
                try HKSVRecordingTLV.requireSingleData(tlv, 0x02, "\(field).Selected Video Configuration")
            ),
            audio: try HKSVAudioRecordingConfiguration.decodeSelected(
                try HKSVRecordingTLV.requireSingleData(tlv, 0x03, "\(field).Selected Audio Configuration")
            )
        )
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: recording.encoded),
            TLV8.Item(type: 0x02, value: video.encodeSelected()),
            TLV8.Item(type: 0x03, value: audio.encodeSelected()),
        ]).encoded
    }

    public func encode() -> Data {
        encoded
    }

    // MARK: Convenience accessors

    public var videoWidth: Int {
        Int(video.attributes.first?.width ?? 0)
    }

    public var videoHeight: Int {
        Int(video.attributes.first?.height ?? 0)
    }

    public var videoFrameRate: Int {
        Int(video.attributes.first?.frameRate ?? 0)
    }

    /// Selected video bitrate in bits per second (defaults to 2000 kbps).
    public var videoBitrateBps: Int {
        Int(video.bitrateKbps ?? Self.defaultVideoBitrateKbps) * 1000
    }

    /// Selected i-frame interval in milliseconds (defaults to 4000 ms).
    public var keyFrameIntervalMs: Int {
        Int(video.iframeIntervalMs ?? Self.defaultKeyFrameIntervalMs)
    }

    public var keyFrameIntervalDuration: TimeInterval {
        Double(keyFrameIntervalMs) / 1000.0
    }

    public var audioSampleRateHz: Int {
        audio.sampleRates.first?.hertz ?? HKSVAudioRecordingConfiguration.defaultSampleRate.hertz
    }

    public var audioChannels: Int {
        Int(audio.channels)
    }

    /// Selected maximum audio bitrate in bits per second (defaults to 64 kbps).
    public var audioMaxBitrateBps: Int {
        Int(audio.maxAudioBitrateKbps ?? Self.defaultAudioMaxBitrateKbps) * 1000
    }

    public var prebufferLengthMs: Int {
        Int(recording.prebufferLengthMs)
    }

    public var fragmentLengthMs: Int {
        Int(recording.mediaContainers.first?.fragmentLengthMs ?? Self.defaultFragmentLengthMs)
    }
}

// MARK: - Capabilities

/// Default classic-HKSV recording configurations advertised through the Camera Recording
/// Management service characteristics.
public enum HKSVRecordingCapabilities {
    /// Default 1080p HKSV resolutions, in advertisement order.
    public static let defaultResolutions: [HKSVVideoAttributes] = [
        HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30),
        HKSVVideoAttributes(width: 1280, height: 720, frameRate: 30),
        HKSVVideoAttributes(width: 640, height: 360, frameRate: 30),
        HKSVVideoAttributes(width: 640, height: 360, frameRate: 15),
        HKSVVideoAttributes(width: 320, height: 240, frameRate: 15),
    ]

    /// Default audio configuration: AAC-LC, mono, variable bitrate, 16 kHz.
    public static let defaultAudioConfiguration = HKSVAudioRecordingConfiguration(
        codecType: .aacLC,
        channels: 1,
        bitrateMode: .variable,
        sampleRates: [.khz16],
        maxAudioBitrateKbps: nil
    )

    /// Full `SupportedCameraRecordingConfiguration` characteristic value TLV.
    public static func supportedCameraRecordingConfiguration(
        prebufferMs: UInt32 = 4000,
        eventTriggerOptions: UInt64 = 0x01,
        fragmentMs: UInt32 = 4000
    ) -> Data {
        HKSVCameraRecordingConfiguration(
            prebufferLengthMs: prebufferMs,
            eventTriggerOptions: eventTriggerOptions,
            mediaContainers: [
                HKSVMediaContainerConfiguration(containerType: 0, fragmentLengthMs: fragmentMs),
            ]
        ).encoded
    }

    /// Full `SupportedVideoRecordingConfiguration` characteristic value TLV.
    public static func supportedVideoRecordingConfiguration(
        resolutions: [HKSVVideoAttributes] = HKSVRecordingCapabilities.defaultResolutions,
        profiles: [UInt8] = [0, 1, 2],
        levels: [UInt8] = [0, 1, 2]
    ) -> Data {
        let configuration = HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: profiles,
            levels: levels,
            bitrateKbps: nil,
            iframeIntervalMs: nil,
            attributes: resolutions
        )
        return HKSVVideoRecordingConfiguration.encodeSupportedList([configuration])
    }

    /// Full `SupportedAudioRecordingConfiguration` characteristic value TLV.
    public static func supportedAudioRecordingConfiguration(
        codecs: [HKSVAudioRecordingConfiguration] = [HKSVRecordingCapabilities.defaultAudioConfiguration]
    ) -> Data {
        HKSVAudioRecordingConfiguration.encodeSupportedList(codecs)
    }
}
