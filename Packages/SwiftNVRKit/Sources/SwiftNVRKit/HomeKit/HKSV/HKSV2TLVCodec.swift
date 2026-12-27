import Foundation

// MARK: - Errors and low-level TLV helpers

/// Errors thrown while encoding or decoding HKSV v2 TLV8 payloads.
public enum HKSV2TLVError: Error, Equatable, Sendable {
    case malformedTLV(String)
    case missingField(String)
    case invalidFieldLength(field: String, expected: String, actual: Int)
    case invalidValue(field: String, value: String)
    case invalidUTF8(field: String)
}

/// Conversions between Swift values and HAP TLV8 items.
///
/// HAP integers inside TLV8 values are little-endian; booleans are a single byte (`0`/`1`); lists of
/// the same TLV type are separated by an empty item of type `0x00` (list delimiter).
public enum HKSVTLV {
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

    /// Encodes a repeated TLV list as an anonymous TLV8 container (flat items at one level, with
    /// type-0 delimiters between entries).
    public static func list(_ type: UInt8, _ values: [Data]) -> Data {
        TLV8.encode(listItems(type, values))
    }

    // MARK: Decoding primitives

    public static func decode(_ data: Data) throws -> TLV8 {
        do {
            return try TLV8(data: data)
        } catch {
            throw HKSV2TLVError.malformedTLV("TLV8 data is truncated")
        }
    }

