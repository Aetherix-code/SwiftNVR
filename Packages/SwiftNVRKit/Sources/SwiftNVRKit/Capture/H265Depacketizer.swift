import Foundation

/// Reassembles H.265 (HEVC) NAL units from RTP packets (RFC 7798: single NAL, AP, FU).
///
/// Assumes non-interleaved streams (`sprop-max-don-diff == 0`). Rejects malformed packets
/// atomically, bounds fragment accumulation, and mutates the fragment buffer in place to avoid
/// quadratic copy-on-write allocations.
public struct H265Depacketizer: Sendable {
    public struct Result: Sendable {
        /// NAL units completed by this packet (including their 2-byte HEVC NAL unit headers).
        public let nalUnits: [Data]
        /// True when the RTP marker bit was set — the end of an access unit.
        public let endOfAccessUnit: Bool
        public let timestamp: UInt32
        public let sequenceNumber: UInt16
        /// True when packet loss discarded an in-progress fragment before this result.
        public let hadDiscontinuity: Bool
    }

    public static let maxFragmentBytes = 8 * 1024 * 1024

    private var fragment: Data?
    private var fragmentTimestamp: UInt32?
    private var expectedNextSequence: UInt16?
    private var expectedAccessUnitNextSequence: UInt16?
    private var expectedAccessUnitTimestamp: UInt32?
    private var pendingDiscontinuity = false
    private var expectedPayloadType: UInt8?

    public init(payloadType: UInt8? = nil) {
        self.expectedPayloadType = payloadType
    }

    public mutating func push(_ packet: Data) -> Result? {
        guard let rtp = RTPParser.parse(packet) else { return nil }
        if let expectedPayloadType, rtp.payloadType != expectedPayloadType { return nil }

        // Track continuity across every RTP packet (including intermediate FU fragments) so
        // callers only see real packet loss rather than sequence skips caused by suppressed
        // intermediate packets.
        if let expectedSeq = expectedAccessUnitNextSequence, rtp.sequenceNumber != expectedSeq {
            clearFragment()
            pendingDiscontinuity = true
        } else if let expectedTS = expectedAccessUnitTimestamp, rtp.timestamp != expectedTS {
            clearFragment()
            pendingDiscontinuity = true
        }
        expectedAccessUnitNextSequence = rtp.sequenceNumber &+ 1
        expectedAccessUnitTimestamp = rtp.marker ? nil : rtp.timestamp
        if rtp.marker {
            expectedAccessUnitNextSequence = nil
        }

        // Rebase the payload view to a zero-based Data (copy-on-write: shares storage
        // until mutated) so the relative indexing below stays valid.
        let payload = Data(rtp.payload)
        guard payload.count >= 2 else {
            clearFragment()
            pendingDiscontinuity = true
            return nil
        }

        let nalType = (payload[0] >> 1) & 0x3F
        var output: [Data] = []
        var discontinuity = pendingDiscontinuity

        switch nalType {
        case 0...47: // Single NAL unit packet
            if fragment != nil {
                clearFragment()
                discontinuity = true
            }
            output.append(payload)

        case 48: // AP: aggregation packet (RFC 7798 §4.4.2)
            if fragment != nil {
                clearFragment()
                discontinuity = true
            }
            guard let parsed = Self.parseAP(payload) else {
                pendingDiscontinuity = true
                return nil
            }
            output = parsed

        case 49: // FU: fragmentation unit (RFC 7798 §4.4.3)
            guard payload.count >= 4 else {
                clearFragment()
                pendingDiscontinuity = true
                return nil
            }
            let header0 = payload[0]
            let header1 = payload[1]
            let fuHeader = payload[2]
            let isStart = (fuHeader & 0x80) != 0
            let isEnd = (fuHeader & 0x40) != 0
            let fuType = fuHeader & 0x3F
            guard fuType <= 47 else {
                clearFragment()
                pendingDiscontinuity = true
                return nil
            }
            let reconstructed0 = (header0 & 0x81) | ((fuType & 0x3F) << 1)

            if isStart {
                if fragment != nil { discontinuity = true }
                clearFragment()
                var data = Data()
                data.reserveCapacity(payload.count - 1)
                data.append(reconstructed0)
                data.append(header1)
                data.append(contentsOf: payload[3...])
                if isEnd {
                    output.append(data)
                } else if data.count <= Self.maxFragmentBytes {
                    fragment = data
                    fragmentTimestamp = rtp.timestamp
                    expectedNextSequence = rtp.sequenceNumber &+ 1
                } else {
                    discontinuity = true
                }
            } else if fragment != nil {
                guard fragmentTimestamp == rtp.timestamp,
                      expectedNextSequence == rtp.sequenceNumber else {
                    clearFragment()
                    pendingDiscontinuity = true
                    return nil
                }
                let additional = payload.count - 3
                let currentCount = fragment?.count ?? 0
                guard currentCount + additional <= Self.maxFragmentBytes else {
                    clearFragment()
                    pendingDiscontinuity = true
                    return nil
                }
                fragment?.append(contentsOf: payload[3...])
                if isEnd {
                    if let completed = fragment {
                        output.append(completed)
                    }
                    clearFragment()
                } else {
                    expectedNextSequence = rtp.sequenceNumber &+ 1
                }
            } else {
                pendingDiscontinuity = true
                return nil
            }

        default: // PACI (50) and reserved/unknown payload types
            if fragment != nil {
                clearFragment()
                discontinuity = true
            }
            return nil
        }

        if output.isEmpty && !rtp.marker {
            pendingDiscontinuity = discontinuity
            return nil
        }
        pendingDiscontinuity = false
        return Result(
            nalUnits: output,
            endOfAccessUnit: rtp.marker,
            timestamp: rtp.timestamp,
            sequenceNumber: rtp.sequenceNumber,
            hadDiscontinuity: discontinuity
        )
    }

    private static func parseAP(_ payload: Data) -> [Data]? {
        var offset = 2
        var units: [Data] = []
        guard payload.count > offset else { return nil }
        while offset < payload.count {
            guard offset + 2 <= payload.count else { return nil }
            let size = Int(payload[offset]) << 8 | Int(payload[offset + 1])
            offset += 2
            guard size >= 2, offset + size <= payload.count else { return nil }
            units.append(Data(payload[offset..<(offset + size)]))
            offset += size
        }
        return units.isEmpty ? nil : units
    }

    private mutating func clearFragment() {
        fragment = nil
        fragmentTimestamp = nil
        expectedNextSequence = nil
    }
}
