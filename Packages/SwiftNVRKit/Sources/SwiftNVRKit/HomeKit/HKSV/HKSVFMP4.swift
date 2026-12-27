import Foundation

/// One ISO Base Media File Format (ISO BMFF) box located inside a byte buffer.
public struct HKSVISOBox: Sendable, Equatable {
    /// Four-character box type (non-printable bytes are rendered as `?`).
    public let type: String
    /// Offset of the box start within the parsed buffer.
    public let offset: Int
    /// Total box size in bytes, including the header.
    public let size: Int
    /// Header size: 8, or 16 for a 64-bit `largesize` box.
    public let headerSize: Int

    public init(type: String, offset: Int, size: Int, headerSize: Int) {
        self.type = type
        self.offset = offset
        self.size = size
        self.headerSize = headerSize
    }

    /// Range of the box payload (excluding the header) in the parsed buffer.
    public var payloadRange: Range<Int> {
        (offset + headerSize)..<(offset + size)
    }

    public var payloadSize: Int {
        size - headerSize
    }

    /// Container boxes whose payload consists of child boxes.
    public var isContainer: Bool {
        ["moov", "trak", "mdia", "minf", "stbl", "mvex", "moof", "traf", "edts", "dinf", "udta", "mfra"].contains(type)
    }
}

/// Fragmented-MP4 / CMAF helpers for HomeKit Secure Video recordings.
///
/// The hub requires each recording fragment to be preceded by a `prft` (producer reference time)
/// box carrying the wall-clock time (64-bit NTP) at which the fragment begins, followed by `moof`
/// and `mdat`. Without `prft` the hub pulls the recording but writes no verdict and keeps nothing.
public enum HKSVFMP4 {
    /// Seconds between the NTP epoch (1900-01-01) and the Unix epoch (1970-01-01).
    public static let ntpUnixEpochOffset: Double = 2_208_988_800

    // MARK: Box encoding

    /// Wraps `payload` in an ISO BMFF box with a 32-bit size field.
    public static func box(type: String, payload: Data) -> Data {
        let typeBytes = fourCC(type)
        let size = UInt32(8 + payload.count)
        var data = Data(capacity: 8 + payload.count)
        data.append(bigEndian: size)
        data.append(contentsOf: typeBytes)
        data.append(payload)
        return data
    }

    /// Wraps `payload` in a FullBox (`version` + 24-bit `flags` prefix inside the payload).
    public static func fullBox(type: String, version: UInt8 = 0, flags: UInt32 = 0, payload: Data) -> Data {
        var content = Data(capacity: 4 + payload.count)
        content.append(version)
        content.append(UInt8((flags >> 16) & 0xFF))
        content.append(UInt8((flags >> 8) & 0xFF))
        content.append(UInt8(flags & 0xFF))
        content.append(payload)
        return box(type: type, payload: content)
    }

    /// 64-bit NTP timestamp: seconds since 1900 in the upper 32 bits, binary fraction in the lower
    /// 32 bits.
    public static func ntpTimestamp(from date: Date) -> UInt64 {
        let seconds = date.timeIntervalSince1970 + ntpUnixEpochOffset
        let whole = floor(seconds)
        let fraction = seconds - whole
        let upper = UInt32(truncatingIfNeeded: Int64(whole))
        let lower = UInt32(max(0, min(Double(UInt32.max), fraction * 4_294_967_296)))
        return (UInt64(upper) << 32) | UInt64(lower)
    }

    /// Converts a 64-bit NTP timestamp back to a `Date`.
    public static func date(fromNTPTimestamp timestamp: UInt64) -> Date {
        let upper = Double(timestamp >> 32)
        let lower = Double(timestamp & 0xFFFF_FFFF) / 4_294_967_296
        return Date(timeIntervalSince1970: upper + lower - ntpUnixEpochOffset)
    }