    public static func requireData(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Data {
        guard let value = tlv.value(ofType: type) else { throw HKSV2TLVError.missingField(field) }
        return value
    }

    public static func requireUInt8(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt8 {
        let data = try requireData(tlv, type, field)
        guard data.count == 1, let byte = data.first else {
            throw HKSV2TLVError.invalidFieldLength(field: field, expected: "1", actual: data.count)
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
            throw HKSV2TLVError.invalidFieldLength(field: field, expected: "2", actual: data.count)
        }
        return littleEndian(UInt16.self, data)
    }

    public static func requireUInt32LE(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> UInt32 {
        let data = try requireData(tlv, type, field)
        guard data.count == 4 else {
            throw HKSV2TLVError.invalidFieldLength(field: field, expected: "4", actual: data.count)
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
            throw HKSV2TLVError.invalidFieldLength(field: field, expected: "8", actual: data.count)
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
            throw HKSV2TLVError.invalidValue(field: field, value: "\(byte)")
        }
        return byte == 1
    }

    public static func optionalBool(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> Bool? {
        guard tlv.contains(type: type) else { return nil }
        return try requireBool(tlv, type, field)
    }

    public static func requireString(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> String {
        let data = try requireData(tlv, type, field)
        guard let string = String(data: data, encoding: .utf8) else {
            throw HKSV2TLVError.invalidUTF8(field: field)
        }
        return string
    }

    public static func optionalString(_ tlv: TLV8, _ type: UInt8, _ field: String) throws -> String? {
        guard tlv.contains(type: type) else { return nil }
        return try requireString(tlv, type, field)
    }

    public static func requireEnum<T: RawRepresentable>(
        _ tlv: TLV8,
        _ type: UInt8,
        _ field: String,
        as type_: T.Type
    ) throws -> T where T.RawValue == UInt8 {
        let raw = try requireUInt8(tlv, type, field)
        guard let value = T(rawValue: raw) else {
            throw HKSV2TLVError.invalidValue(field: field, value: "\(raw)")
        }
        return value
    }

    public static func optionalEnum<T: RawRepresentable>(
        _ tlv: TLV8,
        _ type: UInt8,
        _ field: String,
        as type_: T.Type
    ) throws -> T? where T.RawValue == UInt8 {
        guard tlv.contains(type: type) else { return nil }
        return try requireEnum(tlv, type, field, as: type_)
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

// MARK: - UUID helpers

/// Conversion between `UUID` values and the 16 raw bytes carried in HAP data/TLV fields.
public enum HKSVUUID {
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
            throw HKSV2TLVError.invalidFieldLength(field: field, expected: "16", actual: data.count)
        }
        return uuid
    }

    /// Upper-case RFC 4122 string, the form used by `com.apple.homekit.sensor-id` playlist lines.
    public static func uppercaseString(_ uuid: UUID) -> String {
        uuid.uuidString.uppercased()
    }
}

// MARK: - Shared enums

/// Video codec enumeration (`Supported Video Stream Tiers`, `WebRTC Supported Video Stream Tiers`).
public enum HKSVVideoCodec: UInt8, Sendable, Equatable, CaseIterable {
    case h264 = 1
    case h265 = 2

    public static let hevc = HKSVVideoCodec.h265
}

/// Camera video quality enumeration used by stream tiers and capabilities.
public enum HKSVVideoQuality: UInt8, Sendable, Equatable, CaseIterable {
    case highest = 1
    case high = 2
    case medium = 3
    case low = 4
}

/// Audio codec enumeration (`Supported Audio Stream Tiers`).
public enum HKSVAudioCodec: UInt8, Sendable, Equatable, CaseIterable {
    case opus = 3
}

/// Audio sample-rate enumeration (the transmitted Opus rate is reported as 48 kHz).
public enum HKSVAudioSampleRate: UInt8, Sendable, Equatable, CaseIterable {
    case khz16 = 1
    case khz24 = 2
    case khz32 = 3
    case khz48 = 4
}

/// Audio bit-depth enumeration.
public enum HKSVAudioBitDepth: UInt8, Sendable, Equatable, CaseIterable {
    case bits8 = 1
    case bits16 = 2
    case bits24 = 3
}

// MARK: - Camera Capabilities (0x8011)

public enum HKSVSensorType: UInt8, Sendable, Equatable, CaseIterable {
    case unknown = 0
    case primary = 1
    case generic = 255
}

public enum HKSVSensorIntent: UInt8, Sendable, Equatable, CaseIterable {
    case unknown = 0
    case main = 1
    case package = 2
    case generic = 255
}

/// Sensor resolution in pixels (top-left origin).
public struct HKSVSensorDimensions: Sendable, Equatable {
    public var width: UInt16
    public var height: UInt16

    public init(width: UInt16, height: UInt16) {
        self.width = width
        self.height = height
    }

    public static let hd1080p = HKSVSensorDimensions(width: 1920, height: 1080)

    /// `{ 1: Width (uint16), 2: Height (uint16) }` inside the Sensor Dimensions TLV8.
    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint16LE(width)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint16LE(height)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVSensorDimensions {
        let tlv = try HKSVTLV.decode(data)
        return HKSVSensorDimensions(
            width: try HKSVTLV.requireUInt16LE(tlv, 0x01, "Sensor Dimensions.Width"),
            height: try HKSVTLV.requireUInt16LE(tlv, 0x02, "Sensor Dimensions.Height")
        )
    }
}

/// One `Camera Video Stream Capabilities TLV8` entry inside a sensor configuration.
public struct HKSVVideoStreamCapability: Sendable, Equatable {
    /// UUID identifying this video configuration (field 1 is `data`, 16 bytes).
    public var identifier: UUID
    public var videoQuality: HKSVVideoQuality
    public var width: UInt16
    public var height: UInt16
    public var framesPerSecond: UInt8
    /// Average bit rate in kbps.
    public var averageBitRateKbps: UInt32
    /// Peak bit rate in kbps.
    public var peakBitRateKbps: UInt32

    public init(
        identifier: UUID,
        videoQuality: HKSVVideoQuality,
        width: UInt16,
        height: UInt16,
        framesPerSecond: UInt8,
        averageBitRateKbps: UInt32,
        peakBitRateKbps: UInt32
    ) {
        self.identifier = identifier
        self.videoQuality = videoQuality
        self.width = width
        self.height = height
        self.framesPerSecond = framesPerSecond
        self.averageBitRateKbps = averageBitRateKbps
        self.peakBitRateKbps = peakBitRateKbps
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: identifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(videoQuality.rawValue)),
            TLV8.Item(type: 0x03, value: HKSVTLV.uint16LE(width)),
            TLV8.Item(type: 0x04, value: HKSVTLV.uint16LE(height)),
            TLV8.Item(type: 0x05, value: HKSVTLV.uint8(framesPerSecond)),
            TLV8.Item(type: 0x06, value: HKSVTLV.uint32LE(averageBitRateKbps)),
            TLV8.Item(type: 0x07, value: HKSVTLV.uint32LE(peakBitRateKbps)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVVideoStreamCapability {
        let tlv = try HKSVTLV.decode(data)
        return HKSVVideoStreamCapability(
            identifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Video Stream Capabilities.Identifier"),
                field: "Video Stream Capabilities.Identifier"
            ),
            videoQuality: try HKSVTLV.requireEnum(tlv, 0x02, "Video Stream Capabilities.Video Quality", as: HKSVVideoQuality.self),
            width: try HKSVTLV.requireUInt16LE(tlv, 0x03, "Video Stream Capabilities.Width"),
            height: try HKSVTLV.requireUInt16LE(tlv, 0x04, "Video Stream Capabilities.Height"),
            framesPerSecond: try HKSVTLV.requireUInt8(tlv, 0x05, "Video Stream Capabilities.Frames Per Second"),
            averageBitRateKbps: try HKSVTLV.requireUInt32LE(tlv, 0x06, "Video Stream Capabilities.Average Bit Rate"),
            peakBitRateKbps: try HKSVTLV.requireUInt32LE(tlv, 0x07, "Video Stream Capabilities.Peak Bit Rate")
        )
    }
}

/// One `Sensor Configuration TLV8` inside `Camera Sensors`.
public struct HKSVSensorConfiguration: Sendable, Equatable {
    public var dimensions: HKSVSensorDimensions
    public var sensorUUID: UUID
    public var sensorType: HKSVSensorType
    public var sensorIntent: HKSVSensorIntent
    public var videoStreamCapabilities: [HKSVVideoStreamCapability]

    public init(
        dimensions: HKSVSensorDimensions,
        sensorUUID: UUID,
        sensorType: HKSVSensorType = .primary,
        sensorIntent: HKSVSensorIntent = .main,
        videoStreamCapabilities: [HKSVVideoStreamCapability] = []
    ) {
        self.dimensions = dimensions
        self.sensorUUID = sensorUUID
        self.sensorType = sensorType
        self.sensorIntent = sensorIntent
        self.videoStreamCapabilities = videoStreamCapabilities
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: dimensions.encoded),
            TLV8.Item(type: 0x02, value: HKSVUUID.data(from: sensorUUID)),
            TLV8.Item(type: 0x03, value: HKSVTLV.uint8(sensorType.rawValue)),
            TLV8.Item(type: 0x04, value: HKSVTLV.uint8(sensorIntent.rawValue)),
        ] + HKSVTLV.listItems(0x05, videoStreamCapabilities.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVSensorConfiguration {
        let tlv = try HKSVTLV.decode(data)
        let dimensionsData = try HKSVTLV.requireData(tlv, 0x01, "Sensor Configuration.Sensor Dimensions")
        // Field 5 is a repeated (list) field at the sensor level: one TLV per capability,
        // separated by type-0 delimiters.
        let capabilities = try tlv.values(ofType: 0x05).map(HKSVVideoStreamCapability.decode)
        return HKSVSensorConfiguration(
            dimensions: try HKSVSensorDimensions.decode(dimensionsData),
            sensorUUID: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x02, "Sensor Configuration.Sensor UUID"),
                field: "Sensor Configuration.Sensor UUID"
            ),
            sensorType: try HKSVTLV.requireEnum(tlv, 0x03, "Sensor Configuration.Sensor Type", as: HKSVSensorType.self),
            sensorIntent: try HKSVTLV.requireEnum(tlv, 0x04, "Sensor Configuration.Sensor Intent", as: HKSVSensorIntent.self),
            videoStreamCapabilities: capabilities
        )
    }
}

/// `Camera Capabilities` characteristic value (0x8011).
///
/// `{ 1: Version (uint8) = 1, 2: Camera Sensors TLV8 }` where `Camera Sensors` is an anonymous
/// TLV8 holding repeated `1: Sensor Configuration TLV8` entries.
public struct HKSVCameraCapabilities: Sendable, Equatable {
    public var version: UInt8
    public var sensors: [HKSVSensorConfiguration]

    public init(version: UInt8 = HKSV2Constants.capabilitiesDataVersion, sensors: [HKSVSensorConfiguration]) {
        self.version = version
        self.sensors = sensors
    }

    public var encoded: Data {
        let sensorsContainer = HKSVTLV.list(0x01, sensors.map(\.encoded))
        return TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(version)),
            TLV8.Item(type: 0x02, value: sensorsContainer),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraCapabilities {
        let tlv = try HKSVTLV.decode(data)
        let version = try HKSVTLV.requireUInt8(tlv, 0x01, "Camera Capabilities.Version")
        let container = try HKSVTLV.requireData(tlv, 0x02, "Camera Capabilities.Camera Sensors")
        let sensorsTLV = try HKSVTLV.decode(container)
        let sensors = try sensorsTLV.values(ofType: 0x01).map(HKSVSensorConfiguration.decode)
        return HKSVCameraCapabilities(version: version, sensors: sensors)
    }
}

// MARK: - Stream tiers (0x8043 / 0x8044 / WebRTC 0x8059 / 0x805A)

/// `Video Stream Tier TLV8`.
public struct HKSVVideoStreamTier: Sendable, Equatable {
    public var identifier: UInt32
    public var quality: HKSVVideoQuality
    /// Target average bitrate in kbps.
    public var targetAverageBitrateKbps: UInt32
    public var width: UInt16
    public var height: UInt16
    public var frameRate: UInt8

    public init(
        identifier: UInt32,
        quality: HKSVVideoQuality,
        targetAverageBitrateKbps: UInt32,
        width: UInt16,
        height: UInt16,
        frameRate: UInt8
    ) {
        self.identifier = identifier
        self.quality = quality
        self.targetAverageBitrateKbps = targetAverageBitrateKbps
        self.width = width
        self.height = height
        self.frameRate = frameRate
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint32LE(identifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(quality.rawValue)),
            TLV8.Item(type: 0x03, value: HKSVTLV.uint32LE(targetAverageBitrateKbps)),
            TLV8.Item(type: 0x04, value: HKSVTLV.uint16LE(width)),
            TLV8.Item(type: 0x05, value: HKSVTLV.uint16LE(height)),
            TLV8.Item(type: 0x06, value: HKSVTLV.uint8(frameRate)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVVideoStreamTier {
        let tlv = try HKSVTLV.decode(data)
        return HKSVVideoStreamTier(
            identifier: try HKSVTLV.requireUInt32LE(tlv, 0x01, "Video Stream Tier.Identifier"),
            quality: try HKSVTLV.requireEnum(tlv, 0x02, "Video Stream Tier.Quality", as: HKSVVideoQuality.self),
            targetAverageBitrateKbps: try HKSVTLV.requireUInt32LE(tlv, 0x03, "Video Stream Tier.Target Average Bitrate"),
            width: try HKSVTLV.requireUInt16LE(tlv, 0x04, "Video Stream Tier.Width"),
            height: try HKSVTLV.requireUInt16LE(tlv, 0x05, "Video Stream Tier.Height"),
            frameRate: try HKSVTLV.requireUInt8(tlv, 0x06, "Video Stream Tier.Frame Rate")
        )
    }
}

/// `Supported Video Stream Tiers` (0x8043) and `WebRTC Supported Video Stream Tiers` (0x8059).
public struct HKSVSupportedVideoStreamTiers: Sendable, Equatable {
    public var codec: HKSVVideoCodec
    public var payloadType: UInt8
    public var tiers: [HKSVVideoStreamTier]

    public init(codec: HKSVVideoCodec = .h265, payloadType: UInt8 = 99, tiers: [HKSVVideoStreamTier]) {
        self.codec = codec
        self.payloadType = payloadType
        self.tiers = tiers
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(codec.rawValue)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(payloadType)),
        ] + HKSVTLV.listItems(0x03, tiers.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVSupportedVideoStreamTiers {
        let tlv = try HKSVTLV.decode(data)
        // Tiers are repeated type-3 TLVs at the top level, separated by type-0 delimiters.
        let tiers = try tlv.values(ofType: 0x03).map(HKSVVideoStreamTier.decode)
        return HKSVSupportedVideoStreamTiers(
            codec: try HKSVTLV.requireEnum(tlv, 0x01, "Supported Video Stream Tiers.Codec", as: HKSVVideoCodec.self),
            payloadType: try HKSVTLV.requireUInt8(tlv, 0x02, "Supported Video Stream Tiers.Payload Type"),
            tiers: tiers
        )
    }
}

/// `Audio Stream Tier TLV8`.
public struct HKSVAudioStreamTier: Sendable, Equatable {
    public var identifier: UInt32
    /// Target average bitrate in bits per second (the guide specifies bps for audio).
    public var targetAverageBitrateBps: UInt32
    public var sampleRate: HKSVAudioSampleRate
    public var bitDepth: HKSVAudioBitDepth
    /// Packet time in milliseconds. The only allowed value in this revision is 20.
    public var packetTimeMs: UInt8
    /// Number of channels. The only allowed value in this revision is 1.
    public var channelCount: UInt8

    public init(
        identifier: UInt32,
        targetAverageBitrateBps: UInt32 = 24_000,
        sampleRate: HKSVAudioSampleRate = .khz48,
        bitDepth: HKSVAudioBitDepth = .bits16,
        packetTimeMs: UInt8 = 20,
        channelCount: UInt8 = 1
    ) {
        self.identifier = identifier
        self.targetAverageBitrateBps = targetAverageBitrateBps
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.packetTimeMs = packetTimeMs
        self.channelCount = channelCount
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint32LE(identifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint32LE(targetAverageBitrateBps)),
            TLV8.Item(type: 0x03, value: HKSVTLV.uint8(sampleRate.rawValue)),
            TLV8.Item(type: 0x04, value: HKSVTLV.uint8(bitDepth.rawValue)),
            TLV8.Item(type: 0x05, value: HKSVTLV.uint8(packetTimeMs)),
            TLV8.Item(type: 0x06, value: HKSVTLV.uint8(channelCount)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVAudioStreamTier {
        let tlv = try HKSVTLV.decode(data)
        return HKSVAudioStreamTier(
            identifier: try HKSVTLV.requireUInt32LE(tlv, 0x01, "Audio Stream Tier.Identifier"),
            targetAverageBitrateBps: try HKSVTLV.requireUInt32LE(tlv, 0x02, "Audio Stream Tier.Target Average Bitrate"),
            sampleRate: try HKSVTLV.requireEnum(tlv, 0x03, "Audio Stream Tier.Sample Rate", as: HKSVAudioSampleRate.self),
            bitDepth: try HKSVTLV.requireEnum(tlv, 0x04, "Audio Stream Tier.Bit Depth", as: HKSVAudioBitDepth.self),
            packetTimeMs: try HKSVTLV.requireUInt8(tlv, 0x05, "Audio Stream Tier.Packet Time"),
            channelCount: try HKSVTLV.requireUInt8(tlv, 0x06, "Audio Stream Tier.Number of Channels")
        )
    }
}

/// `Supported Audio Stream Tiers` (0x8044) and `WebRTC Supported Audio Stream Tiers` (0x805A).
public struct HKSVSupportedAudioStreamTiers: Sendable, Equatable {
    public var codec: HKSVAudioCodec
    public var payloadType: UInt8
    public var tiers: [HKSVAudioStreamTier]

    public init(codec: HKSVAudioCodec = .opus, payloadType: UInt8 = 110, tiers: [HKSVAudioStreamTier]) {
        self.codec = codec
        self.payloadType = payloadType
        self.tiers = tiers
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(codec.rawValue)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(payloadType)),
        ] + HKSVTLV.listItems(0x03, tiers.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVSupportedAudioStreamTiers {
        let tlv = try HKSVTLV.decode(data)
        // Tiers are repeated type-3 TLVs at the top level, separated by type-0 delimiters.
        let tiers = try tlv.values(ofType: 0x03).map(HKSVAudioStreamTier.decode)
        return HKSVSupportedAudioStreamTiers(
            codec: try HKSVTLV.requireEnum(tlv, 0x01, "Supported Audio Stream Tiers.Codec", as: HKSVAudioCodec.self),
            payloadType: try HKSVTLV.requireUInt8(tlv, 0x02, "Supported Audio Stream Tiers.Payload Type"),
            tiers: tiers
        )
    }
}

// MARK: - Contributing Sensors (0x8086)

/// `Contributing Sensors` characteristic value: repeated `{ 1: Sensor UUID (data) }` entries.
public struct HKSVContributingSensors: Sendable, Equatable {
    public var sensorUUIDs: [UUID]

    public init(sensorUUIDs: [UUID] = []) {
        self.sensorUUIDs = sensorUUIDs
    }

    public var encoded: Data {
        let entries = sensorUUIDs.map { uuid in
            TLV8([TLV8.Item(type: 0x01, value: HKSVUUID.data(from: uuid))]).encoded
        }
        return HKSVTLV.list(0x01, entries)
    }

    public static func decode(_ data: Data) throws -> HKSVContributingSensors {
        let tlv = try HKSVTLV.decode(data)
        let uuids = try tlv.values(ofType: 0x01).map { entry -> UUID in
            let inner = try HKSVTLV.decode(entry)
            return try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(inner, 0x01, "Contributing Sensor.Sensor UUID"),
                field: "Contributing Sensor.Sensor UUID"
            )
        }
        return HKSVContributingSensors(sensorUUIDs: uuids)
    }
}

// MARK: - Camera Zones (0x8022)

public struct HKSVZoneVertex: Sendable, Equatable {
    public var x: UInt16
    public var y: UInt16

    public init(x: UInt16, y: UInt16) {
        self.x = x
        self.y = y
    }
}

public enum HKSVZoneApplicationMethod: UInt8, Sendable, Equatable, CaseIterable {
    case normal = 1
    case inverted = 2
}

public struct HKSVZonePolygon: Sendable, Equatable {
    public var identifier: UUID
    public var vertices: [HKSVZoneVertex]

    public init(identifier: UUID, vertices: [HKSVZoneVertex]) {
        self.identifier = identifier
        self.vertices = vertices
    }

    /// Vertices as raw little-endian `(X, Y)` uint16 pairs.
    public var verticesData: Data {
        var data = Data()
        data.reserveCapacity(vertices.count * 4)
        for vertex in vertices {
            data.append(HKSVTLV.uint16LE(vertex.x))
            data.append(HKSVTLV.uint16LE(vertex.y))
        }
        return data
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: identifier)),
            TLV8.Item(type: 0x03, value: verticesData),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVZonePolygon {
        let tlv = try HKSVTLV.decode(data)
        let identifier = try HKSVUUID.requireUUID(
            try HKSVTLV.requireData(tlv, 0x01, "Polygon.Identifier"),
            field: "Polygon.Identifier"
        )
        let verticesData = try HKSVTLV.requireData(tlv, 0x03, "Polygon.Vertices")
        guard verticesData.count % 4 == 0 else {
            throw HKSV2TLVError.invalidFieldLength(field: "Polygon.Vertices", expected: "multiple of 4", actual: verticesData.count)
        }
        var vertices: [HKSVZoneVertex] = []
        var offset = 0
        let bytes = [UInt8](verticesData)
        while offset < bytes.count {
            let x = UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
            let y = UInt16(bytes[offset + 2]) | (UInt16(bytes[offset + 3]) << 8)
            vertices.append(HKSVZoneVertex(x: x, y: y))
            offset += 4
        }
        return HKSVZonePolygon(identifier: identifier, vertices: vertices)
    }
}

/// One `Zone Data TLV8` entry for zone data version 2:
/// `{ 1: Method, 3: repeated Polygon TLV8 }`.
public struct HKSVZoneData: Sendable, Equatable {
    public var method: HKSVZoneApplicationMethod
    public var polygons: [HKSVZonePolygon]

    public init(method: HKSVZoneApplicationMethod = .normal, polygons: [HKSVZonePolygon] = []) {
        self.method = method
        self.polygons = polygons
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(method.rawValue)),
        ] + HKSVTLV.listItems(0x03, polygons.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVZoneData {
        let tlv = try HKSVTLV.decode(data)
        return HKSVZoneData(
            method: try HKSVTLV.requireEnum(tlv, 0x01, "Zone Data.Method", as: HKSVZoneApplicationMethod.self),
            polygons: try tlv.values(ofType: 0x03).map(HKSVZonePolygon.decode)
        )
    }
}

/// `Camera Zones` characteristic value (0x8022), zone data version 2.
///
/// `{ 1: Zone Data Version = 2, repeated 2: Zone Data TLV8 }` where each Zone Data is
/// `{ 1: Method, 3: repeated Polygon TLV8 }` and each polygon is
/// `{ 1: Identifier (UUID data), 3: Vertices (uint16 LE X,Y pairs) }`.
/// Repeated fields are flat (list delimiters at the same TLV level), matching the reference
/// HAP encoder.
public struct HKSVCameraZones: Sendable, Equatable {
    public var version: UInt8
    public var zoneData: [HKSVZoneData]

    public init(version: UInt8 = HKSV2Constants.zonesDataVersion, zoneData: [HKSVZoneData] = []) {
        self.version = version
        self.zoneData = zoneData
    }

    /// Convenience initializer for a single zone data entry.
    public init(
        version: UInt8 = HKSV2Constants.zonesDataVersion,
        method: HKSVZoneApplicationMethod,
        polygons: [HKSVZonePolygon]
    ) {
        self.version = version
        self.zoneData = [HKSVZoneData(method: method, polygons: polygons)]
    }

    /// Application method of the first zone data entry (normal when there is none).
    public var method: HKSVZoneApplicationMethod {
        zoneData.first?.method ?? .normal
    }

    /// Polygons of the first zone data entry.
    public var polygons: [HKSVZonePolygon] {
        zoneData.first?.polygons ?? []
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(version)),
        ] + HKSVTLV.listItems(0x02, zoneData.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraZones {
        let tlv = try HKSVTLV.decode(data)
        let version = try HKSVTLV.requireUInt8(tlv, 0x01, "Camera Zones.Zone Data Version")
        guard version == HKSV2Constants.zonesDataVersion else {
            throw HKSV2TLVError.invalidValue(field: "Camera Zones.Zone Data Version", value: "\(version)")
        }
        let zoneData = try tlv.values(ofType: 0x02).map(HKSVZoneData.decode)
        return HKSVCameraZones(version: version, zoneData: zoneData)
    }
}

// MARK: - Buffer management (0x8013, 0x8017, 0x8014, 0x8016)

/// `Buffer Upload Command` write value (0x8013).
public struct HKSVBufferUploadCommand: Sendable, Equatable {
    public enum Command: UInt8, Sendable, Equatable, CaseIterable {
        case start = 1
        case startAndStop = 2
        case stop = 3
    }

    public enum StopAction: UInt8, Sendable, Equatable, CaseIterable {
        case pause = 1
        case finalize = 2
    }

    public var sessionID: UInt64
    public var command: Command
    /// 64-bit NTP timestamp at which the uploaded clip should begin.
    public var start: UInt64?
    /// 64-bit NTP timestamp at which the uploaded clip should stop.
    public var stop: UInt64?
    public var stopAction: StopAction?

    public init(
        sessionID: UInt64,
        command: Command,
        start: UInt64? = nil,
        stop: UInt64? = nil,
        stopAction: StopAction? = nil
    ) {
        self.sessionID = sessionID
        self.command = command
        self.start = start
        self.stop = stop
        self.stopAction = stopAction
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(sessionID)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(command.rawValue)),
        ]
        if let start { items.append(TLV8.Item(type: 0x03, value: HKSVTLV.uint64LE(start))) }
        if let stop { items.append(TLV8.Item(type: 0x04, value: HKSVTLV.uint64LE(stop))) }
        if let stopAction { items.append(TLV8.Item(type: 0x05, value: HKSVTLV.uint8(stopAction.rawValue))) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVBufferUploadCommand {
        let tlv = try HKSVTLV.decode(data)
        return HKSVBufferUploadCommand(
            sessionID: try HKSVTLV.requireUInt64LE(tlv, 0x01, "Buffer Upload Command.Session ID"),
            command: try HKSVTLV.requireEnum(tlv, 0x02, "Buffer Upload Command.Command", as: Command.self),
            start: try HKSVTLV.optionalUInt64LE(tlv, 0x03, "Buffer Upload Command.Start"),
            stop: try HKSVTLV.optionalUInt64LE(tlv, 0x04, "Buffer Upload Command.Stop"),
            stopAction: try HKSVTLV.optionalEnum(tlv, 0x05, "Buffer Upload Command.Stop Action", as: StopAction.self)
        )
    }
}

/// `Buffer Upload Command` response: `{ 1: Clip ID (uint64) }`.
public struct HKSVBufferUploadResponse: Sendable, Equatable {
    public var clipID: UInt64

    public init(clipID: UInt64) {
        self.clipID = clipID
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(clipID))]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVBufferUploadResponse {
        let tlv = try HKSVTLV.decode(data)
        return HKSVBufferUploadResponse(clipID: try HKSVTLV.requireUInt64LE(tlv, 0x01, "Buffer Upload Command Response.Clip ID"))
    }
}

/// `Buffer Activity Command` write value (0x8017): a hub's verdict for one fragment.
public struct HKSVBufferActivityCommand: Sendable, Equatable {
    public enum Activity: UInt8, Sendable, Equatable, CaseIterable {
        case shouldRecord = 1
        case shouldNotRecord = 2
    }

    /// 64-bit NTP timestamp of the fragment start.
    public var start: UInt64
    /// Duration in milliseconds.
    public var durationMilliseconds: UInt64
    public var activity: Activity

    public init(start: UInt64, durationMilliseconds: UInt64, activity: Activity) {
        self.start = start
        self.durationMilliseconds = durationMilliseconds
        self.activity = activity
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(start)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint64LE(durationMilliseconds)),
            TLV8.Item(type: 0x03, value: HKSVTLV.uint8(activity.rawValue)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVBufferActivityCommand {
        let tlv = try HKSVTLV.decode(data)
        return HKSVBufferActivityCommand(
            start: try HKSVTLV.requireUInt64LE(tlv, 0x01, "Buffer Activity Command.Start"),
            durationMilliseconds: try HKSVTLV.requireUInt64LE(tlv, 0x02, "Buffer Activity Command.Duration"),
            activity: try HKSVTLV.requireEnum(tlv, 0x03, "Buffer Activity Command.Activity", as: Activity.self)
        )
    }
}

/// CMAF error codes reported in a `Camera Buffer Event CMAF Error TLV8`.
public enum HKSVCMAFError: UInt8, Sendable, Equatable, CaseIterable {
    case none = 0
    case unknown = 1
    case cannotFindHost = 2
    case certConnectionFailure = 3
    case cannotCertify = 4
    case invalidState = 5
    case requiresRetry = 6
    case noResponse = 7
    case maxSessionTimeExceeded = 8
    case canceled = 9
    case mp4Error = 10
    case connectionFailed = 11
    case timeout = 12
    case outOfResources = 13
    case invalidData = 14
    case httpBadRequest = 15
    case httpInvalidToken = 16
    case httpCameraZoneDisabled = 17
    case httpMismatchedToken = 18
    case httpNotFound = 19
    case httpInitMissing = 20
    case httpUnsupportedMediaType = 21
    case httpBlocked = 22
    case httpCertificateExpired = 23
    case httpInternalServerError = 24
    case httpServiceUnavailable = 25
    case httpCameraZoneDoesNotExist = 26
}

/// One `Camera Buffer Event TLV8` entry inside a `Buffer Event Command` response.
public struct HKSVBufferEvent: Sendable, Equatable {
    public enum Kind: UInt8, Sendable, Equatable, CaseIterable {
        case cmafSessionStart = 1
        case cmafSessionStop = 2
        case motion = 3
        case cmafError = 4
    }

    public enum Payload: Sendable, Equatable {
        case cmafSessionStart(sessionID: UInt64)
        case cmafSessionStop(sessionID: UInt64)
        case motion(active: Bool)
        case cmafError(sessionID: UInt64, error: HKSVCMAFError)

        public var kind: Kind {
            switch self {
            case .cmafSessionStart: return .cmafSessionStart
            case .cmafSessionStop: return .cmafSessionStop
            case .motion: return .motion
            case .cmafError: return .cmafError
            }
        }
    }

    public var sequenceNumber: UInt64
    public var payload: Payload

    public init(sequenceNumber: UInt64, payload: Payload) {
        self.sequenceNumber = sequenceNumber
        self.payload = payload
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(sequenceNumber)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(payload.kind.rawValue)),
        ]
        switch payload {
        case .cmafSessionStart(let sessionID):
            items.append(TLV8.Item(
                type: 0x03,
                value: TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(sessionID))]).encoded
            ))
        case .cmafSessionStop(let sessionID):
            items.append(TLV8.Item(
                type: 0x04,
                value: TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(sessionID))]).encoded
            ))
        case .motion(let active):
            items.append(TLV8.Item(
                type: 0x05,
                value: TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.bool(active))]).encoded
            ))
        case .cmafError(let sessionID, let error):
            let nested = TLV8([
                TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(sessionID)),
                TLV8.Item(type: 0x02, value: HKSVTLV.uint8(error.rawValue)),
            ]).encoded
            items.append(TLV8.Item(type: 0x06, value: nested))
        }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVBufferEvent {
        let tlv = try HKSVTLV.decode(data)
        let sequenceNumber = try HKSVTLV.requireUInt64LE(tlv, 0x01, "Camera Buffer Event.Sequence Number")
        let kind = try HKSVTLV.requireEnum(tlv, 0x02, "Camera Buffer Event.Type", as: Kind.self)
        switch kind {
        case .cmafSessionStart:
            let inner = try HKSVTLV.decode(try HKSVTLV.requireData(tlv, 0x03, "Camera Buffer Event.CMAF Session Start"))
            let sessionID = try HKSVTLV.requireUInt64LE(inner, 0x01, "CMAF Session Start.CMAF Session ID")
            return HKSVBufferEvent(sequenceNumber: sequenceNumber, payload: .cmafSessionStart(sessionID: sessionID))
        case .cmafSessionStop:
            let inner = try HKSVTLV.decode(try HKSVTLV.requireData(tlv, 0x04, "Camera Buffer Event.CMAF Session Stop"))
            let sessionID = try HKSVTLV.requireUInt64LE(inner, 0x01, "CMAF Session Stop.CMAF Session ID")
            return HKSVBufferEvent(sequenceNumber: sequenceNumber, payload: .cmafSessionStop(sessionID: sessionID))
        case .motion:
            let inner = try HKSVTLV.decode(try HKSVTLV.requireData(tlv, 0x05, "Camera Buffer Event.Motion"))
            let active = try HKSVTLV.requireBool(inner, 0x01, "CMAF Motion.Active")
            return HKSVBufferEvent(sequenceNumber: sequenceNumber, payload: .motion(active: active))
        case .cmafError:
            let inner = try HKSVTLV.decode(try HKSVTLV.requireData(tlv, 0x06, "Camera Buffer Event.CMAF Error"))
            let sessionID = try HKSVTLV.requireUInt64LE(inner, 0x01, "CMAF Error.CMAF Session ID")
            let error = try HKSVTLV.requireEnum(inner, 0x02, "CMAF Error.CMAF Error", as: HKSVCMAFError.self)
            return HKSVBufferEvent(sequenceNumber: sequenceNumber, payload: .cmafError(sessionID: sessionID, error: error))
        }
    }
}

