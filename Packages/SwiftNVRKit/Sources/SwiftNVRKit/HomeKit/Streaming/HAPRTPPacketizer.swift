import Foundation

// MARK: - Random RTP values

/// Cryptographically random values for RTP header fields (RFC 3550 recommends random initial
/// sequence numbers, timestamps and SSRCs).
public enum HAPRTPRandom {
    public static func uint32() -> UInt32 {
        let bytes = [UInt8](HAPCrypto.randomBytes(4))
        return UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16 | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
    }

    public static func sequenceNumber() -> UInt16 {
        UInt16(truncatingIfNeeded: uint32())
    }
}

// MARK: - RTP header

/// A minimal RFC 3550 RTP header (version 2, 12 bytes, no CSRC list, extension or padding).
///
/// This is the exact header shape ``HAPH264RTPPacketizer`` and ``HAPOpusRTPPacketizer`` emit
/// and that ``HAPSRTPContext`` protects.
public struct HAPRTPHeader: Sendable, Hashable {
    public static let length = 12

    public var marker: Bool
    public var payloadType: UInt8
    public var sequenceNumber: UInt16
    public var timestamp: UInt32
    public var ssrc: UInt32

    public init(marker: Bool = false, payloadType: UInt8, sequenceNumber: UInt16, timestamp: UInt32, ssrc: UInt32) {
        self.marker = marker
        self.payloadType = payloadType
        self.sequenceNumber = sequenceNumber
        self.timestamp = timestamp
        self.ssrc = ssrc
    }

    /// Parses the 12-byte header at the start of an RTP packet. Returns nil when the packet is
    /// shorter than a header or is not RTP version 2.
    public init?(packet: Data) {
        let bytes = [UInt8](packet.prefix(Self.length))
        guard bytes.count == Self.length, (bytes[0] >> 6) == 2 else { return nil }
        self.marker = (bytes[1] & 0x80) != 0
        self.payloadType = bytes[1] & 0x7F
        self.sequenceNumber = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        self.timestamp = UInt32(bytes[4]) << 24 | UInt32(bytes[5]) << 16 | UInt32(bytes[6]) << 8 | UInt32(bytes[7])
        self.ssrc = UInt32(bytes[8]) << 24 | UInt32(bytes[9]) << 16 | UInt32(bytes[10]) << 8 | UInt32(bytes[11])
    }

    /// Encodes the header, optionally followed by `payload`, into a complete RTP packet.
    public func encoded(payload: [UInt8] = []) -> Data {
        var packet = [UInt8]()
        packet.reserveCapacity(Self.length + payload.count)
        packet.append(0x80) // V=2, P=0, X=0, CC=0
        packet.append((marker ? 0x80 : 0) | (payloadType & 0x7F))
        packet.append(UInt8((sequenceNumber >> 8) & 0xFF))
        packet.append(UInt8(sequenceNumber & 0xFF))
        packet.append(UInt8((timestamp >> 24) & 0xFF))
        packet.append(UInt8((timestamp >> 16) & 0xFF))
        packet.append(UInt8((timestamp >> 8) & 0xFF))
        packet.append(UInt8(timestamp & 0xFF))
        packet.append(UInt8((ssrc >> 24) & 0xFF))
        packet.append(UInt8((ssrc >> 16) & 0xFF))
        packet.append(UInt8((ssrc >> 8) & 0xFF))
        packet.append(UInt8(ssrc & 0xFF))
        packet.append(contentsOf: payload)
        return Data(packet)
    }
}

// MARK: - H.264 packetizer (RFC 6184)

