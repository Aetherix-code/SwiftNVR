import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP HEVC RTP packetizer (RFC 7798)")
struct HAPHEVCRTPPacketizerTests {
    // MARK: Helpers

    /// Builds a HEVC NAL unit of `size` bytes with the given 6-bit type.
    /// Header: forbidden bit 0, type, LayerId bit, then second byte 0x01 (TID + 1 = 1).
    /// Payload bytes step by 7 so a 00 00 01 start code can never appear by accident.
    private func makeNAL(type: Int, size: Int, seed: UInt8 = 0, layerId: UInt8 = 0) -> Data {
        precondition((0...63).contains(type), "HEVC NAL type must be in 0...63")
        precondition(size >= 1)
        var bytes = [UInt8](repeating: 0, count: size)
        bytes[0] = UInt8((type << 1) | Int(layerId & 0x01))
        if size > 1 {
            bytes[1] = 0x01
            for index in 2..<size {
                bytes[index] = UInt8(truncatingIfNeeded: (index &* 7) &+ Int(seed) &+ type)
            }
        }
        return Data(bytes)
    }

    private func payload(of packet: Data) -> [UInt8] {
        Array(packet.dropFirst(HAPRTPHeader.length))
    }

    private func parsedHeader(of packet: Data) -> HAPRTPHeader {
        guard let header = HAPRTPHeader(packet: packet) else {
            Issue.record("packet is too short for an RTP header")
            return HAPRTPHeader(payloadType: 0, sequenceNumber: 0, timestamp: 0, ssrc: 0)
        }
        return header
    }

    /// Pushes packets through `HEVCDepacketizer`, grouping NAL units by marker.
    private func depacketize(_ packets: [Data]) -> [(nals: [Data], timestamp: UInt32)] {
        var depacketizer = HEVCDepacketizer()
        var accessUnits: [(nals: [Data], timestamp: UInt32)] = []
        var current: [Data] = []
        var timestamp: UInt32 = 0
        for packet in packets {
            guard let result = depacketizer.push(packet) else { continue }
            current.append(contentsOf: result.nalUnits)
            timestamp = result.timestamp
            if result.endOfAccessUnit {
                accessUnits.append((current, timestamp))
                current = []
            }
        }
        return accessUnits
    }

    // MARK: Single NAL unit packets