/// `Buffer Event Command` write value (0x8014).
public struct HKSVBufferEventCommand: Sendable, Equatable {
    public enum Command: UInt8, Sendable, Equatable, CaseIterable {
        case query = 1
        case acknowledge = 2
    }

    public var command: Command
    public var sequenceNumber: UInt64?
    public var limit: UInt64?

    public init(command: Command, sequenceNumber: UInt64? = nil, limit: UInt64? = nil) {
        self.command = command
        self.sequenceNumber = sequenceNumber
        self.limit = limit
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVTLV.uint8(command.rawValue)),
        ]
        if let sequenceNumber { items.append(TLV8.Item(type: 0x02, value: HKSVTLV.uint64LE(sequenceNumber))) }
        if let limit { items.append(TLV8.Item(type: 0x03, value: HKSVTLV.uint64LE(limit))) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVBufferEventCommand {
        let tlv = try HKSVTLV.decode(data)
        return HKSVBufferEventCommand(
            command: try HKSVTLV.requireEnum(tlv, 0x01, "Buffer Event Command.Command", as: Command.self),
            sequenceNumber: try HKSVTLV.optionalUInt64LE(tlv, 0x02, "Buffer Event Command.Sequence Number"),
            limit: try HKSVTLV.optionalUInt64LE(tlv, 0x03, "Buffer Event Command.Limit")
        )
    }
}

