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
    /// Parses an RTP v2 packet (RFC 3550) into header fields and payload.
    static func parse(_ packet: Data) -> RTPHeader? {
        let bytes = [UInt8](packet)
        guard bytes.count >= 12 else { return nil }
        let byte0 = bytes[0]
        let byte1 = bytes[1]
        guard (byte0 >> 6) == 2 else { return nil }

        let hasPadding = (byte0 & 0x20) != 0
        let hasExtension = (byte0 & 0x10) != 0
        let csrcCount = Int(byte0 & 0x0F)
        let marker = (byte1 & 0x80) != 0
        let payloadType = byte1 & 0x7F
        let sequenceNumber = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let timestamp = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        let ssrc = UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11])

        var offset = 12 + csrcCount * 4
        if hasExtension {
            guard bytes.count >= offset + 4 else { return nil }
            let extensionWords = Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
            offset += 4 + extensionWords * 4
        }
        guard offset <= bytes.count else { return nil }

        var end = bytes.count
        if hasPadding, let pad = bytes.last, Int(pad) > 0, end - Int(pad) >= offset {
            end -= Int(pad)
        }

        return RTPHeader(
            marker: marker,
            payloadType: payloadType,
            sequenceNumber: sequenceNumber,
            timestamp: timestamp,
            ssrc: ssrc,
            payload: Data(bytes[offset..<end])
        )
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
        let payload = [UInt8](rtp.payload)
        guard let first = payload.first else { return nil }

        let nalType = first & 0x1F
        var output: [Data] = []

        switch nalType {
        case 1...23:
            output.append(Data(payload))

        case 24: // STAP-A: aggregation packet
            var offset = 1
            while offset + 2 <= payload.count {
                let size = Int(payload[offset]) << 8 | Int(payload[offset + 1])
                offset += 2
                guard size > 0, offset + size <= payload.count else { break }
                output.append(Data(payload[offset..<(offset + size)]))
                offset += size
            }

        case 28: // FU-A: fragmentation unit
            guard payload.count >= 2 else { break }
            let indicator = payload[0]
            let header = payload[1]
            let isStart = (header & 0x80) != 0
            let isEnd = (header & 0x40) != 0
            let reconstructedHeader = (indicator & 0xE0) | (header & 0x1F)

            if isStart {
                var data = Data([reconstructedHeader])
                data.append(contentsOf: payload[2...])
                if isEnd {
                    output.append(data)
                    fragment = nil
                    fragmentTimestamp = nil
                } else {
                    fragment = data
                    fragmentTimestamp = rtp.timestamp
                }
            } else if var current = fragment {
                if fragmentTimestamp != rtp.timestamp {
                    fragment = nil
                    fragmentTimestamp = nil
                    break
                }
                current.append(contentsOf: payload[2...])
                if isEnd {
                    output.append(current)
                    fragment = nil
                    fragmentTimestamp = nil
                } else {
                    fragment = current
                }
            }

        default:
            // STAP-B / MTAP / FU-B are not used by mainstream IP cameras.
            break
        }

        return Result(nalUnits: output, endOfAccessUnit: rtp.marker, timestamp: rtp.timestamp)
    }

    /// Discards any partial fragment (e.g. after a dropped packet).
    public mutating func reset() {
        fragment = nil
        fragmentTimestamp = nil
    }
}