/// Packetizes H.264 access units into RTP packets per RFC 6184 using single NAL unit packets,
/// STAP-A aggregation packets and FU-A fragmentation units.
///
/// Access units are arrays of NAL units *without* Annex B start codes. Consecutive small NAL
/// units (for example SPS + PPS, which HAP requires to be sent using STAP-A) are aggregated into
/// one STAP-A packet while they fit; NAL units that do not fit into a single packet are
/// fragmented with FU-A. The marker bit is set on the last packet of each access unit.
///
/// The packetizer is a `Sendable` value type; each call to ``packetize(nalUnits:timestamp:marker:)``
/// advances the sequence number by the number of packets produced (wrapping at 65535).
public struct HAPH264RTPPacketizer: Sendable {
    /// Default dynamic payload type for H.264 video (HAP).
    public static let defaultPayloadType: UInt8 = 99
    /// Default maximum RTP packet size in bytes, including the 12-byte RTP header.
    public static let defaultMaximumPacketSize = 1200
    /// HAP spec default video MTU over IPv4 (1378 bytes including IP/ UDP/RTP overhead budget).
    public static let hapIPv4DefaultMTU = 1378
    /// HAP spec default video MTU over IPv6.
    public static let hapIPv6DefaultMTU = 1228
    /// RTP clock rate for H.264 video.
    public static let clockRate: UInt32 = 90_000