/// `Buffer Event Command` response: `{ 1: repeated Camera Buffer Event TLV8 }`.
public struct HKSVBufferEventResponse: Sendable, Equatable {
    public var events: [HKSVBufferEvent]

    public init(events: [HKSVBufferEvent] = []) {
        self.events = events
    }

    public var encoded: Data {
        TLV8(HKSVTLV.listItems(0x01, events.map(\.encoded))).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVBufferEventResponse {
        let tlv = try HKSVTLV.decode(data)
        let events = try tlv.values(ofType: 0x01).map(HKSVBufferEvent.decode)
        return HKSVBufferEventResponse(events: events)
    }
}

/// `Camera Recording Publishing Point` characteristic value (0x8016).
///
/// `{ 1: URL (string, ends in "/"), 2: repeated Certificate TLV8 }` where each certificate TLV is
/// `{ 1: Certificate (DER data) }`.
public struct HKSVCameraRecordingPublishingPoint: Sendable, Equatable {
    public var url: String
    public var serverCACertificates: [Data]

    public init(url: String, serverCACertificates: [Data] = []) {
        self.url = url
        self.serverCACertificates = serverCACertificates
    }

    public var encoded: Data {
        let certificates = serverCACertificates.map { certificate in
            TLV8([TLV8.Item(type: 0x01, value: certificate)]).encoded
        }
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: Data(url.utf8)),
        ] + HKSVTLV.listItems(0x02, certificates)
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraRecordingPublishingPoint {
        let tlv = try HKSVTLV.decode(data)
        let url = try HKSVTLV.requireString(tlv, 0x01, "Publishing Point.URL")
        let certificates = try tlv.values(ofType: 0x02).map { entry -> Data in
            let inner = try HKSVTLV.decode(entry)
            return try HKSVTLV.requireData(inner, 0x01, "Server CA Certificate.Certificate")
        }
        return HKSVCameraRecordingPublishingPoint(url: url, serverCACertificates: certificates)
    }
}