    @Test("single small NAL unit becomes one RTP packet with header fields")
    func singleNALUnit() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0x1122_3344, payloadType: 99, maximumPacketSize: 1200, initialSequenceNumber: 0xFFFF)
        let nal = makeNAL(type: 1, size: 100)
        let packets = packetizer.packetize(nalUnits: [nal], timestamp: 0xDEAD_BEEF)
        #expect(packets.count == 1)
        let packet = packets[0]
        let header = parsedHeader(of: packet)
        #expect(header.marker)
        #expect(header.payloadType == 99)
        #expect(header.sequenceNumber == 0xFFFF)
        #expect(header.timestamp == 0xDEAD_BEEF)
        #expect(header.ssrc == 0x1122_3344)
        #expect(Data(payload(of: packet)) == nal)
        #expect(packet.count == 12 + nal.count)
        #expect(packetizer.nextSequenceNumber == 0x0000)

        let units = depacketize(packets)
        #expect(units.count == 1)
        #expect(units[0].nals == [nal])
        #expect(units[0].timestamp == 0xDEAD_BEEF)
    }

    @Test("a NAL unit that exactly fills the MTU stays a single packet; one byte over fragments")
    func singlePacketBoundary() throws {
        let mtu = 1200
        let maxSingleNAL = mtu - 12 // 1188 bytes fits as a single NAL unit packet

        var exact = HAPHEVCRTPPacketizer(ssrc: 42, maximumPacketSize: mtu, initialSequenceNumber: 100)
        let fit = makeNAL(type: 1, size: maxSingleNAL)
        let fitPackets = exact.packetize(nalUnits: [fit], timestamp: 0)
        #expect(fitPackets.count == 1)
        #expect(fitPackets[0].count == mtu)
        #expect(Data(payload(of: fitPackets[0])) == fit)
        #expect(parsedHeader(of: fitPackets[0]).marker)
        #expect(depacketize(fitPackets)[0].nals == [fit])

        let over = makeNAL(type: 1, size: maxSingleNAL + 1)
        var overPacketizer = HAPHEVCRTPPacketizer(ssrc: 42, maximumPacketSize: mtu, initialSequenceNumber: 100)
        let overPackets = overPacketizer.packetize(nalUnits: [over], timestamp: 3000)
        #expect(overPackets.count == 2)
        #expect(overPackets.allSatisfy { $0.count <= mtu })
        #expect(payload(of: overPackets[0]).count == mtu - 12) // 3-byte FU header + 1185 payload bytes
        #expect(payload(of: overPackets[1]).count == 3 + 2)
        #expect(payload(of: overPackets[0])[0] == UInt8(49 << 1))
        #expect(payload(of: overPackets[0])[1] == over[1])
        #expect(payload(of: overPackets[0])[2] == 0x80 | 1) // S=1, FuType 1
        #expect(payload(of: overPackets[1])[2] == 0x40 | 1) // E=1, FuType 1
        #expect(!parsedHeader(of: overPackets[0]).marker)
        #expect(parsedHeader(of: overPackets[1]).marker)
        #expect(depacketize(overPackets)[0].nals == [over])
    }

    // MARK: Aggregation Packets

    @Test("VPS, SPS and PPS are aggregated into one AP with length prefixes")
    func aggregationPacketParameterSets() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0xCAFE_BABE, payloadType: 99, maximumPacketSize: 1200, initialSequenceNumber: 10)
        let vps = makeNAL(type: 32, size: 10, seed: 1)
        let sps = makeNAL(type: 33, size: 12, seed: 2)
        let pps = makeNAL(type: 34, size: 6, seed: 3)
        let packets = packetizer.packetize(nalUnits: [vps, sps, pps], timestamp: 90_000)
        #expect(packets.count == 1)

        let packet = packets[0]
        #expect(packet.count <= 1200)
        let header = parsedHeader(of: packet)
        #expect(header.marker)
        #expect(header.payloadType == 99)
        #expect(header.sequenceNumber == 10)
        #expect(header.timestamp == 90_000)
        #expect(header.ssrc == 0xCAFE_BABE)

        // AP payload header: type 48 << 1 = 0x60, DON flag 0 (no DONL/DOND).
        let apPayload = payload(of: packet)
        #expect(apPayload[0] == 0x60)
        #expect(apPayload[1] == 0x00)
        #expect(apPayload.count == 2 + 2 + vps.count + 2 + sps.count + 2 + pps.count)
        #expect(apPayload[2] == UInt8((vps.count >> 8) & 0xFF))
        #expect(apPayload[3] == UInt8(vps.count & 0xFF))
        #expect(Data(apPayload[4..<(4 + vps.count)]) == vps)
        let spsLengthOffset = 4 + vps.count
        #expect(apPayload[spsLengthOffset] == UInt8((sps.count >> 8) & 0xFF))
        #expect(apPayload[spsLengthOffset + 1] == UInt8(sps.count & 0xFF))
        #expect(Data(apPayload[(spsLengthOffset + 2)..<(spsLengthOffset + 2 + sps.count)]) == sps)
        let ppsLengthOffset = spsLengthOffset + 2 + sps.count
        #expect(apPayload[ppsLengthOffset] == UInt8((pps.count >> 8) & 0xFF))
        #expect(apPayload[ppsLengthOffset + 1] == UInt8(pps.count & 0xFF))
        #expect(Data(apPayload[(ppsLengthOffset + 2)...]) == pps)

        let units = depacketize(packets)
        #expect(units.count == 1)
        #expect(units[0].nals == [vps, sps, pps])
        #expect(units[0].timestamp == 90_000)
    }

    @Test("two small NAL units that fit are aggregated even without parameter sets")
    func twoSmallNALAggregation() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 7, payloadType: 99, maximumPacketSize: 400, initialSequenceNumber: 0)
        let first = makeNAL(type: 1, size: 150, seed: 1)
        let second = makeNAL(type: 1, size: 150, seed: 2)
        let packets = packetizer.packetize(nalUnits: [first, second], timestamp: 0)
        #expect(packets.count == 1)
        #expect(payload(of: packets[0])[0] == 0x60)
        #expect(parsedHeader(of: packets[0]).marker)
        #expect(depacketize(packets)[0].nals == [first, second])

        // Together they no longer fit in a 400-byte AP: sent as two single packets.
        let third = makeNAL(type: 1, size: 250, seed: 3)
        var small = HAPHEVCRTPPacketizer(ssrc: 7, payloadType: 99, maximumPacketSize: 400, initialSequenceNumber: 3)
        let split = small.packetize(nalUnits: [first, third], timestamp: 3000)
        #expect(split.count == 2)
        #expect(Data(payload(of: split[0])) == first)
        #expect(Data(payload(of: split[1])) == third)
        #expect(!parsedHeader(of: split[0]).marker)
        #expect(parsedHeader(of: split[1]).marker)
        #expect(parsedHeader(of: split[0]).sequenceNumber == 3)
        #expect(parsedHeader(of: split[1]).sequenceNumber == 4)
        #expect(depacketize(split)[0].nals == [first, third])
    }

    // MARK: Fragmentation Units

    @Test("a 3000-byte NAL unit is split into FU packets at MTU 1200")
    func fragmentationUnitSplit() throws {
        let mtu = 1200
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0x0102_0304, payloadType: 99, maximumPacketSize: mtu, initialSequenceNumber: 20)
        let nal = makeNAL(type: 19, size: 3000, seed: 4)
        let packets = packetizer.packetize(nalUnits: [nal], timestamp: 0x1234_5678)

        // Payload after the 2-byte header: 2998 bytes. Each FU carries
        // mtu - 12 (RTP header) - 3 (FU header) = 1185 payload bytes.
        #expect(packets.count == 3)
        #expect(packets.allSatisfy { $0.count <= mtu })
        #expect(packets.map { parsedHeader(of: $0).sequenceNumber } == [20, 21, 22])
        #expect(packets.map { parsedHeader(of: $0).timestamp } == Array(repeating: 0x1234_5678, count: 3))
        #expect(packets.map { parsedHeader(of: $0).marker } == [false, false, true])
        #expect(packets.allSatisfy { parsedHeader(of: $0).ssrc == 0x0102_0304 })
        #expect(packets.allSatisfy { parsedHeader(of: $0).payloadType == 99 })
        #expect(payload(of: packets[0]).count == 3 + 1185)
        #expect(payload(of: packets[1]).count == 3 + 1185)
        #expect(payload(of: packets[2]).count == 3 + (2998 - 2 * 1185))

        for (index, packet) in packets.enumerated() {
            let fu = payload(of: packet)
            #expect(fu[0] == UInt8(49 << 1)) // FU indicator, type 49
            #expect(fu[1] == nal[1]) // original header second byte preserved
            #expect((fu[2] & 0x3F) == 19) // FuType preserved
            #expect(((fu[2] & 0x80) != 0) == (index == 0)) // S only on the first fragment
            #expect(((fu[2] & 0x40) != 0) == (index == packets.count - 1)) // E only on the last
        }
        // The fragment slices concatenate to the original payload.
        let reassembled = packets.flatMap { Array(payload(of: $0).dropFirst(3)) }
        #expect(reassembled == Array(nal.dropFirst(2)))
        #expect(depacketize(packets)[0].nals == [nal])
    }

    @Test("FU preserves the LayerId bit and second header byte of the original NAL unit")
    func fragmentationPreservesLayerAndSecondByte() throws {
        var nal = makeNAL(type: 20, size: 2500, seed: 5, layerId: 1)
        nal[1] = 0x02
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 9, maximumPacketSize: 1200, initialSequenceNumber: 0)
        let packets = packetizer.packetize(nalUnits: [nal], timestamp: 77)
        #expect(packets.count > 1)
        for packet in packets {
            let fu = payload(of: packet)
            #expect(fu[0] == (UInt8(49 << 1) | 0x01))
            #expect(fu[1] == 0x02)
            #expect((fu[2] & 0x3F) == 20)
        }
        #expect(depacketize(packets)[0].nals == [nal])
    }

    // MARK: Round trips

    @Test("packetize then depacketize preserves NAL units byte for byte")
    func roundTrip() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0xAABB_CCDD, maximumPacketSize: 1200, initialSequenceNumber: 0)

        let smallAU: [Data] = [makeNAL(type: 1, size: 200, seed: 1), makeNAL(type: 1, size: 60, seed: 2)]
        let mixedAU: [Data] = [makeNAL(type: 1, size: 50, seed: 3), makeNAL(type: 19, size: 5000, seed: 4)]
        let largeAU: [Data] = [makeNAL(type: 1, size: 10_000, seed: 5)]

        let au1 = packetizer.packetize(nalUnits: smallAU, timestamp: 1000)
        let au2 = packetizer.packetize(nalUnits: mixedAU, timestamp: 4000)
        let au3 = packetizer.packetize(nalUnits: largeAU, timestamp: 7000)
        #expect((au1 + au2 + au3).allSatisfy { $0.count <= 1200 })

        let units = depacketize(au1 + au2 + au3)
        #expect(units.count == 3)
        #expect(units[0].nals == smallAU)
        #expect(units[0].timestamp == 1000)
        #expect(units[1].nals == mixedAU)
        #expect(units[1].timestamp == 4000)
        #expect(units[2].nals == largeAU)
        #expect(units[2].timestamp == 7000)
    }

    @Test("keyframe access unit with VPS, SPS, PPS and IDR round-trips")
    func keyframeAccessUnit() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0x5566_7788, maximumPacketSize: 1200, initialSequenceNumber: 0xFFFE)
        let vps = makeNAL(type: 32, size: 12, seed: 1)
        let sps = makeNAL(type: 33, size: 18, seed: 2)
        let pps = makeNAL(type: 34, size: 8, seed: 3)
        let idr = makeNAL(type: 19, size: 5000, seed: 4)
        let packets = packetizer.packetize(nalUnits: [vps, sps, pps, idr], timestamp: 42_000)

        // Parameter sets first, aggregated into a single AP; the IDR follows as FUs.
        #expect(packets.count > 1)
        #expect(payload(of: packets[0])[0] == 0x60)
        #expect(payload(of: packets[0])[1] == 0x00)
        #expect(!parsedHeader(of: packets[0]).marker)
        for packet in packets.dropFirst() {
            #expect(payload(of: packet)[0] == UInt8(49 << 1))
            #expect((payload(of: packet)[2] & 0x3F) == 19)
        }
        #expect(parsedHeader(of: packets.last!).marker)
        #expect(packets.allSatisfy { $0.count <= 1200 })

        let units = depacketize(packets)
        #expect(units.count == 1)
        #expect(units[0].nals == [vps, sps, pps, idr])
        #expect(units[0].timestamp == 42_000)

        // A keyframe whose IDR also fits is likewise byte-equal after round trip.
        var small = HAPHEVCRTPPacketizer(ssrc: 1, maximumPacketSize: 1200, initialSequenceNumber: 0)
        let smallIDR = makeNAL(type: 20, size: 100, seed: 6)
        let smallPackets = small.packetize(nalUnits: [vps, sps, pps, smallIDR], timestamp: 1)
        #expect(depacketize(smallPackets)[0].nals == [vps, sps, pps, smallIDR])
    }

    // MARK: Sequence numbers and empty input

    @Test("sequence numbers wrap at 65535 across a fragmented access unit")
    func sequenceWrap() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 3, maximumPacketSize: 1200, initialSequenceNumber: 0xFFFE)
        let packets = packetizer.packetize(nalUnits: [makeNAL(type: 19, size: 3000)], timestamp: 9)
        #expect(packets.count == 3)
        #expect(packets.map { parsedHeader(of: $0).sequenceNumber } == [0xFFFE, 0xFFFF, 0x0000])
        #expect(packets.map { parsedHeader(of: $0).marker } == [false, false, true])
        #expect(packetizer.nextSequenceNumber == 0x0001)
    }

    @Test("empty and malformed input produces no packets and does not consume sequence numbers")
    func emptyAndMalformedInput() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 9, initialSequenceNumber: 77)
        #expect(packetizer.packetize(nalUnits: [], timestamp: 0).isEmpty)
        #expect(packetizer.nextSequenceNumber == 77)
        // A one-byte NAL unit has no 2-byte header; empty NAL units are ignored too.
        #expect(packetizer.packetize(nalUnits: [Data(), Data([0x40]), Data()], timestamp: 0).isEmpty)
        #expect(packetizer.nextSequenceNumber == 77)

        let slice = makeNAL(type: 1, size: 20)
        let packets = packetizer.packetize(nalUnits: [Data(), Data([0x40]), slice, Data()], timestamp: 5)
        #expect(packets.count == 1)
        #expect(parsedHeader(of: packets[0]).sequenceNumber == 77)
        #expect(packets[0].count == 12 + 20)
        #expect(Data(payload(of: packets[0])) == slice)
    }

    @Test("packetization-layer types 47, 48 and 49 are skipped as input")
    func packetizationLayerTypesSkipped() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 9, initialSequenceNumber: 77)
        let pci = Data([UInt8(47 << 1), 0x01])
        let alreadyAggregated = Data([UInt8(48 << 1), 0x00])
        let alreadyFragmented = Data([UInt8(49 << 1), 0x01, 0x81])
        #expect(packetizer.packetize(nalUnits: [pci, alreadyAggregated, alreadyFragmented], timestamp: 0).isEmpty)
        #expect(packetizer.nextSequenceNumber == 77)

        let slice = makeNAL(type: 1, size: 20)
        let packets = packetizer.packetize(nalUnits: [pci, slice], timestamp: 5)
        #expect(packets.count == 1)
        #expect(Data(payload(of: packets[0])) == slice)
    }

    // MARK: Multiple access units and configuration

    @Test("multiple access units keep marker, timestamp and sequence ordering across wrap")
    func multipleAccessUnits() throws {
        let mtu = 800
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0x5566_7788, payloadType: 99, maximumPacketSize: mtu, initialSequenceNumber: 0xFFFD)
        let vps = makeNAL(type: 32, size: 9, seed: 1)
        let sps = makeNAL(type: 33, size: 6, seed: 2)
        let pps = makeNAL(type: 34, size: 5, seed: 3)
        let idr = makeNAL(type: 19, size: 2500, seed: 4)
        let smallP = makeNAL(type: 1, size: 300, seed: 5)
        let largeP = makeNAL(type: 1, size: 2000, seed: 6)

        let au1 = packetizer.packetize(nalUnits: [vps, sps, pps, idr], timestamp: 1000)
        let au2 = packetizer.packetize(nalUnits: [smallP], timestamp: 4000)
        let au3 = packetizer.packetize(nalUnits: [largeP], timestamp: 7000)
        let all = au1 + au2 + au3

        #expect(all.allSatisfy { $0.count <= mtu })
        let sequences = all.map { parsedHeader(of: $0).sequenceNumber }
        for (index, sequence) in sequences.enumerated() {
            #expect(sequence == 0xFFFD &+ UInt16(index))
        }
        #expect(sequences.contains(0x0000))

        let markers = all.map { parsedHeader(of: $0).marker }
        let expectedMarkers = Array(repeating: false, count: au1.count - 1) + [true] + [true]
            + Array(repeating: false, count: au3.count - 1) + [true]
        #expect(markers == expectedMarkers)
        #expect(Set(au1.map { parsedHeader(of: $0).timestamp }) == [1000])
        #expect(au2.map { parsedHeader(of: $0).timestamp } == [4000])
        #expect(Set(au3.map { parsedHeader(of: $0).timestamp }) == [7000])

        let units = depacketize(all)
        #expect(units.count == 3)
        #expect(units[0].nals == [vps, sps, pps, idr])
        #expect(units[1].nals == [smallP])
        #expect(units[2].nals == [largeP])
    }

    @Test("MTU, payload type, SSRC and defaults are configurable")
    func configurableMTUAndPayloadType() throws {
        var packetizer = HAPHEVCRTPPacketizer(ssrc: 0xAABB_CCDD, payloadType: 100, maximumPacketSize: 1378, initialSequenceNumber: 0)
        #expect(HAPHEVCRTPPacketizer.defaultPayloadType == 99)
        #expect(HAPHEVCRTPPacketizer.defaultMaximumPacketSize == 1200)
        #expect(HAPHEVCRTPPacketizer.clockRate == 90_000)
        #expect(HAPHEVCRTPPacketizer.nalTypeAP == 48)
        #expect(HAPHEVCRTPPacketizer.nalTypeFU == 49)
        let nal = makeNAL(type: 19, size: 5000, seed: 1)
        let packets = packetizer.packetize(nalUnits: [nal], timestamp: 42)
        #expect(packets.count == 4)
        #expect(packets.allSatisfy { $0.count <= 1378 })
        #expect(packets.map { parsedHeader(of: $0).payloadType } == Array(repeating: UInt8(100), count: 4))
        #expect(packets.map { parsedHeader(of: $0).ssrc } == Array(repeating: UInt32(0xAABB_CCDD), count: 4))
        #expect(depacketize(packets)[0].nals == [nal])

        let defaults = HAPHEVCRTPPacketizer()
        #expect(defaults.payloadType == 99)
        #expect(defaults.maximumPacketSize == 1200)
    }
}
