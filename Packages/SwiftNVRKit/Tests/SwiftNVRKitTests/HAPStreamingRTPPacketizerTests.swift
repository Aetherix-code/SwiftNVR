import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP RTP packetizers (RFC 6184 H.264, RFC 7587 Opus)")
struct HAPStreamingRTPPacketizerTests {
    // MARK: Helpers

    /// Builds a NAL unit of `size` bytes with the given type and NRI (0...3).
    private func makeNAL(type: UInt8, nri: UInt8 = 3, size: Int, seed: UInt8 = 0) -> Data {
        precondition(size >= 1)
        var bytes = [UInt8](repeating: 0, count: size)
        bytes[0] = (nri << 5) | (type & 0x1F)
        if size > 1 {
            for index in 1..<size {
                bytes[index] = UInt8(truncatingIfNeeded: index &* 7 &+ Int(seed) &+ Int(type))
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

    private func depacketize(_ packets: [Data]) -> [(nals: [Data], timestamp: UInt32)] {
        var depacketizer = H264Depacketizer()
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

    // MARK: H.264

    @Test("single small NAL unit becomes one RTP packet with header fields")
    func singleNALUnit() throws {
        var packetizer = HAPH264RTPPacketizer(ssrc: 0x1122_3344, payloadType: 99, maximumPacketSize: 1200, initialSequenceNumber: 0xFFFF)
        let nal = makeNAL(type: 5, size: 100)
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

        // Marker can be suppressed for callers that send several NAL units per access unit.
        let unmarked = packetizer.packetize(nalUnits: [nal], timestamp: 1, marker: false)
        #expect(unmarked.count == 1)
        #expect(!parsedHeader(of: unmarked[0]).marker)
        #expect(parsedHeader(of: unmarked[0]).sequenceNumber == 0x0000)
    }

    @Test("SPS and PPS are aggregated into STAP-A and a large IDR slice is FU-A fragmented")
    func stapAndFUA() throws {
        let mtu = 1200
        var packetizer = HAPH264RTPPacketizer(ssrc: 0xCAFE_BABE, payloadType: 99, maximumPacketSize: mtu, initialSequenceNumber: 10)
        let sps = makeNAL(type: 7, size: 12, seed: 1)
        let pps = makeNAL(type: 8, size: 5, seed: 2)
        let idr = makeNAL(type: 5, size: 5000, seed: 3)
        let timestamp: UInt32 = 90_000

        let packets = packetizer.packetize(nalUnits: [sps, pps, idr], timestamp: timestamp)
        #expect(packets.count > 2)

        // Packet 0: STAP-A with SPS and PPS. Header byte: F=0, NRI=3 (highest of the NALs), type 24.
        let stapPayload = payload(of: packets[0])
        #expect(stapPayload[0] == 0x78)
        #expect(stapPayload[1] == 0x00 && stapPayload[2] == UInt8(sps.count))
        let stapSPS = Data(stapPayload[3..<(3 + sps.count)])
        let ppsLengthOffset = 3 + sps.count
        #expect(stapPayload[ppsLengthOffset] == 0x00 && stapPayload[ppsLengthOffset + 1] == UInt8(pps.count))
        let stapPPS = Data(stapPayload[(ppsLengthOffset + 2)...])
        #expect(stapSPS == sps)
        #expect(stapPPS == pps)
        #expect(stapPayload.count == 1 + 2 + sps.count + 2 + pps.count)

        // Remaining packets: FU-A fragments of the IDR slice.
        let expectedFragmentPayload = mtu - 12 - 2
        let expectedCount = (idr.count - 1 + expectedFragmentPayload - 1) / expectedFragmentPayload
        #expect(packets.count == 1 + expectedCount)
        for (index, packet) in packets.enumerated() {
            #expect(packet.count <= mtu)
            let header = parsedHeader(of: packet)
            #expect(header.timestamp == timestamp)
            #expect(header.sequenceNumber == UInt16(10 + index))
            #expect(header.ssrc == 0xCAFE_BABE)
            #expect(header.marker == (index == packets.count - 1))
            if index > 0 {
                let fragment = payload(of: packet)
                #expect(fragment[0] == 0x7C) // F=0, NRI=3, type 28 (FU-A)
                let fuHeader = fragment[1]
                #expect((fuHeader & 0x1F) == 5) // original NAL type
                #expect(((fuHeader & 0x80) != 0) == (index == 1))
                #expect(((fuHeader & 0x40) != 0) == (index == packets.count - 1))
            }
        }

        let units = depacketize(packets)
        #expect(units.count == 1)
        #expect(units[0].nals == [sps, pps, idr])
        #expect(units[0].timestamp == timestamp)
        #expect(packetizer.nextSequenceNumber == UInt16(10 + packets.count))
    }

    @Test("a small access unit is aggregated into a single STAP-A packet carrying the marker")
    func singleSTAPAPacket() throws {
        var packetizer = HAPH264RTPPacketizer(ssrc: 0x0102_0304, initialSequenceNumber: 1)
        let sps = makeNAL(type: 7, size: 10)
        let pps = makeNAL(type: 8, size: 4)
        let idr = makeNAL(type: 5, size: 800)
        let packets = packetizer.packetize(nalUnits: [sps, pps, idr], timestamp: 3000)
        #expect(packets.count == 1)
        let packet = packets[0]
        #expect(packet.count <= 1200)
        let header = parsedHeader(of: packet)
        #expect(header.marker)
        #expect(header.sequenceNumber == 1)
        #expect(payload(of: packet)[0] == 0x78)
        #expect(payload(of: packet).count == 1 + 2 + sps.count + 2 + pps.count + 2 + idr.count)

        let units = depacketize(packets)
        #expect(units.count == 1)
        #expect(units[0].nals == [sps, pps, idr])
    }

    @Test("two small NAL units that fit are aggregated even without parameter sets")
    func twoSliceAggregation() throws {
        var packetizer = HAPH264RTPPacketizer(ssrc: 7, payloadType: 99, maximumPacketSize: 400, initialSequenceNumber: 0)
        let first = makeNAL(type: 1, nri: 1, size: 150, seed: 1)
        let second = makeNAL(type: 1, nri: 2, size: 150, seed: 2)
        let packets = packetizer.packetize(nalUnits: [first, second], timestamp: 0)
        #expect(packets.count == 1)
        // STAP-A NRI is the highest NRI (2 -> 0x40).
        #expect(payload(of: packets[0])[0] == 0x58)
        #expect(depacketize(packets)[0].nals == [first, second])

        // Both NALs together no longer fit in a 400-byte packet: sent as two single NAL packets.
        let third = makeNAL(type: 1, nri: 1, size: 250, seed: 3)
        var small = HAPH264RTPPacketizer(ssrc: 7, payloadType: 99, maximumPacketSize: 400, initialSequenceNumber: 3)
        let split = small.packetize(nalUnits: [first, third], timestamp: 3000)
        #expect(split.count == 2)
        #expect(payload(of: split[0]) == [UInt8](first))
        #expect(payload(of: split[1]) == [UInt8](third))
        #expect(!parsedHeader(of: split[0]).marker)
        #expect(parsedHeader(of: split[1]).marker)
        #expect(parsedHeader(of: split[0]).sequenceNumber == 3)
        #expect(parsedHeader(of: split[1]).sequenceNumber == 4)
        #expect(depacketize(split)[0].nals == [first, third])
    }

    @Test("FU-A fragmentation boundaries: exact MTU fit, one byte over, and large NAL")
    func fragmentationBoundaries() throws {
        let mtu = 1200
        let maxSingleNAL = mtu - 12 // 1188 bytes fits as a single NAL unit packet

        var exact = HAPH264RTPPacketizer(ssrc: 42, maximumPacketSize: mtu, initialSequenceNumber: 100)
        let fit = makeNAL(type: 1, size: maxSingleNAL)
        let fitPackets = exact.packetize(nalUnits: [fit], timestamp: 0)
        #expect(fitPackets.count == 1)
        #expect(fitPackets[0].count == mtu)
        #expect(payload(of: fitPackets[0]) == [UInt8](fit))

        let over = makeNAL(type: 1, size: maxSingleNAL + 1)
        let overPackets = exact.packetize(nalUnits: [over], timestamp: 3000)
        #expect(overPackets.count == 2)
        #expect(overPackets.allSatisfy { $0.count <= mtu })
        #expect(payload(of: overPackets[0])[1] == 0x81) // S=1, type 1
        #expect(payload(of: overPackets[1])[1] == 0x41) // E=1, type 1
        #expect(!parsedHeader(of: overPackets[0]).marker)
        #expect(parsedHeader(of: overPackets[1]).marker)
        #expect(depacketize(overPackets)[0].nals == [over])

        // 1189 NAL bytes: header + 1188 bytes. The first fragment carries 1186 bytes and the end
        // fragment carries the remaining two bytes behind the two-byte FU header.
        let twoFragmentNAL = makeNAL(type: 5, size: maxSingleNAL + 1)
        var two = HAPH264RTPPacketizer(ssrc: 42, maximumPacketSize: mtu, initialSequenceNumber: 0)
        let twoPackets = two.packetize(nalUnits: [twoFragmentNAL], timestamp: 10)
        #expect(twoPackets.count == 2)
        #expect(payload(of: twoPackets[0]).count == mtu - 12)
        #expect(payload(of: twoPackets[1]).count == 2 + 2)
        #expect(payload(of: twoPackets[1])[1] == 0x45) // E=1, type 5
        #expect(depacketize(twoPackets)[0].nals == [twoFragmentNAL])

        // 10,000-byte NAL unit: ceil(9999 / 1186) = 9 fragments.
        let huge = makeNAL(type: 5, nri: 3, size: 10_000, seed: 9)
        var big = HAPH264RTPPacketizer(ssrc: 42, payloadType: 99, maximumPacketSize: mtu, initialSequenceNumber: 0xFFFC)
        let packets = big.packetize(nalUnits: [huge], timestamp: 0xFFFF_FF00)
        #expect(packets.count == 9)
        #expect(packets.allSatisfy { $0.count <= mtu })
        #expect(packets.allSatisfy { parsedHeader(of: $0).timestamp == 0xFFFF_FF00 })
        #expect(packets.map { parsedHeader(of: $0).sequenceNumber } == [0xFFFC, 0xFFFD, 0xFFFE, 0xFFFF, 0x0000, 0x0001, 0x0002, 0x0003, 0x0004])
        #expect(packets.map { parsedHeader(of: $0).marker } == [false, false, false, false, false, false, false, false, true])
        #expect(big.nextSequenceNumber == 0x0005)
        #expect(depacketize(packets)[0].nals == [huge])
    }

    @Test("empty NAL units and invalid NAL types are ignored without consuming sequence numbers")
    func emptyAndInvalidInput() throws {
        var packetizer = HAPH264RTPPacketizer(ssrc: 9, initialSequenceNumber: 77)
        #expect(packetizer.packetize(nalUnits: [], timestamp: 0).isEmpty)
        #expect(packetizer.nextSequenceNumber == 77)
        // NAL type 24 (STAP-A) and 28 (FU-A) are not valid inputs for the packetizer.
        let alreadyAggregated = Data([24, 0x00])
        let alreadyFragmented = Data([28, 0x85, 0x00])
        #expect(packetizer.packetize(nalUnits: [Data(), alreadyAggregated, alreadyFragmented], timestamp: 0).isEmpty)
        #expect(packetizer.nextSequenceNumber == 77)

        let slice = makeNAL(type: 1, size: 20)
        let packets = packetizer.packetize(nalUnits: [Data(), slice, Data()], timestamp: 5)
        #expect(packets.count == 1)
        #expect(parsedHeader(of: packets[0]).sequenceNumber == 77)
        #expect(packets[0].count == 12 + 20)
    }

    @Test("multiple access units keep marker, timestamp and sequence ordering across wrap")
    func multipleAccessUnits() throws {
        let mtu = 800
        var packetizer = HAPH264RTPPacketizer(ssrc: 0x5566_7788, payloadType: 99, maximumPacketSize: mtu, initialSequenceNumber: 0xFFFD)
        let sps = makeNAL(type: 7, size: 9)
        let pps = makeNAL(type: 8, size: 4)
        let idr = makeNAL(type: 5, size: 2500, seed: 1)
        let smallP = makeNAL(type: 1, size: 300, seed: 2)
        let largeP = makeNAL(type: 1, size: 2000, seed: 3)

        let au1 = packetizer.packetize(nalUnits: [sps, pps, idr], timestamp: 1000)
        let au2 = packetizer.packetize(nalUnits: [smallP], timestamp: 4000)
        let au3 = packetizer.packetize(nalUnits: [largeP], timestamp: 7000)
        let all = au1 + au2 + au3

        #expect(all.allSatisfy { $0.count <= mtu })
        // Contiguous sequence numbers across all access units, wrapping 0xFFFF -> 0x0000.
        let sequences = all.map { parsedHeader(of: $0).sequenceNumber }
        for (index, sequence) in sequences.enumerated() {
            #expect(sequence == 0xFFFD &+ UInt16(index))
        }
        #expect(sequences.first == 0xFFFD)
        #expect(sequences.contains(0x0000))

        // Marker only on the last packet of each access unit.
        let markers = all.map { parsedHeader(of: $0).marker }
        let expectedMarkers = Array(repeating: false, count: au1.count - 1) + [true] + [true]
            + Array(repeating: false, count: au3.count - 1) + [true]
        #expect(markers == expectedMarkers)
        // Every packet of an access unit carries that access unit's 90 kHz timestamp.
        #expect(Set(au1.map { parsedHeader(of: $0).timestamp }) == [1000])
        #expect(au2.map { parsedHeader(of: $0).timestamp } == [4000])
        #expect(Set(au3.map { parsedHeader(of: $0).timestamp }) == [7000])

        let units = depacketize(all)
        #expect(units.count == 3)
        #expect(units[0].nals == [sps, pps, idr])
        #expect(units[0].timestamp == 1000)
        #expect(units[1].nals == [smallP])
        #expect(units[1].timestamp == 4000)
        #expect(units[2].nals == [largeP])
        #expect(units[2].timestamp == 7000)
    }

    @Test("MTU, payload type and SSRC are configurable (HAP IPv4 default MTU 1378)")
    func configurableMTUAndPayloadType() throws {
        var packetizer = HAPH264RTPPacketizer(ssrc: 0xAABB_CCDD, payloadType: 100, maximumPacketSize: HAPH264RTPPacketizer.hapIPv4DefaultMTU, initialSequenceNumber: 0)
        #expect(HAPH264RTPPacketizer.hapIPv4DefaultMTU == 1378)
        #expect(HAPH264RTPPacketizer.hapIPv6DefaultMTU == 1228)
        #expect(HAPH264RTPPacketizer.defaultPayloadType == 99)
        #expect(HAPH264RTPPacketizer.clockRate == 90_000)
        let nal = makeNAL(type: 1, size: 5000)
        let packets = packetizer.packetize(nalUnits: [nal], timestamp: 42)
        #expect(packets.count == 4)
        #expect(packets.allSatisfy { $0.count <= 1378 })
        #expect(packets.map { parsedHeader(of: $0).payloadType } == [100, 100, 100, 100])
        #expect(packets.map { parsedHeader(of: $0).ssrc } == Array(repeating: 0xAABB_CCDD, count: 4))
        #expect(depacketize(packets)[0].nals == [nal])

        // Default initializers use random sequence numbers and SSRCs.
        let a = HAPH264RTPPacketizer()
        let b = HAPH264RTPPacketizer()
        #expect(a.ssrc != b.ssrc || a.nextSequenceNumber != b.nextSequenceNumber)
        #expect(a.payloadType == 99)
        #expect(a.maximumPacketSize == 1200)
    }

    @Test("RTP header parse and encode round trip")
    func headerRoundTrip() {
        let header = HAPRTPHeader(marker: true, payloadType: 99, sequenceNumber: 0xABCD, timestamp: 0x0102_0304, ssrc: 0xFEDC_BA98)
        let packet = header.encoded(payload: [1, 2, 3])
        #expect(Array(packet.prefix(12)) == [0x80, 0xE3, 0xAB, 0xCD, 0x01, 0x02, 0x03, 0x04, 0xFE, 0xDC, 0xBA, 0x98])
        #expect(HAPRTPHeader(packet: packet) == header)
        #expect(HAPRTPHeader(packet: Data(packet.prefix(11))) == nil)
        #expect(HAPRTPHeader(packet: Data([0x00] + Array(packet.dropFirst()))) == nil)
    }

    // MARK: Opus

    @Test("Opus packetizer emits one packet per frame on a 48 kHz clock with wrap")
    func opusPacketizer() throws {
        let frame = Data([0xF8, 0x01, 0x02, 0x03, 0x04]) // TOC: CELT FB 20 ms, code 0
        var packetizer = HAPOpusRTPPacketizer(
            ssrc: 0x1234_5678,
            payloadType: 110,
            initialSequenceNumber: 0xFFFE,
            initialTimestamp: 0xFFFF_FC00,
            defaultFrameDurationMs: 20
        )
        #expect(HAPOpusRTPPacketizer.defaultPayloadType == 110)
        #expect(HAPOpusPacketDuration.rtpClockRate == 48_000)
        #expect(packetizer.nextSequenceNumber == 0xFFFE)
        #expect(packetizer.nextTimestamp == 0xFFFF_FC00)

        let first = packetizer.packetize(frame)
        let second = packetizer.packetize(frame, marker: true)
        let third = packetizer.packetize(frame)

        let headers = [first, second, third].map { parsedHeader(of: $0) }
        #expect(headers.map { $0.sequenceNumber } == [0xFFFE, 0xFFFF, 0x0000])
        #expect(headers.map { $0.timestamp } == [0xFFFF_FC00, 0xFFFF_FFC0, 0x0000_0380])
        #expect(headers.map { $0.marker } == [false, true, false])
        #expect(headers.allSatisfy { $0.payloadType == 110 && $0.ssrc == 0x1234_5678 })
        #expect([first, second, third].allSatisfy { payload(of: $0) == [UInt8](frame) })
        #expect(packetizer.nextSequenceNumber == 0x0001)
        #expect(packetizer.nextTimestamp == 0x0000_0740)

        // Explicit-timestamp variant does not move the internal clock.
        let before = packetizer.nextTimestamp
        let explicit = packetizer.packetize(frame, timestamp: 48_000, marker: false)
        #expect(parsedHeader(of: explicit).timestamp == 48_000)
        #expect(parsedHeader(of: explicit).sequenceNumber == 0x0001)
        #expect(packetizer.nextTimestamp == before)
        #expect(packetizer.nextSequenceNumber == 0x0002)
    }

    @Test("Opus TOC durations cover SILK, Hybrid, CELT and multi-frame codes")
    func opusTOCDurations() {
        // Code 0 single frames.
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xF8])) == 960) // CELT FB 20 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x80])) == 120) // CELT NB 2.5 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x88])) == 240) // CELT NB 5 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x90])) == 480) // CELT NB 10 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x18])) == 2880) // SILK NB 60 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x00])) == 480) // SILK NB 10 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x30])) == 1920) // SILK MB 40 ms (config 6)
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x60])) == 480) // Hybrid SWB 10 ms
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0x78])) == 960) // Hybrid FB 20 ms
        // Code 1: two equal frames. Code 2: two frames. Code 3: M frames from the second byte.
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xF9, 0x00])) == 1920)
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xFA, 0x00])) == 1920)
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xFB, 0x03])) == 2880)
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xFB, 0x83])) == 2880) // VBR bit set
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xFB, 0x80])) == nil) // zero frames
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data([0xFB])) == nil) // missing count
        #expect(HAPOpusPacketDuration.sampleCount(forOpusPacket: Data()) == nil)
        #expect(HAPOpusPacketDuration.milliseconds(forOpusPacket: Data([0xF8])) == 20)
        #expect(HAPOpusPacketDuration.milliseconds(forOpusPacket: Data([0x80])) == 2) // 2.5 ms rounds down
    }

    @Test("Opus packetizer uses the TOC duration and falls back to the configured frame duration")
    func opusDurationAdvancedAndFallback() throws {
        var packetizer = HAPOpusRTPPacketizer(ssrc: 1, payloadType: 110, initialSequenceNumber: 0, initialTimestamp: 1000, defaultFrameDurationMs: 20)
        // 10 ms SILK frame: TOC 0x00 -> 480 samples.
        let silk = Data([0x00, 0xAA, 0xBB])
        _ = packetizer.packetize(silk)
        #expect(packetizer.nextTimestamp == 1480)
        // Malformed code-3 packet with no frame count: fallback 20 ms = 960 samples.
        _ = packetizer.packetize(Data([0xFB]))
        #expect(packetizer.nextTimestamp == 2440)
        // 60 ms SILK frame: TOC 0x18 -> 2880 samples.
        _ = packetizer.packetize(Data([0x18, 0x00]))
        #expect(packetizer.nextTimestamp == 5320)

        var custom = HAPOpusRTPPacketizer(ssrc: 1, initialSequenceNumber: 0, initialTimestamp: 0, defaultFrameDurationMs: 40)
        _ = custom.packetize(Data([0xFB])) // fallback 40 ms = 1920 samples
        #expect(custom.nextTimestamp == 1920)
    }
}
