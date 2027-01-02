import Foundation

public struct RTPHeader: Sendable, Hashable {
    public var marker: Bool
    public var payloadType: UInt8
    public var sequenceNumber: UInt16
    public var timestamp: UInt32
    public var ssrc: UInt32
    public var payload: Data
}

enum RTPParser {
    /// Parses an RTP v2 packet (RFC 3550) into header fields and payload. Reads the header
    /// directly from the packet's bytes and returns the payload as a copy-on-write view into
    /// the packet, so no whole-packet byte array is materialized on the per-packet path.
    static func parse(_ packet: Data) -> RTPHeader? {
        guard packet.count >= 12 else { return nil }
        return packet.withUnsafeBytes { raw -> RTPHeader? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            func byte(_ index: Int) -> UInt8 { base[index] }

            let byte0 = byte(0)
            let byte1 = byte(1)
            guard (byte0 >> 6) == 2 else { return nil }

            let hasPadding = (byte0 & 0x20) != 0
            let hasExtension = (byte0 & 0x10) != 0
            let csrcCount = Int(byte0 & 0x0F)
            let marker = (byte1 & 0x80) != 0
            let payloadType = byte1 & 0x7F
            let sequenceNumber = UInt16(byte(2)) << 8 | UInt16(byte(3))
            let timestamp = UInt32(byte(4)) << 24 | UInt32(byte(5)) << 16 | UInt32(byte(6)) << 8 | UInt32(byte(7))
            let ssrc = UInt32(byte(8)) << 24 | UInt32(byte(9)) << 16 | UInt32(byte(10)) << 8 | UInt32(byte(11))

            var offset = 12 + csrcCount * 4
            if hasExtension {
                guard packet.count >= offset + 4 else { return nil }
                let extensionWords = Int(byte(offset + 2)) << 8 | Int(byte(offset + 3))
                offset += 4 + extensionWords * 4
            }
            guard offset <= packet.count else { return nil }

            var end = packet.count
            if hasPadding, let pad = packet.last, Int(pad) > 0, end - Int(pad) >= offset {
                end -= Int(pad)
            }

            return RTPHeader(
                marker: marker,
                payloadType: payloadType,
                sequenceNumber: sequenceNumber,
                timestamp: timestamp,
                ssrc: ssrc,
                payload: packet[offset..<end]
            )
        }
    }
}

/// Reassembles H.264 NAL units from RTP packets (RFC 6184: single NAL, STAP-A, FU-A).
public struct H264Depacketizer: Sendable {
    public struct Result: Sendable {
        /// NAL units completed by this packet.
        public let nalUnits: [Data]
        /// True when the RTP marker bit was set — the end of an access unit.
        public let endOfAccessUnit: Bool
        public let timestamp: UInt32
    }

    private var fragment: Data?
    private var fragmentTimestamp: UInt32?

    public init() {}

    public mutating func push(_ packet: Data) -> Result? {
        guard let rtp = RTPParser.parse(packet) else { return nil }
        // Keep the payload as a slice into the packet (no per-packet copy); use explicit
        // indices because the slice may not start at zero.
        let payload = rtp.payload
        let base = payload.startIndex
        let end = payload.endIndex
        guard base < end else { return nil }
        let first = payload[base]

        let nalType = first & 0x1F
        var output: [Data] = []

        switch nalType {
        case 1...23:
            output.append(payload)

        case 24: // STAP-A: aggregation packet
            var offset = base + 1
            while offset + 2 <= end {
                let size = Int(payload[offset]) << 8 | Int(payload[offset + 1])
                offset += 2
                guard size > 0, offset + size <= end else { break }
                output.append(payload[offset..<(offset + size)])
                offset += size
            }

        case 28: // FU-A: fragmentation unit
            guard end - base >= 2 else { break }
            let indicator = payload[base]
            let header = payload[base + 1]
            let isStart = (header & 0x80) != 0
            let isEnd = (header & 0x40) != 0
            let reconstructedHeader = (indicator & 0xE0) | (header & 0x1F)

            if isStart {
                var data = Data([reconstructedHeader])
                data.append(contentsOf: payload[(base + 2)...])
                if isEnd {
                    output.append(data)
                    fragment = nil
                    fragmentTimestamp = nil
                } else {
                    fragment = data
                    fragmentTimestamp = rtp.timestamp
                }
            } else if var current = fragment {
                // Take ownership of the accumulated fragment before mutating it. Appending while
                // `fragment` still holds a second reference triggers copy-on-write and copies the
                // whole partial NAL for every RTP packet, which is O(n²) for large keyframes.
                fragment = nil
                if fragmentTimestamp != rtp.timestamp {
                    fragmentTimestamp = nil
                    break
                }
                current.append(contentsOf: payload[(base + 2)...])
                if isEnd {
                    output.append(current)
                    fragmentTimestamp = nil
                } else {
                    fragment = current
                }
            }

        default:
            // STAP-B / MTAP / FU-B are not used by mainstream IP cameras.
            break
        }

        return Result(
            nalUnits: output.flatMap(Self.splitAtStartCodes),
            endOfAccessUnit: rtp.marker,
            timestamp: rtp.timestamp
        )
    }

    private static let startCode = Data([0, 0, 1])

    /// Splits a unit at Annex B start codes.
    ///
    /// Cameras behind a eufy HomeBase send a whole keyframe as one unit: SPS, start code, PPS,
    /// start code, IDR. A valid NAL unit never contains a start code, so every other unit is
    /// returned as it is, without a copy.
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