// MARK: - Keys and certificates (0x8051, 0x8052, 0x8081, 0x8082, 0x8083)

/// `Camera Key` write value (0x8051).
public struct HKSVCameraKey: Sendable, Equatable {
    public var key: Data
    public var keyNumber: UInt64

    public init(key: Data, keyNumber: UInt64) {
        self.key = key
        self.keyNumber = keyNumber
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: key),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint64LE(keyNumber)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraKey {
        let tlv = try HKSVTLV.decode(data)
        return HKSVCameraKey(
            key: try HKSVTLV.requireData(tlv, 0x01, "Camera Key.Key"),
            keyNumber: try HKSVTLV.requireUInt64LE(tlv, 0x02, "Camera Key.Key Number")
        )
    }
}

/// `Camera Key ID` value (0x8052): `{ 1: Key ID (uint64) }`.
public struct HKSVCameraKeyID: Sendable, Equatable {
    public var keyID: UInt64

    public init(keyID: UInt64) {
        self.keyID = keyID
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(keyID))]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraKeyID {
        let tlv = try HKSVTLV.decode(data)
        return HKSVCameraKeyID(keyID: try HKSVTLV.requireUInt64LE(tlv, 0x01, "Camera Key ID.Key ID"))
    }
}

/// `Camera Client CSR` write value: `{ 1: Nonce (32 random bytes) }`.
public struct HKSVCameraClientCSRRequest: Sendable, Equatable {
    public var nonce: Data

