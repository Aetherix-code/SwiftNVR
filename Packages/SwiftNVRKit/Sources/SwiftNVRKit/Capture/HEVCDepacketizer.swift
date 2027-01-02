import Foundation

/// Reassembles HEVC NAL units from RTP packets (RFC 7798: single NAL unit,
/// Aggregation Packet (AP, type 48) and Fragmentation Unit (FU, type 49)).
/// Mirrors `H264Depacketizer` in shape: one `push` per RTP packet returns the NAL
/// units completed by that packet, the access-unit marker flag and the RTP timestamp.
public struct HEVCDepacketizer: Sendable {
    public struct Result: Sendable {
        /// NAL units completed by this packet (raw, 2-byte header included).
        public let nalUnits: [Data]
        /// True when the RTP marker bit was set — the end of an access unit.
        public let endOfAccessUnit: Bool
        public let timestamp: UInt32

        /// True when any completed NAL unit is an IDR (types 19/20).
        public var isKeyframe: Bool {
            nalUnits.contains { HEVCDepacketizer.isKeyframeType(HEVCDepacketizer.nalType(of: $0)) }
        }

        /// True when any completed NAL unit is a VPS (32), SPS (33) or PPS (34).
        public var containsParameterSets: Bool {
            nalUnits.contains { HEVCDepacketizer.isParameterSetType(HEVCDepacketizer.nalType(of: $0)) }
        }

        /// Alias for `containsParameterSets`.
        public var hasParameterSets: Bool { containsParameterSets }

        /// True when any completed NAL unit is a coded-picture (VCL) NAL unit.
        public var hasPicture: Bool {
            nalUnits.contains { HEVCDepacketizer.isCodedPictureType(HEVCDepacketizer.nalType(of: $0)) }
        }

        /// True when the packet completes at least one NAL unit and every completed
        /// NAL unit is a parameter set.
        public var isParameterSetOnly: Bool {
            !nalUnits.isEmpty && nalUnits.allSatisfy { HEVCDepacketizer.isParameterSetType(HEVCDepacketizer.nalType(of: $0)) }
        }
    }

    /// 6-bit NAL unit type of a raw NAL unit, or `nil` for empty input.
    public static func nalType(of nal: Data) -> Int? {
        guard let first = nal.first else { return nil }
        return Int((first >> 1) & 0x3F)
    }

    public static func isParameterSetType(_ type: Int?) -> Bool {
        guard let type else { return false }
        return type == 32 || type == 33 || type == 34
    }

    public static func isKeyframeType(_ type: Int?) -> Bool {
        guard let type else { return false }
        return type == 19 || type == 20
    }

    public static func isCodedPictureType(_ type: Int?) -> Bool {
        guard let type else { return false }
        return (0...23).contains(type)
    }

    public static func isParameterSet(_ nal: Data) -> Bool { isParameterSetType(nalType(of: nal)) }
    public static func isKeyframe(_ nal: Data) -> Bool { isKeyframeType(nalType(of: nal)) }

    /// Whether any NAL unit in `nalUnits` is an IDR (19/20).
    public static func isKeyframe(_ nalUnits: [Data]) -> Bool {
        nalUnits.contains { isKeyframe($0) }
    }

    /// Whether any NAL unit in `nalUnits` is a VPS/SPS/PPS.
    public static func containsParameterSets(_ nalUnits: [Data]) -> Bool {
        nalUnits.contains { isParameterSet($0) }
    }

    /// Whether any NAL unit in `nalUnits` is a coded picture (VCL).
    public static func hasPicture(_ nalUnits: [Data]) -> Bool {
        nalUnits.contains { isCodedPictureType(nalType(of: $0)) }
    }

    private var fragment: Data?
    private var fragmentTimestamp: UInt32?
    private let useDON: Bool

    public init() {
        self.useDON = false
    }

    /// - Parameter maxDONDiff: fmtp `sprop-max-don-diff` from the SDP. When greater
    ///   than zero, AP/FU/single packets carry DONL/DOND fields (RFC 7798 §4.6).
    public init(maxDONDiff: Int) {
        self.useDON = maxDONDiff > 0
    }

    public init(useDON: Bool) {
        self.useDON = useDON
    }

