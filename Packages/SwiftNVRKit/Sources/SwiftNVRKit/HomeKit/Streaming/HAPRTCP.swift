import Foundation

/// Sender Report fields for one RTP stream (RFC 3550 section 6.4.1).
public struct HAPRTCPSenderReport: Sendable, Equatable {
    public var ssrc: UInt32
    public var ntpSeconds: UInt32
    public var ntpFraction: UInt32
    public var rtpTimestamp: UInt32
    public var packetCount: UInt32
    public var octetCount: UInt32

    public init(
        ssrc: UInt32,
        ntpSeconds: UInt32,
        ntpFraction: UInt32,
        rtpTimestamp: UInt32,
        packetCount: UInt32,
        octetCount: UInt32
    ) {
        self.ssrc = ssrc
        self.ntpSeconds = ntpSeconds
        self.ntpFraction = ntpFraction
        self.rtpTimestamp = rtpTimestamp
        self.packetCount = packetCount
        self.octetCount = octetCount
    }
}

public struct HAPRTCPReceiverReportBlock: Sendable, Equatable {
    public var ssrc: UInt32
    public var fractionLost: Double
    public var cumulativePacketsLost: Int32
    public var extendedHighestSequenceNumber: UInt32
    public var interarrivalJitter: UInt32
    public var lastSenderReport: UInt32
    public var delaySinceLastSenderReport: UInt32
}

public struct HAPRTCPTMMBRTuple: Sendable, Equatable {
    public var ssrc: UInt32
    public var bitrateBps: Int
    public var overheadBytes: Int
}

public enum HAPRTCPPacket: Sendable, Equatable {
    case senderReport(HAPRTCPSenderReport)
    case receiverReport(senderSSRC: UInt32, reports: [HAPRTCPReceiverReportBlock])
    case pictureLossIndication(senderSSRC: UInt32, mediaSSRC: UInt32)
    case fullIntraRequest(senderSSRC: UInt32, targetSSRCs: [UInt32])
    case temporaryMaximumBitrateRequest(senderSSRC: UInt32, entries: [HAPRTCPTMMBRTuple])
    case unknown(packetType: UInt8, format: UInt8)
}

public enum HAPRTCP {
    public static let senderReportPacketType: UInt8 = 200
    public static let receiverReportPacketType: UInt8 = 201
    public static let rtpFeedbackPacketType: UInt8 = 205
    public static let payloadSpecificFeedbackPacketType: UInt8 = 206

    /// NTP timestamp (seconds since 1900 + 32-bit binary fraction) for a wall-clock date.
    public static func ntpTimestamp(date: Date = Date()) -> (seconds: UInt32, fraction: UInt32) {
        let unix = date.timeIntervalSince1970
        let ntp = unix + 2_208_988_800.0
        let seconds = UInt32(truncatingIfNeeded: Int64(ntp.rounded(.down)))
        let fractionValue = max(0, min(0.999_999_999, ntp - ntp.rounded(.down)))
        let fraction = UInt32((fractionValue * 4_294_967_296.0).rounded(.down))
        return (seconds, fraction)
    }

    /// Encodes one RTCP Sender Report (28 bytes, no report blocks).
    public static func senderReportData(_ report: HAPRTCPSenderReport) -> Data {
        var data = Data()
        data.append(0x80) // V=2, P=0, RC=0
        data.append(senderReportPacketType)
        data.append(contentsOf: [0x00, 0x06]) // length in 32-bit words minus one
        appendUInt32(&data, report.ssrc)
        appendUInt32(&data, report.ntpSeconds)
        appendUInt32(&data, report.ntpFraction)
        appendUInt32(&data, report.rtpTimestamp)
        appendUInt32(&data, report.packetCount)
        appendUInt32(&data, report.octetCount)
        return data
    }