    /// Builds the 32-byte `prft` box described in appendix A of the HKSV v3 guide:
    ///
    /// | Offset | Field |
    /// |---|---|
    /// | 0-3 | size = 32 |
    /// | 4-7 | `prft` |
    /// | 8 | version = 1 |
    /// | 9-11 | flags = 24 (0x000018) |
    /// | 12-15 | reference track ID (big-endian) |
    /// | 16-23 | NTP timestamp of the fragment start (big-endian) |
    /// | 24-31 | first decode time in the video track's timescale (big-endian) |
    public static func prftBox(referenceTrackID: UInt32, ntpTimestamp: UInt64, mediaTime: UInt64) -> Data {
        var data = Data(capacity: 32)
        data.append(bigEndian: UInt32(32))
        data.append(contentsOf: [0x70, 0x72, 0x66, 0x74]) // "prft"
        data.append(1) // version
        data.append(contentsOf: [0x00, 0x00, 0x18]) // flags = 24
        data.append(bigEndian: referenceTrackID)
        data.append(bigEndian: ntpTimestamp)
        data.append(bigEndian: mediaTime)
        return data
    }

    /// Convenience overload taking wall-clock date and media time.
    public static func prftBox(referenceTrackID: UInt32, startDate: Date, mediaTime: UInt64) -> Data {
        prftBox(referenceTrackID: referenceTrackID, ntpTimestamp: ntpTimestamp(from: startDate), mediaTime: mediaTime)
    }

    // MARK: Box parsing

    /// Parses the top-level boxes of `data`. Parsing stops at the first malformed or truncated box.
    public static func parseBoxes(in data: Data) -> [HKSVISOBox] {
        parseBoxes(in: data, range: 0..<data.count)
    }

    /// Parses the child boxes of a container box (or any range of `data`).
    public static func childBoxes(of box: HKSVISOBox, in data: Data) -> [HKSVISOBox] {
        guard box.isContainer, box.payloadRange.upperBound <= data.count else { return [] }
        return parseBoxes(in: data, range: box.payloadRange)
    }

    /// Parses boxes within `range`; offsets in the result are relative to `data`.
    public static func parseBoxes(in data: Data, range: Range<Int>) -> [HKSVISOBox] {
        let bytes = [UInt8](data)
        var boxes: [HKSVISOBox] = []
        var index = range.lowerBound
        while index + 8 <= range.upperBound {
            let boxStart = index
            let size32 = (UInt32(bytes[index]) << 24) | (UInt32(bytes[index + 1]) << 16)
                | (UInt32(bytes[index + 2]) << 8) | UInt32(bytes[index + 3])
            let type = String(bytes: bytes[(index + 4)..<(index + 8)], encoding: .isoLatin1) ?? "????"
            var headerSize = 8
            var size = Int(size32)
            if size32 == 1 {
                guard index + 16 <= range.upperBound else { break }
                var large: UInt64 = 0
                for offset in 0..<8 {
                    large = (large << 8) | UInt64(bytes[index + 8 + offset])
                }
                headerSize = 16
                guard large <= UInt64(Int.max) else { break }
                size = Int(large)
            } else if size32 == 0 {
                size = range.upperBound - index
            }
            guard size >= headerSize, boxStart + size <= range.upperBound else { break }
            boxes.append(HKSVISOBox(type: type, offset: boxStart, size: size, headerSize: headerSize))
            index = boxStart + size
        }
        return boxes
    }

    /// True when the top-level boxes start with `ftyp` and contain `moov` (an HKSV initialization
    /// segment: `ftyp` + `moov`).
    public static func isInitializationSegment(_ data: Data) -> Bool {
        let types = parseBoxes(in: data).map(\.type)
        return types.first == "ftyp" && types.contains("moov")
    }

    /// True when the top-level boxes contain `moof` and `mdat` (an HKSV media fragment, which the
    /// guide specifies as `prft` + `moof` + `mdat`).
    public static func isMediaFragment(_ data: Data) -> Bool {
        let types = parseBoxes(in: data).map(\.type)
        return types.contains("moof") && types.contains("mdat")
    }

    /// True when the fragment carries the required leading `prft` box.
    public static func hasProducerReferenceTime(_ fragment: Data) -> Bool {
        parseBoxes(in: fragment).first?.type == "prft"
    }

    // MARK: Helpers

    private static func fourCC(_ type: String) -> [UInt8] {
        var bytes = Array(type.utf8.prefix(4))
        while bytes.count < 4 { bytes.append(0x20) }
        return bytes
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(bigEndian value: T) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }
}
