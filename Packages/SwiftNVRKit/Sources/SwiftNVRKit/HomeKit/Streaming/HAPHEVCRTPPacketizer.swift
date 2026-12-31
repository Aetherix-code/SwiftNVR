import Foundation

// MARK: - HEVC packetizer (RFC 7798)

/// Packetizes HEVC access units into RTP packets per RFC 7798 using single NAL unit
/// packets, Aggregation Packets (AP, type 48) and Fragmentation Units (FU, type 49).
///
/// Access units are arrays of NAL units *without* Annex B start codes, each with a
/// 2-byte NAL unit header. Consecutive small NAL units that fit in one packet are
/// aggregated into one AP — in particular consecutive parameter sets (VPS 32, SPS 33
/// and PPS 34), which HAP expects to be sent with the first access unit — and NAL
/// units that do not fit into a single packet are fragmented with FU. The marker bit
/// is set on the last packet of each access unit.
///
/// No Decoding Order Number (DON) fields are emitted: the packetizer assumes
/// `sprop-max-don-diff = 0`, so the AP header carries DON flag 0 and FU packets carry
/// no DONL. ``HEVCDepacketizer`` with its default `useDON = false` reassembles the
/// packets produced here.
///
/// The packetizer is a `Sendable` value type; each call to
/// ``packetize(nalUnits:timestamp:)`` advances the sequence number by the number of
/// packets produced (wrapping at 65535).
public struct HAPHEVCRTPPacketizer: Sendable {
    /// Default dynamic payload type for HEVC video (HAP).
    public static let defaultPayloadType: UInt8 = 99
    /// Default maximum RTP packet size in bytes, including the 12-byte RTP header.
    public static let defaultMaximumPacketSize = 1200
    /// RTP clock rate for HEVC video.
    public static let clockRate: UInt32 = 90_000

    /// RFC 7798 NAL unit type for Aggregation Packets.
    public static let nalTypeAP: UInt8 = 48
    /// RFC 7798 NAL unit type for Fragmentation Units.
    public static let nalTypeFU: UInt8 = 49

    public let payloadType: UInt8
    /// Maximum size of one emitted RTP packet in bytes (header + payload).
    public let maximumPacketSize: Int
    public let ssrc: UInt32
    private var sequenceNumber: UInt16

    /// - Parameters:
    ///   - ssrc: RTP synchronization source. Defaults to a random 32-bit value.
    ///   - payloadType: 7-bit RTP payload type, default 99.
    ///   - maximumPacketSize: Maximum RTP packet size in bytes, including the 12-byte RTP header.
    ///     Must be at least 16 and at most 65_507 (largest UDP payload over IPv4).
    ///   - initialSequenceNumber: First sequence number; random when nil.
    public init(
        ssrc: UInt32 = HAPRTPRandom.uint32(),
        payloadType: UInt8 = HAPHEVCRTPPacketizer.defaultPayloadType,
        maximumPacketSize: Int = HAPHEVCRTPPacketizer.defaultMaximumPacketSize,
        initialSequenceNumber: UInt16? = nil
    ) {
        precondition(payloadType <= 127, "RTP payload type must fit in 7 bits")
        precondition(maximumPacketSize >= 16 && maximumPacketSize <= 65_507, "RTP packet size must be in 16...65507")
        self.ssrc = ssrc
        self.payloadType = payloadType
        self.maximumPacketSize = maximumPacketSize
        self.sequenceNumber = initialSequenceNumber ?? HAPRTPRandom.sequenceNumber()
    }

    /// Sequence number that will be assigned to the next emitted packet.
    public var nextSequenceNumber: UInt16 { sequenceNumber }