    public init(nonce: Data) {
        self.nonce = nonce
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: nonce)]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraClientCSRRequest {
        let tlv = try HKSVTLV.decode(data)
        return HKSVCameraClientCSRRequest(nonce: try HKSVTLV.requireData(tlv, 0x01, "Camera Client CSR.Nonce"))
    }
}

/// `Camera Client CSR` response: `{ 1: CSR (DER), 2: Nonce Signature (raw r||s, max 128 bytes) }`.
public struct HKSVCameraClientCSRResponse: Sendable, Equatable {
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

    public static func decode(_ data: Data) throws -> HKSVCameraClientCSRResponse {
        let tlv = try HKSVTLV.decode(data)
        return HKSVCameraClientCSRResponse(
            csr: try HKSVTLV.requireData(tlv, 0x01, "Camera Client CSR Response.CSR"),
            nonceSignature: try HKSVTLV.requireData(tlv, 0x02, "Camera Client CSR Response.Nonce Signature")
        )
    }
}

/// `Camera Client Certificate` write value: issued client certificate and issuing CA (DER).
public struct HKSVCameraClientCertificate: Sendable, Equatable {
    public var certificate: Data
    public var ca: Data

    public init(certificate: Data, ca: Data) {
        self.certificate = certificate
        self.ca = ca
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: certificate),
            TLV8.Item(type: 0x02, value: ca),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraClientCertificate {
        let tlv = try HKSVTLV.decode(data)
        return HKSVCameraClientCertificate(
            certificate: try HKSVTLV.requireData(tlv, 0x01, "Camera Client Certificate.Client Certificate"),
            ca: try HKSVTLV.requireData(tlv, 0x02, "Camera Client Certificate.CA")
        )
    }
}

/// `Camera Client Certificate Status` value: `{ 1: Needs Update (boolean) }`.
public struct HKSVCameraClientCertificateStatus: Sendable, Equatable {
    public var needsUpdate: Bool

    public init(needsUpdate: Bool = false) {
        self.needsUpdate = needsUpdate
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.bool(needsUpdate))]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVCameraClientCertificateStatus {
        let tlv = try HKSVTLV.decode(data)
        return HKSVCameraClientCertificateStatus(needsUpdate: try HKSVTLV.requireBool(tlv, 0x01, "Camera Client Certificate Status.Needs Update"))
    }
}

// MARK: - RTP Streaming Control (0x8045)

/// `RTP Streaming Control` write value (0x8045).
public struct HKSVRTPStreamingControlRequest: Sendable, Equatable {
    public enum Command: UInt8, Sendable, Equatable, CaseIterable {
        case end = 1
        case start = 2
    }

    /// UUID written to Setup Endpoints for this session (16 bytes).
    public var sessionIdentifier: UUID
    public var command: Command
    /// Present only when `command == .start`.
    public var videoTier: UInt32?
    /// SSRC for the video RTP stream; present only for `.start`.
    public var videoSSRC: UInt32?
    /// Present only when `command == .start`.
    public var audioTier: UInt32?
    /// SSRC for the audio RTP stream; present only for `.start`.
    public var audioSSRC: UInt32?

    public init(
        sessionIdentifier: UUID,
        command: Command,
        videoTier: UInt32? = nil,
        videoSSRC: UInt32? = nil,
        audioTier: UInt32? = nil,
        audioSSRC: UInt32? = nil
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.command = command
        self.videoTier = videoTier
        self.videoSSRC = videoSSRC
        self.audioTier = audioTier
        self.audioSSRC = audioSSRC
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(command.rawValue)),
        ]
        if let videoTier { items.append(TLV8.Item(type: 0x03, value: HKSVTLV.uint32LE(videoTier))) }
        if let videoSSRC { items.append(TLV8.Item(type: 0x04, value: HKSVTLV.uint32LE(videoSSRC))) }
        if let audioTier { items.append(TLV8.Item(type: 0x05, value: HKSVTLV.uint32LE(audioTier))) }
        if let audioSSRC { items.append(TLV8.Item(type: 0x06, value: HKSVTLV.uint32LE(audioSSRC))) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVRTPStreamingControlRequest {
        let tlv = try HKSVTLV.decode(data)
        return HKSVRTPStreamingControlRequest(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "RTP Streaming Control.Session Identifier"),
                field: "RTP Streaming Control.Session Identifier"
            ),
            command: try HKSVTLV.requireEnum(tlv, 0x02, "RTP Streaming Control.Command", as: Command.self),
            videoTier: try HKSVTLV.optionalUInt32LE(tlv, 0x03, "RTP Streaming Control.Video Tier"),
            videoSSRC: try HKSVTLV.optionalUInt32LE(tlv, 0x04, "RTP Streaming Control.Video SSRC"),
            audioTier: try HKSVTLV.optionalUInt32LE(tlv, 0x05, "RTP Streaming Control.Audio Tier"),
            audioSSRC: try HKSVTLV.optionalUInt32LE(tlv, 0x06, "RTP Streaming Control.Audio SSRC")
        )
    }
}

/// `RTP Streaming Control` read/response value.
public struct HKSVRTPStreamingControlResponse: Sendable, Equatable {
    public enum Status: UInt8, Sendable, Equatable, CaseIterable {
        case success = 0
        case unknownSessionIdentifier = 1
        case noSuchStream = 2
        case busy = 3
        case error = 4
    }

    public var sessionIdentifier: UUID
    public var status: Status

    public init(sessionIdentifier: UUID, status: Status) {
        self.sessionIdentifier = sessionIdentifier
        self.status = status
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(status.rawValue)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVRTPStreamingControlResponse {
        let tlv = try HKSVTLV.decode(data)
        return HKSVRTPStreamingControlResponse(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "RTP Streaming Control Response.Session Identifier"),
                field: "RTP Streaming Control Response.Session Identifier"
            ),
            status: try HKSVTLV.requireEnum(tlv, 0x02, "RTP Streaming Control Response.Status", as: Status.self)
        )
    }
}