    public mutating func push(_ packet: Data) -> Result? {
        guard let rtp = RTPParser.parse(packet) else { return nil }
        let payload = rtp.payload
        let base = payload.startIndex
        let end = payload.endIndex
        guard base < end else { return nil }
        let firstByte: UInt8 = payload[base]
        guard let type = Self.nalType(of: Data([firstByte])) else { return nil }

        var output: [Data] = []

        switch type {
        case 0...46, 50...63:
            // Single NAL unit packet: the 2-byte payload header is the NAL unit
            // header, optionally followed by a DONL when sprop-max-don-diff > 0.
            let headerEnd = min(base + 2, end)
            var data = Data(payload[base..<headerEnd])
            let dataStart = useDON ? min(headerEnd + 2, end) : headerEnd
            if dataStart < end {
                data.append(payload[dataStart..<end])
            }
            output.append(data)

        case 48: // Aggregation Packet
            output = Self.parseAggregationPacket(payload, base: base, end: end, useDON: useDON)

        case 49: // Fragmentation Unit
            guard end - base >= 3 else { break }
            let indicator = payload[base]
            let fuHeader = payload[base + 2]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let fuType = Int(fuHeader & 0x3F)
            let fragmentStart = base + 3 + (useDON && isStart ? 2 : 0)
            guard fragmentStart < end else { break }

            // Reconstruct the 2-byte NAL header: preserve the forbidden bit and
            // the LayerId/TID byte from the FU payload header, replace the type
            // field with the FU type.
            let reconstructedFirst = UInt8((indicator & 0x81) | (UInt8(fuType) << 1))
            let second = payload[base + 1]

            if isStart {
                var data = Data([reconstructedFirst, second])
                data.append(payload[fragmentStart..<end])
                if isEnd {
                    output.append(data)
                    fragment = nil
                    fragmentTimestamp = nil
                } else {
                    fragment = data
                    fragmentTimestamp = rtp.timestamp
                }
            } else if var current = fragment {
                fragment = nil
                if fragmentTimestamp != rtp.timestamp {
                    fragmentTimestamp = nil
                    break
                }
                current.append(payload[fragmentStart..<end])
                if isEnd {
                    output.append(current)
                    fragmentTimestamp = nil
                } else {
                    fragment = current
                }
            }
            // Middle/end fragments with no start (lost packet) are dropped.

        default:
            // Type 47 (Packetization Configuration Information) and other reserved
            // types carry no NAL units.
            break
        }

        return Result(
            nalUnits: output.flatMap(Self.splitAtStartCodes),
            endOfAccessUnit: rtp.marker,
            timestamp: rtp.timestamp
        )
    }

    /// Parses an AP: a 2-byte payload header followed by aggregation units of
    /// [conditional DONL/DOND] + 16-bit length + NAL unit. Tries the DON form
    /// only when required, but falls back to it when the plain form does not
    /// consume the packet exactly, so packets from cameras that signal
    /// sprop-max-don-diff without the depacketizer knowing still reassemble.
    private static func parseAggregationPacket(_ payload: Data, base: Int, end: Int, useDON: Bool) -> [Data] {
        if useDON {
            return parseAggregationUnits(payload, base: base + 2, end: end, firstDONSize: 2, subsequentDONSize: 1) ?? []
        }
        if let units = parseAggregationUnits(payload, base: base + 2, end: end, firstDONSize: 0, subsequentDONSize: 0) {
            return units
        }
        return parseAggregationUnits(payload, base: base + 2, end: end, firstDONSize: 2, subsequentDONSize: 1) ?? []
    }

    /// Returns the units only when parsing consumes `payload` exactly to `end`;
    /// returns `nil` on any truncation or overrun so the caller can fall back.
    private static func parseAggregationUnits(
        _ payload: Data,
        base: Int,
        end: Int,
        firstDONSize: Int,
        subsequentDONSize: Int
    ) -> [Data]? {
        var offset = base
        var units: [Data] = []
        var isFirst = true
        while offset < end {
            let donSize = isFirst ? firstDONSize : subsequentDONSize
            guard offset + donSize + 2 <= end else { return nil }
            offset += donSize
            let size = Int(payload[offset]) << 8 | Int(payload[offset + 1])
            offset += 2
            guard size > 0, offset + size <= end else { return nil }
            units.append(payload[offset..<(offset + size)])
            offset += size
            isFirst = false
        }
        guard offset == end, !units.isEmpty else { return nil }
        return units
    }

    private static let startCode = Data([0, 0, 1])

    /// Splits a unit at Annex B start codes (some cameras pack SPS/SPS/PPS/IDR
    /// into one unit). A valid HEVC NAL unit never contains a start code.
    private static func splitAtStartCodes(_ unit: Data) -> [Data] {
        guard MP4NALUnits.containsStartCode(unit) else { return [unit] }
        return MP4NALUnits.splitAnnexB(startCode + unit)
    }

    /// Discards any partial fragment (e.g. after a dropped packet).
    public mutating func reset() {
        fragment = nil
        fragmentTimestamp = nil
    }
}