    /// Packetizes one access unit.
    ///
    /// - Parameters:
    ///   - nalUnits: NAL units of one access unit in transmission order, each starting with
    ///     the 2-byte NAL unit header (no Annex B start codes). Empty NAL units and
    ///     malformed NAL units shorter than the 2-byte header are skipped, as are
    ///     packetization-layer types (47, 48 and 49) that are not raw NAL units.
    ///   - timestamp: 90 kHz RTP timestamp shared by all packets of the access unit.
    /// - Returns: RTP packets, or an empty array when there is nothing to send.
    public mutating func packetize(nalUnits: [Data], timestamp: UInt32) -> [Data] {
        let nals: [[UInt8]] = nalUnits.compactMap { bytes in
            guard bytes.count >= 2 else { return nil }
            let type = Int((bytes[bytes.startIndex] >> 1) & 0x3F)
            // 47 (packetization configuration), 48 (AP) and 49 (FU) are not raw NAL
            // units; every other 6-bit type is carried by a single packet or an FU.
            guard type != 47, type != Self.nalTypeAP, type != Self.nalTypeFU else { return nil }
            return [UInt8](bytes)
        }
        guard !nals.isEmpty else { return [] }

        let maxPayload = maximumPacketSize - HAPRTPHeader.length
        var payloads: [[UInt8]] = []
        var pending: [[UInt8]] = []
        var pendingSize = 2 // AP payload header

        func flushPending() {
            guard !pending.isEmpty else { return }
            if pending.count == 1 {
                // A lone NAL unit is always sent as a single NAL unit packet, never as an AP.
                payloads.append(pending[0])
            } else {
                // RFC 7798 section 4.3: AP payload header is 2 bytes. The first byte
                // carries type 48 with forbidden bit and LayerId clear (0x60); the
                // second byte carries the DON flag, clear here because
                // sprop-max-don-diff = 0 (no DONL/DOND follow). Each aggregation
                // unit is then a 16-bit big-endian length followed by the NAL unit.
                var ap: [UInt8] = [UInt8(Self.nalTypeAP << 1), 0x00]
                ap.reserveCapacity(pendingSize)
                for nal in pending {
                    ap.append(UInt8((nal.count >> 8) & 0xFF))
                    ap.append(UInt8(nal.count & 0xFF))
                    ap.append(contentsOf: nal)
                }
                payloads.append(ap)
            }
            pending.removeAll(keepingCapacity: true)
            pendingSize = 2
        }

        for nal in nals {
            let fitsSinglePacket = HAPRTPHeader.length + nal.count <= maximumPacketSize
            if !fitsSinglePacket {
                // FU: flush whatever is pending, then fragment.
                flushPending()
                fragment(nal, maxFragmentPayload: maxPayload - 3, into: &payloads)
                continue
            }

            let apCost = 2 + nal.count
            if pendingSize + apCost <= maxPayload {
                pending.append(nal)
                pendingSize += apCost
            } else {
                flushPending()
                if 2 + apCost <= maxPayload {
                    pending.append(nal)
                    pendingSize = 2 + apCost
                } else {
                    // The AP overhead would push it over the MTU, but the NAL unit
                    // still fits on its own as a single NAL unit packet.
                    payloads.append(nal)
                }
            }
        }
        flushPending()

        guard !payloads.isEmpty else { return [] }
        var packets: [Data] = []
        packets.reserveCapacity(payloads.count)
        for (index, payload) in payloads.enumerated() {
            let header = HAPRTPHeader(
                marker: index == payloads.count - 1,
                payloadType: payloadType,
                sequenceNumber: sequenceNumber,
                timestamp: timestamp,
                ssrc: ssrc
            )
            sequenceNumber &+= 1
            packets.append(header.encoded(payload: payload))
        }
        return packets
    }

    /// Emits one NAL unit as a series of FU packets (RFC 7798 section 4.4).
    ///
    /// Each FU payload is 3 bytes of FU header followed by a slice of the NAL unit
    /// payload (the bytes after its 2-byte header): the FU indicator (type 49,
    /// preserving the forbidden bit and LayerId bit of the original header), the
    /// original header's second byte, and the FU header (start/end bits and the
    /// original NAL unit type). No DONL is emitted (`sprop-max-don-diff = 0`).
    private func fragment(_ nal: [UInt8], maxFragmentPayload: Int, into payloads: inout [[UInt8]]) {
        guard maxFragmentPayload > 0, nal.count > 2 else { return }
        let indicator = (nal[0] & 0x81) | (Self.nalTypeFU << 1)
        let second = nal[1]
        let fuType = UInt8((nal[0] >> 1) & 0x3F)
        var offset = 2
        var isFirst = true
        while offset < nal.count {
            let remaining = nal.count - offset
            let chunk = min(remaining, maxFragmentPayload)
            let isLast = offset + chunk == nal.count
            var fuHeader = fuType
            if isFirst { fuHeader |= 0x80 } // S bit
            if isLast { fuHeader |= 0x40 } // E bit
            var payload: [UInt8] = [indicator, second, fuHeader]
            payload.append(contentsOf: nal[offset..<(offset + chunk)])
            payloads.append(payload)
            offset += chunk
            isFirst = false
        }
    }
}