// MARK: - WebRTC (0x8053, 0x8054, 0x8056, 0x8058, 0x805C)

/// `SFrame Key Data TLV8`: `{ 1: Key (data), 2: KID (uint64) }`.
public struct HKSVSFrameKey: Sendable, Equatable {
    public var key: Data
    public var kid: UInt64

    public init(key: Data, kid: UInt64) {
        self.key = key
        self.kid = kid
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: key),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint64LE(kid)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVSFrameKey {
        let tlv = try HKSVTLV.decode(data)
        return HKSVSFrameKey(
            key: try HKSVTLV.requireData(tlv, 0x01, "SFrame Key Data.Key"),
            kid: try HKSVTLV.requireUInt64LE(tlv, 0x02, "SFrame Key Data.KID")
        )
    }
}

/// `SFrame KID TLV8`: `{ 1: KID (uint64) }`.
public struct HKSVSFrameKID: Sendable, Equatable {
    public var kid: UInt64

    public init(kid: UInt64) {
        self.kid = kid
    }

    public var encoded: Data {
        TLV8([TLV8.Item(type: 0x01, value: HKSVTLV.uint64LE(kid))]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVSFrameKID {
        let tlv = try HKSVTLV.decode(data)
        return HKSVSFrameKID(kid: try HKSVTLV.requireUInt64LE(tlv, 0x01, "SFrame KID.KID"))
    }
}

/// `WebRTC Offer Options TLV8`: `{ 1: SFrame Enabled (boolean) }`.
public struct HKSVWebRTCOfferOptions: Sendable, Equatable {
    public var sframeEnabled: Bool?

    public init(sframeEnabled: Bool? = nil) {
        self.sframeEnabled = sframeEnabled
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let sframeEnabled { items.append(TLV8.Item(type: 0x01, value: HKSVTLV.bool(sframeEnabled))) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCOfferOptions {
        let tlv = try HKSVTLV.decode(data)
        return HKSVWebRTCOfferOptions(sframeEnabled: try HKSVTLV.optionalBool(tlv, 0x01, "WebRTC Offer Options.SFrame Enabled"))
    }
}

/// `WebRTC ICE Candidate TLV8`.
public struct HKSVWebRTCICECandidate: Sendable, Equatable {
    /// RFC 8825 candidate string.
    public var candidate: String
    /// Media stream identification tag, or nil when no association exists.
    public var sdpMid: String?
    /// Zero-based index of the media description, or nil when no association exists.
    public var sdpMLineIndex: UInt16?

    public init(candidate: String, sdpMid: String? = nil, sdpMLineIndex: UInt16? = nil) {
        self.candidate = candidate
        self.sdpMid = sdpMid
        self.sdpMLineIndex = sdpMLineIndex
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [TLV8.Item(type: 0x01, value: Data(candidate.utf8))]
        if let sdpMid { items.append(TLV8.Item(type: 0x02, value: Data(sdpMid.utf8))) }
        if let sdpMLineIndex { items.append(TLV8.Item(type: 0x03, value: HKSVTLV.uint16LE(sdpMLineIndex))) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCICECandidate {
        let tlv = try HKSVTLV.decode(data)
        let index: UInt16? = tlv.contains(type: 0x03)
            ? try HKSVTLV.requireUInt16LE(tlv, 0x03, "WebRTC ICE Candidate.SDP MLine Index")
            : nil
        return HKSVWebRTCICECandidate(
            candidate: try HKSVTLV.requireString(tlv, 0x01, "WebRTC ICE Candidate.Candidate"),
            sdpMid: try HKSVTLV.optionalString(tlv, 0x02, "WebRTC ICE Candidate.SDP Mid"),
            sdpMLineIndex: index
        )
    }
}

public enum HKSVWebRTCSolicitOfferStatus: UInt8, Sendable, Equatable, CaseIterable {
    case success = 0
    case privacyModeActive = 1
    case error = 2
}

/// `WebRTC Streaming Status` enumeration shared by Provide Answer, Streaming Control,
/// Reoffer and Update Session.
public enum HKSVWebRTCStreamingStatus: UInt8, Sendable, Equatable, CaseIterable {
    case success = 0
    case unknownSessionIdentifier = 1
    case busy = 2
    case error = 3
}

/// `WebRTC Solicit Offer` write value (0x8053): `{ 1: Options (WebRTC Offer Options TLV8) }`.
public struct HKSVWebRTCSolicitOfferRequest: Sendable, Equatable {
    public var options: HKSVWebRTCOfferOptions?

    public init(options: HKSVWebRTCOfferOptions? = nil) {
        self.options = options
    }

    public var encoded: Data {
        var items: [TLV8.Item] = []
        if let options { items.append(TLV8.Item(type: 0x01, value: options.encoded)) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCSolicitOfferRequest {
        let tlv = try HKSVTLV.decode(data)
        guard tlv.contains(type: 0x01) else { return HKSVWebRTCSolicitOfferRequest(options: nil) }
        let optionsData = try HKSVTLV.requireData(tlv, 0x01, "Solicit Offer.Options")
        return HKSVWebRTCSolicitOfferRequest(options: try HKSVWebRTCOfferOptions.decode(optionsData))
    }
}

/// `WebRTC Solicit Offer` response value.
public struct HKSVWebRTCSolicitOfferResponse: Sendable, Equatable {
    public var sessionIdentifier: UUID
    public var sdpOffer: String?
    public var additionalCandidates: [HKSVWebRTCICECandidate]
    public var status: HKSVWebRTCSolicitOfferStatus
    public var sframeConfiguration: HKSVSFrameKey?

    public init(
        sessionIdentifier: UUID,
        sdpOffer: String? = nil,
        additionalCandidates: [HKSVWebRTCICECandidate] = [],
        status: HKSVWebRTCSolicitOfferStatus,
        sframeConfiguration: HKSVSFrameKey? = nil
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.sdpOffer = sdpOffer
        self.additionalCandidates = additionalCandidates
        self.status = status
        self.sframeConfiguration = sframeConfiguration
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
        ]
        if let sdpOffer { items.append(TLV8.Item(type: 0x02, value: Data(sdpOffer.utf8))) }
        items += HKSVTLV.listItems(0x03, additionalCandidates.map(\.encoded))
        items.append(TLV8.Item(type: 0x04, value: HKSVTLV.uint8(status.rawValue)))
        if let sframeConfiguration { items.append(TLV8.Item(type: 0x05, value: sframeConfiguration.encoded)) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCSolicitOfferResponse {
        let tlv = try HKSVTLV.decode(data)
        let candidates = try tlv.values(ofType: 0x03).map(HKSVWebRTCICECandidate.decode)
        var sframe: HKSVSFrameKey?
        if let sframeData = tlv.value(ofType: 0x05) {
            sframe = try HKSVSFrameKey.decode(sframeData)
        }
        return HKSVWebRTCSolicitOfferResponse(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Solicit Offer Response.Session Identifier"),
                field: "Solicit Offer Response.Session Identifier"
            ),
            sdpOffer: try HKSVTLV.optionalString(tlv, 0x02, "Solicit Offer Response.SDP Offer"),
            additionalCandidates: candidates,
            status: try HKSVTLV.requireEnum(tlv, 0x04, "Solicit Offer Response.Status", as: HKSVWebRTCSolicitOfferStatus.self),
            sframeConfiguration: sframe
        )
    }
}

/// `WebRTC Provide Answer` write value (0x8054).
public struct HKSVWebRTCProvideAnswerRequest: Sendable, Equatable {
    public var sessionIdentifier: UUID
    public var sdpAnswer: String
    public var additionalCandidates: [HKSVWebRTCICECandidate]

    public init(sessionIdentifier: UUID, sdpAnswer: String, additionalCandidates: [HKSVWebRTCICECandidate] = []) {
        self.sessionIdentifier = sessionIdentifier
        self.sdpAnswer = sdpAnswer
        self.additionalCandidates = additionalCandidates
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
            TLV8.Item(type: 0x02, value: Data(sdpAnswer.utf8)),
        ] + HKSVTLV.listItems(0x03, additionalCandidates.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCProvideAnswerRequest {
        let tlv = try HKSVTLV.decode(data)
        return HKSVWebRTCProvideAnswerRequest(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Provide Answer.Session Identifier"),
                field: "Provide Answer.Session Identifier"
            ),
            sdpAnswer: try HKSVTLV.requireString(tlv, 0x02, "Provide Answer.SDP Answer"),
            additionalCandidates: try tlv.values(ofType: 0x03).map(HKSVWebRTCICECandidate.decode)
        )
    }
}

/// `WebRTC Provide Answer` response / `Streaming Control` response / `Update Session` response.
public struct HKSVWebRTCSessionStatusResponse: Sendable, Equatable {
    public var sessionIdentifier: UUID
    public var status: HKSVWebRTCStreamingStatus

    public init(sessionIdentifier: UUID, status: HKSVWebRTCStreamingStatus) {
        self.sessionIdentifier = sessionIdentifier
        self.status = status
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(status.rawValue)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCSessionStatusResponse {
        let tlv = try HKSVTLV.decode(data)
        return HKSVWebRTCSessionStatusResponse(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "WebRTC Session Status.Session Identifier"),
                field: "WebRTC Session Status.Session Identifier"
            ),
            status: try HKSVTLV.requireEnum(tlv, 0x02, "WebRTC Session Status.Status", as: HKSVWebRTCStreamingStatus.self)
        )
    }
}

/// `WebRTC Streaming Control` write value (0x8056).
public struct HKSVWebRTCStreamingControlRequest: Sendable, Equatable {
    public enum Command: UInt8, Sendable, Equatable, CaseIterable {
        case end = 1
    }

    public var sessionIdentifier: UUID
    public var command: Command

    public init(sessionIdentifier: UUID, command: Command = .end) {
        self.sessionIdentifier = sessionIdentifier
        self.command = command
    }

    public var encoded: Data {
        TLV8([
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
            TLV8.Item(type: 0x02, value: HKSVTLV.uint8(command.rawValue)),
        ]).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCStreamingControlRequest {
        let tlv = try HKSVTLV.decode(data)
        return HKSVWebRTCStreamingControlRequest(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Streaming Control.Session Identifier"),
                field: "Streaming Control.Session Identifier"
            ),
            command: try HKSVTLV.requireEnum(tlv, 0x02, "Streaming Control.Command", as: Command.self)
        )
    }
}

/// `WebRTC Reoffer` write value (0x8058).
public struct HKSVWebRTCReofferRequest: Sendable, Equatable {
    public var sessionIdentifier: UUID
    public var sdpOffer: String
    public var options: HKSVWebRTCOfferOptions?

    public init(sessionIdentifier: UUID, sdpOffer: String, options: HKSVWebRTCOfferOptions? = nil) {
        self.sessionIdentifier = sessionIdentifier
        self.sdpOffer = sdpOffer
        self.options = options
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
            TLV8.Item(type: 0x02, value: Data(sdpOffer.utf8)),
        ]
        if let options { items.append(TLV8.Item(type: 0x03, value: options.encoded)) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCReofferRequest {
        let tlv = try HKSVTLV.decode(data)
        var options: HKSVWebRTCOfferOptions?
        if let optionsData = tlv.value(ofType: 0x03) {
            options = try HKSVWebRTCOfferOptions.decode(optionsData)
        }
        return HKSVWebRTCReofferRequest(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Reoffer.Session Identifier"),
                field: "Reoffer.Session Identifier"
            ),
            sdpOffer: try HKSVTLV.requireString(tlv, 0x02, "Reoffer.SDP Offer"),
            options: options
        )
    }
}

/// `WebRTC Reoffer` response value.
public struct HKSVWebRTCReofferResponse: Sendable, Equatable {
    public var sessionIdentifier: UUID
    public var sdpAnswer: String?
    public var status: HKSVWebRTCStreamingStatus
    public var sframeConfiguration: HKSVSFrameKey?

    public init(
        sessionIdentifier: UUID,
        sdpAnswer: String? = nil,
        status: HKSVWebRTCStreamingStatus,
        sframeConfiguration: HKSVSFrameKey? = nil
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.sdpAnswer = sdpAnswer
        self.status = status
        self.sframeConfiguration = sframeConfiguration
    }

    public var encoded: Data {
        var items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
        ]
        if let sdpAnswer { items.append(TLV8.Item(type: 0x02, value: Data(sdpAnswer.utf8))) }
        items.append(TLV8.Item(type: 0x03, value: HKSVTLV.uint8(status.rawValue)))
        if let sframeConfiguration { items.append(TLV8.Item(type: 0x04, value: sframeConfiguration.encoded)) }
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCReofferResponse {
        let tlv = try HKSVTLV.decode(data)
        var sframe: HKSVSFrameKey?
        if let sframeData = tlv.value(ofType: 0x04) {
            sframe = try HKSVSFrameKey.decode(sframeData)
        }
        return HKSVWebRTCReofferResponse(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Reoffer Response.Session Identifier"),
                field: "Reoffer Response.Session Identifier"
            ),
            sdpAnswer: try HKSVTLV.optionalString(tlv, 0x02, "Reoffer Response.SDP Answer"),
            status: try HKSVTLV.requireEnum(tlv, 0x03, "Reoffer Response.Status", as: HKSVWebRTCStreamingStatus.self),
            sframeConfiguration: sframe
        )
    }
}

/// `WebRTC Update Session` write value (0x805C).
public struct HKSVWebRTCUpdateSessionRequest: Sendable, Equatable {
    public var sessionIdentifier: UUID
    /// Repeated SFrame Key Data TLV8s to install for decoding a viewer's media.
    public var receiveKeysToAdd: [HKSVSFrameKey]
    /// Repeated SFrame KID TLV8s to remove.
    public var receiveKIDsToRemove: [HKSVSFrameKID]

    public init(
        sessionIdentifier: UUID,
        receiveKeysToAdd: [HKSVSFrameKey] = [],
        receiveKIDsToRemove: [HKSVSFrameKID] = []
    ) {
        self.sessionIdentifier = sessionIdentifier
        self.receiveKeysToAdd = receiveKeysToAdd
        self.receiveKIDsToRemove = receiveKIDsToRemove
    }

    public var encoded: Data {
        let items: [TLV8.Item] = [
            TLV8.Item(type: 0x01, value: HKSVUUID.data(from: sessionIdentifier)),
        ] + HKSVTLV.listItems(0x02, receiveKeysToAdd.map(\.encoded))
            + HKSVTLV.listItems(0x03, receiveKIDsToRemove.map(\.encoded))
        return TLV8(items).encoded
    }

    public static func decode(_ data: Data) throws -> HKSVWebRTCUpdateSessionRequest {
        let tlv = try HKSVTLV.decode(data)
        return HKSVWebRTCUpdateSessionRequest(
            sessionIdentifier: try HKSVUUID.requireUUID(
                try HKSVTLV.requireData(tlv, 0x01, "Update Session.Session Identifier"),
                field: "Update Session.Session Identifier"
            ),
            receiveKeysToAdd: try tlv.values(ofType: 0x02).map(HKSVSFrameKey.decode),
            receiveKIDsToRemove: try tlv.values(ofType: 0x03).map(HKSVSFrameKID.decode)
        )
    }
}