    /// RFC 6184 NAL unit type for STAP-A.
    public static let nalTypeSTAPA: UInt8 = 24
    /// RFC 6184 NAL unit type for FU-A.
    public static let nalTypeFUA: UInt8 = 28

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
        payloadType: UInt8 = HAPH264RTPPacketizer.defaultPayloadType,
        maximumPacketSize: Int = HAPH264RTPPacketizer.defaultMaximumPacketSize,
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
    ///   - nalUnits: NAL units of one access unit in transmission order, each starting with the
    ///     NAL unit header byte (no Annex B start codes). Empty NAL units are ignored; NAL units
    ///     whose type is not a single NAL unit type (1...23), e.g. already fragmented input, are
    ///     skipped.
    ///   - timestamp: 90 kHz RTP timestamp shared by all packets of the access unit.
    ///   - marker: Sets the marker bit on the last packet of the access unit (default true).
    /// - Returns: RTP packets, or an empty array when there is nothing to send.
    public mutating func packetize(nalUnits: [Data], timestamp: UInt32, marker: Bool = true) -> [Data] {
        let nals = nalUnits.compactMap { $0.isEmpty ? nil : [UInt8]($0) }
        guard !nals.isEmpty else { return [] }

        let maxPayload = maximumPacketSize - HAPRTPHeader.length
        var payloads: [[UInt8]] = []
        var pending: [[UInt8]] = []
        var pendingSize = 1 // STAP-A payload header

        func flushPending() {
            guard !pending.isEmpty else { return }
            if pending.count == 1 {
                // A lone NAL unit is always sent as a single NAL unit packet, never as a STAP-A.
                payloads.append(pending[0])
            } else {
                // RFC 6184 section 5.7.1: the STAP-A NRI field is the highest NRI of the
                // aggregated NAL units (forbidden_zero_bit = 0, type = 24).
                let nri = pending.reduce(UInt8(0)) { max($0, $1[0] & 0x60) }
                var stap: [UInt8] = [nri | Self.nalTypeSTAPA]
                stap.reserveCapacity(pendingSize)
                for nal in pending {
                    stap.append(UInt8((nal.count >> 8) & 0xFF))
                    stap.append(UInt8(nal.count & 0xFF))
                    stap.append(contentsOf: nal)
                }
                payloads.append(stap)
            }
            pending.removeAll(keepingCapacity: true)
            pendingSize = 1
        }

        for nal in nals {
            let header = nal[0]
            let nalType = header & 0x1F
            let isSingleNALType = (1...23).contains(nalType)
            guard isSingleNALType else { continue }

            let fitsSinglePacket = HAPRTPHeader.length + nal.count <= maximumPacketSize
            if !fitsSinglePacket {
                // FU-A: flush whatever is pending, then fragment.
                flushPending()
                fragment(nal, maxFragmentPayload: maxPayload - 2, into: &payloads)
                continue
            }

            let stapCost = 2 + nal.count
            if pendingSize + stapCost <= maxPayload {
                pending.append(nal)
                pendingSize += stapCost
            } else {
                flushPending()
                if 1 + stapCost <= maxPayload {
                    pending.append(nal)
                    pendingSize += stapCost
                } else {
                    // The 3-byte STAP-A overhead would push it over the MTU, but the NAL unit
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
                marker: marker && index == payloads.count - 1,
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

    /// Emits one NAL unit as a series of FU-A packets (RFC 6184 section 5.8).
    private func fragment(_ nal: [UInt8], maxFragmentPayload: Int, into payloads: inout [[UInt8]]) {
        let header = nal[0]
        let indicator = (header & 0xE0) | Self.nalTypeFUA
        let nalType = header & 0x1F
        var offset = 1
        var isFirst = true
        while offset < nal.count {
            let remaining = nal.count - offset
            let chunk = min(remaining, maxFragmentPayload)
            let isLast = offset + chunk == nal.count
            var payload: [UInt8] = [indicator]
            var fuHeader = nalType
            if isFirst { fuHeader |= 0x80 } // S bit
            if isLast { fuHeader |= 0x40 } // E bit
            payload.append(fuHeader)
            payload.append(contentsOf: nal[offset..<(offset + chunk)])
            payloads.append(payload)
            offset += chunk
            isFirst = false
        }
    }
}

// MARK: - Opus duration (RFC 6716)

/// Reads the packet duration from the Opus table-of-contents byte so RTP timestamps advance by
/// the real frame duration.
public enum HAPOpusPacketDuration {
    /// Opus RTP clock rate in Hz (RFC 7587); always 48 kHz regardless of the encoded sample rate.
    public static let rtpClockRate: UInt32 = 48_000

    /// Duration of an Opus packet in samples at 48 kHz, including all frames it contains.
    ///
    /// Returns nil for an empty packet or a malformed code-3 frame count.
    public static func sampleCount(forOpusPacket packet: Data) -> Int? {
        let bytes = [UInt8](packet)
        guard let toc = bytes.first else { return nil }
        let config = toc >> 3
        let code = toc & 0x03

        // RFC 6716 section 3.1, Table 2: frame duration by TOC configuration number.
        let frameSamples: Int
        switch config {
        case 0...11:
            // SILK-only NB/MB/WB: 10, 20, 40, 60 ms.
            frameSamples = [480, 960, 1920, 2880][Int(config % 4)]
        case 12...15:
            // Hybrid SWB/FB: 10, 20 ms.
            frameSamples = [480, 960][Int(config % 2)]
        default:
            // CELT-only NB/WB/SWB/FB: 2.5, 5, 10, 20 ms.
            frameSamples = [120, 240, 480, 960][Int(config % 4)]
        }

        // RFC 6716 section 3.2: code 0 = 1 frame, code 1 = 2 equal frames, code 2 = 2 frames,
        // code 3 = M frames with M stored in the low six bits of the second byte.
        switch code {
        case 0:
            return frameSamples
        case 1, 2:
            return frameSamples * 2
        default:
            guard bytes.count >= 2 else { return nil }
            let frameCount = Int(bytes[1] & 0x3F)
            guard frameCount >= 1 else { return nil }
            return frameSamples * frameCount
        }
    }

    /// Duration of an Opus packet in milliseconds (rounded down for 2.5 ms frames).
    public static func milliseconds(forOpusPacket packet: Data) -> Int? {
        sampleCount(forOpusPacket: packet).map { $0 / 48 }
    }
}

// MARK: - Opus packetizer (RFC 7587)

/// Packetizes Opus frames into RTP packets (one Opus packet per RTP packet).
///
/// RFC 7587 defines the Opus RTP clock as 48 kHz, but Apple's HAP legacy streaming specification
/// timestamps Opus audio on the controller-requested sample rate clock (for example 16 kHz or
/// 24 kHz). ``clockRate`` selects that clock; it defaults to 48 kHz for RFC 7587 use and is set
/// to the negotiated audio sample rate by ``HAPLegacyStreamer``. When
/// ``packetize(_:marker:)`` is used without an explicit timestamp, the timestamp advances by the
/// duration encoded in the Opus TOC byte converted to ``clockRate`` (falling back to
/// ``defaultFrameDurationMs`` when the packet is too short to tell).
public struct HAPOpusRTPPacketizer: Sendable {
    /// Default dynamic payload type for Opus audio in HAP.
    public static let defaultPayloadType: UInt8 = 110
    /// Default Opus packet time in milliseconds.
    public static let defaultFrameDurationMs: UInt32 = 20

    public let payloadType: UInt8
    public let ssrc: UInt32
    /// Frame duration assumed when the Opus TOC byte does not reveal the duration.
    public let defaultFrameDurationMs: UInt32
    /// RTP timestamp clock in Hz (48 kHz per RFC 7587; the HAP-negotiated audio sample rate for
    /// HomeKit legacy streaming).
    public let clockRate: UInt32

    private var sequenceNumber: UInt16
    private var timestamp: UInt32

    /// - Parameters:
    ///   - ssrc: RTP synchronization source. Defaults to a random 32-bit value.
    ///   - payloadType: 7-bit RTP payload type, default 110.
    ///   - initialSequenceNumber: First sequence number; random when nil.
    ///   - initialTimestamp: First RTP timestamp; random when nil.
    ///   - defaultFrameDurationMs: Fallback frame duration, default 20 ms.
    ///   - clockRate: RTP timestamp clock in Hz (48 kHz per RFC 7587; HAP legacy sessions use
    ///     the selected audio sample rate, 16 kHz or 24 kHz).
    public init(
        ssrc: UInt32 = HAPRTPRandom.uint32(),
        payloadType: UInt8 = HAPOpusRTPPacketizer.defaultPayloadType,
        initialSequenceNumber: UInt16? = nil,
        initialTimestamp: UInt32? = nil,
        defaultFrameDurationMs: UInt32 = HAPOpusRTPPacketizer.defaultFrameDurationMs,
        clockRate: UInt32 = HAPOpusPacketDuration.rtpClockRate
    ) {
        precondition(payloadType <= 127, "RTP payload type must fit in 7 bits")
        precondition(defaultFrameDurationMs > 0 && defaultFrameDurationMs <= 120, "Opus frame duration must be 1...120 ms")
        precondition(clockRate > 0, "RTP clock rate must be positive")
        self.ssrc = ssrc
        self.payloadType = payloadType
        self.defaultFrameDurationMs = defaultFrameDurationMs
        self.clockRate = clockRate
        self.sequenceNumber = initialSequenceNumber ?? HAPRTPRandom.sequenceNumber()
        self.timestamp = initialTimestamp ?? HAPRTPRandom.uint32()
    }

    /// Sequence number that will be assigned to the next packet.
    public var nextSequenceNumber: UInt16 { sequenceNumber }
    /// RTP timestamp that will be assigned to the next packet passed to ``packetize(_:marker:)``.
    public var nextTimestamp: UInt32 { timestamp }

    /// Packetizes one Opus packet using and advancing the internal ``clockRate`` clock.
    ///
    /// - Parameters:
    ///   - opusFrame: One Opus packet (TOC byte followed by frame data). Must not be empty.
    ///   - marker: RTP marker bit. RFC 7587 sets it on the first packet of a talkspurt; the
    ///     streamer sets it once on the first audio packet and leaves it clear afterwards.
    @discardableResult
    public mutating func packetize(_ opusFrame: Data, marker: Bool = false) -> Data {
        precondition(!opusFrame.isEmpty, "Opus frame must not be empty")
        let packet = packetize(opusFrame, timestamp: timestamp, marker: marker)
        let samples48k = HAPOpusPacketDuration.sampleCount(forOpusPacket: opusFrame)
            ?? Int(defaultFrameDurationMs * HAPOpusPacketDuration.rtpClockRate / 1000)
        let ticks = (samples48k * Int(clockRate)) / Int(HAPOpusPacketDuration.rtpClockRate)
        timestamp &+= UInt32(ticks)
        return packet
    }

    /// Packetizes one Opus packet at an explicit RTP timestamp without touching the internal
    /// clock.
    @discardableResult
    public mutating func packetize(_ opusFrame: Data, timestamp: UInt32, marker: Bool = false) -> Data {
        precondition(!opusFrame.isEmpty, "Opus frame must not be empty")
        let header = HAPRTPHeader(
            marker: marker,
            payloadType: payloadType,
            sequenceNumber: sequenceNumber,
            timestamp: timestamp,
            ssrc: ssrc
        )
        sequenceNumber &+= 1
        return header.encoded(payload: [UInt8](opusFrame))
    }
}