    /// Whether a plaintext compound RTCP packet carries a Picture Loss
    /// Indication (RFC 4585, PT 206 FMT 1) or Full Intra Request (RFC 5104,
    /// PT 206 FMT 4).
    public static func requestsKeyFrame(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var offset = 0
        while offset + 4 <= bytes.count, bytes[offset] >> 6 == 2 {
            let format = bytes[offset] & 0x1F
            if bytes[offset + 1] == 206, format == 1 || format == 4 { return true }
            offset += 4 * ((Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])) + 1)
        }
        return false
    }

    /// Parses a plaintext RTCP packet or compound RTCP packet into its individual messages.
    public static func parse(_ data: Data) -> [HAPRTCPPacket] {
        let bytes = [UInt8](data)
        var offset = 0
        var packets: [HAPRTCPPacket] = []
        while offset + 4 <= bytes.count {
            let byte0 = bytes[offset]
            guard (byte0 >> 6) == 2 else { break }
            let format = byte0 & 0x1F
            let packetType = bytes[offset + 1]
            let lengthWords = Int(UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3]))
            let packetLength = (lengthWords + 1) * 4
            guard packetLength >= 4, offset + packetLength <= bytes.count else { break }
            let body = Array(bytes[(offset + 4)..<(offset + packetLength)])
            offset += packetLength
            switch packetType {
            case senderReportPacketType:
                guard body.count >= 24 else { continue }
                let report = HAPRTCPSenderReport(
                    ssrc: uint32(body, 0),
                    ntpSeconds: uint32(body, 4),
                    ntpFraction: uint32(body, 8),
                    rtpTimestamp: uint32(body, 12),
                    packetCount: uint32(body, 16),
                    octetCount: uint32(body, 20)
                )
                packets.append(.senderReport(report))
            case receiverReportPacketType:
                guard body.count >= 4 else { continue }
                let sender = uint32(body, 0)
                let reportCount = Int(format)
                var reports: [HAPRTCPReceiverReportBlock] = []
                var cursor = 4
                for _ in 0..<reportCount where cursor + 24 <= body.count {
                    let fraction = Double(body[cursor + 4]) / 256.0
                    let cumulativeRaw = Int32(body[cursor + 5]) << 16
                        | Int32(body[cursor + 6]) << 8
                        | Int32(body[cursor + 7])
                    let cumulative = (cumulativeRaw & 0x800000) != 0 ? cumulativeRaw | ~0xFFFFFF : cumulativeRaw
                    reports.append(HAPRTCPReceiverReportBlock(
                        ssrc: uint32(body, cursor),
                        fractionLost: fraction,
                        cumulativePacketsLost: cumulative,
                        extendedHighestSequenceNumber: uint32(body, cursor + 8),
                        interarrivalJitter: uint32(body, cursor + 12),
                        lastSenderReport: uint32(body, cursor + 16),
                        delaySinceLastSenderReport: uint32(body, cursor + 20)
                    ))
                    cursor += 24
                }
                packets.append(.receiverReport(senderSSRC: sender, reports: reports))
            case payloadSpecificFeedbackPacketType:
                guard body.count >= 8 else { continue }
                let sender = uint32(body, 0)
                let media = uint32(body, 4)
                switch format {
                case 1:
                    packets.append(.pictureLossIndication(senderSSRC: sender, mediaSSRC: media))
                case 4:
                    var targets: [UInt32] = []
                    var fci = 8
                    while fci + 8 <= body.count {
                        targets.append(uint32(body, fci))
                        fci += 8
                    }
                    packets.append(.fullIntraRequest(senderSSRC: sender, targetSSRCs: targets))
                default:
                    packets.append(.unknown(packetType: packetType, format: format))
                }
            case rtpFeedbackPacketType:
                guard body.count >= 8 else { continue }
                let sender = uint32(body, 0)
                switch format {
                case 3:
                    var entries: [HAPRTCPTMMBRTuple] = []
                    var fci = 8
                    while fci + 8 <= body.count {
                        let ssrc = uint32(body, fci)
                        let word = uint32(body, fci + 4)
                        let exponent = UInt8((word >> 26) & 0x3F)
                        let mantissa = Int((word >> 9) & 0x1FFFF)
                        let overhead = Int(word & 0x1FF)
                        let bitrate: Int
                        if exponent >= 32 {
                            bitrate = Int.max
                        } else {
                            bitrate = mantissa << Int(exponent)
                        }
                        entries.append(HAPRTCPTMMBRTuple(ssrc: ssrc, bitrateBps: bitrate, overheadBytes: overhead))
                        fci += 8
                    }
                    packets.append(.temporaryMaximumBitrateRequest(senderSSRC: sender, entries: entries))
                default:
                    packets.append(.unknown(packetType: packetType, format: format))
                }
            default:
                packets.append(.unknown(packetType: packetType, format: format))
            }
        }
        return packets
    }

    /// Encodes an RTPFB TMMBN acknowledging one TMMBR tuple (RFC 5104 section 4.2.2).
    public static func temporaryMaximumBitrateNotification(
        senderSSRC: UInt32,
        ownerSSRC: UInt32,
        bitrateBps: Int,
        overheadBytes: Int
    ) -> Data {
        var exponent: UInt32 = 0
        var mantissa = UInt32(clamping: max(0, bitrateBps))
        while mantissa > 0x1FFFF, exponent < 63 {
            mantissa = (mantissa + 1) >> 1
            exponent += 1
        }
        let word = ((exponent & 0x3F) << 26) | ((mantissa & 0x1FFFF) << 9) | UInt32(overheadBytes & 0x1FF)
        var data = Data()
        data.append(0x80 | 0x04) // V=2, FMT=4 (TMMBN)
        data.append(rtpFeedbackPacketType)
        data.append(contentsOf: [0x00, 0x04]) // 20 bytes total => (20 / 4) - 1 = 4
        appendUInt32(&data, senderSSRC)
        appendUInt32(&data, 0) // SSRC of media source is unused
        appendUInt32(&data, ownerSSRC)
        appendUInt32(&data, word)
        return data
    }

    private static func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) << 24
            | UInt32(bytes[offset + 1]) << 16
            | UInt32(bytes[offset + 2]) << 8
            | UInt32(bytes[offset + 3])
    }

    private static func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}
