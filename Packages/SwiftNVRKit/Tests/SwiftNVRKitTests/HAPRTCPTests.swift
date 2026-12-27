import CoreMedia
import Darwin
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP RTCP")
struct HAPRTCPTests {
    @Test("sender report encodes RFC 3550 layout and round-trips")
    func senderReportRoundTrip() throws {
        let report = HAPRTCPSenderReport(
            ssrc: 0x1122_3344,
            ntpSeconds: 0x0102_0304,
            ntpFraction: 0x0506_0708,
            rtpTimestamp: 0x090A_0B0C,
            packetCount: 42,
            octetCount: 123_456
        )
        let data = HAPRTCP.senderReportData(report)
        #expect(data.count == 28)
        #expect(Array(data.prefix(4)) == [0x80, 200, 0x00, 0x06])
        let parsed = HAPRTCP.parse(data)
        #expect(parsed == [.senderReport(report)])
    }

    @Test("parses receiver reports, PLI, FIR and TMMBR in compound packets")
    func feedbackParsing() throws {
        var rr = Data([0x81, 201, 0x00, 0x07]) // one report block
        appendUInt32(&rr, 0x0000_000A) // sender SSRC
        appendUInt32(&rr, 0x1122_3344) // source SSRC
        rr.append(64) // 25% fraction lost
        rr.append(contentsOf: [0x00, 0x00, 0x03]) // cumulative lost = 3
        appendUInt32(&rr, 0x0001_0000)
        appendUInt32(&rr, 120)
        appendUInt32(&rr, 10)
        appendUInt32(&rr, 20)
        let rrPackets = HAPRTCP.parse(rr)
        guard case .receiverReport(let sender, let reports) = try #require(rrPackets.first) else {
            Issue.record("expected receiver report"); return
        }
        #expect(sender == 0x0000_000A)
        #expect(reports.count == 1)
        #expect(reports[0].ssrc == 0x1122_3344)
        #expect(abs(reports[0].fractionLost - 0.25) < 1e-9)
        #expect(reports[0].cumulativePacketsLost == 3)

        var pli = Data([0x81, 206, 0x00, 0x02])
        appendUInt32(&pli, 0xAAAA_BBBB)
        appendUInt32(&pli, 0x1122_3344)
        #expect(HAPRTCP.parse(pli) == [.pictureLossIndication(senderSSRC: 0xAAAA_BBBB, mediaSSRC: 0x1122_3344)])

        var fir = Data([0x84, 206, 0x00, 0x04])
        appendUInt32(&fir, 0xAAAA_BBBB)
        appendUInt32(&fir, 0)
        appendUInt32(&fir, 0x1122_3344)
        appendUInt32(&fir, 0x0100_0000)
        #expect(HAPRTCP.parse(fir) == [.fullIntraRequest(senderSSRC: 0xAAAA_BBBB, targetSSRCs: [0x1122_3344])])

        var tmmbr = Data([0x83, 205, 0x00, 0x04]) // sender+media SSRC + one FCI
        appendUInt32(&tmmbr, 0xAAAA_BBBB)
        appendUInt32(&tmmbr, 0)
        appendUInt32(&tmmbr, 0x1122_3344)
        let word: UInt32 = (4 << 26) | (125_000 << 9) | 40 // 125000 * 2^4 = 2,000,000 bps
        appendUInt32(&tmmbr, word)
        guard case .temporaryMaximumBitrateRequest(let tmmbrSender, let entries) = try #require(HAPRTCP.parse(tmmbr).first) else {
            Issue.record("expected TMMBR"); return
        }
        #expect(tmmbrSender == 0xAAAA_BBBB)
        #expect(entries.count == 1)
        #expect(entries[0].ssrc == 0x1122_3344)
        #expect(entries[0].bitrateBps == 2_000_000)
        #expect(entries[0].overheadBytes == 40)
    }

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

@Suite("HAP legacy streamer RTCP")
struct HAPStreamingRTCPTests {
    private let sps = hapStreamingTestNAL(type: 7, size: 12, seed: 1)
    private let pps = hapStreamingTestNAL(type: 8, size: 5, seed: 2)

    private func appendUInt32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private func isRTCP(_ datagram: Data) -> Bool {
        guard datagram.count >= 2 else { return false }
        return datagram[1] >= 200 && datagram[1] <= 207
    }

    @Test("streamer sends SRTCP sender reports and handles PLI, RR loss and TMMBR feedback")
    func streamerRTCPFeedbackLoop() async throws {
        let videoKeys = try hapStreamingTestKeys(1)
        let audioKeys = try hapStreamingTestKeys(2)
        let transport = HAPStreamingRecordingTransport()
        let recorder = FeedbackRecorder()
        let config = HAPLegacyStreamerConfiguration(
            videoSSRC: 0x1122_3344,
            audioSSRC: 0x5566_7788,
            initialVideoSequenceNumber: 0,
            initialAudioSequenceNumber: 0,
            initialVideoTimestamp: 0,
            initialAudioTimestamp: 0,
            parameterSets: HAPLegacyH264ParameterSets(sps: sps, pps: pps),
            videoRTCPInterval: 0.5,
            audioRTCPInterval: 0.5,
            sendRTCPReports: true
        )
        let streamer = HAPLegacyStreamer(
            configuration: config,
            videoSRTPKeys: videoKeys,
            audioSRTPKeys: audioKeys,
            transport: transport,
            feedbackHandler: { recorder.record($0) }
        )
        let idr = hapStreamingTestNAL(type: 5, size: 1800, seed: 3)
        let sent = await streamer.sendVideo(HAPLegacyVideoAccessUnit(
            nalUnits: [sps, pps, idr],
            timestamp: CMTime(value: 2, timescale: 30),
            isKeyframe: true
        ))
        #expect(sent > 1)
        let audioSent = await streamer.sendAudio(HAPLegacyAudioFrame(
            opusFrame: Data([0xF8, 0xA0, 1, 2, 3]),
            timestamp: CMTime(value: 0, timescale: 1)
        ))
        #expect(audioSent == 1)

        let videoRTCP = transport.video.filter(isRTCP)
        let audioRTCP = transport.audio.filter(isRTCP)
        #expect(videoRTCP.count == 1)
        #expect(audioRTCP.count == 1)
        let videoRTCPDatagram = try #require(videoRTCP.first)
        let audioRTCPDatagram = try #require(audioRTCP.first)

        var videoReceiver = HAPSRTPContext(keys: videoKeys)
        let videoSRPlain = try videoReceiver.unprotectRTCP(videoRTCPDatagram)
        guard case .senderReport(let videoSR) = try #require(HAPRTCP.parse(videoSRPlain).first) else {
            Issue.record("expected video SR"); return
        }
        #expect(videoSR.ssrc == 0x1122_3344)
        #expect(videoSR.rtpTimestamp == 6_000)
        #expect(videoSR.packetCount == UInt32(sent))
        #expect(videoSR.octetCount > 0)
        var audioReceiver = HAPSRTPContext(keys: audioKeys)
        let audioSRPlain = try audioReceiver.unprotectRTCP(audioRTCPDatagram)
        guard case .senderReport(let audioSR) = try #require(HAPRTCP.parse(audioSRPlain).first) else {
            Issue.record("expected audio SR"); return
        }
        #expect(audioSR.ssrc == 0x5566_7788)
        #expect(audioSR.rtpTimestamp == 0)
        #expect(audioSR.packetCount == 1)

        // Controller feedback uses the same SRTP master keys.
        var controller = HAPSRTPContext(keys: videoKeys)
        var pli = Data([0x81, 206, 0x00, 0x02])
        appendUInt32(&pli, 0xAAAA_BBBB)
        appendUInt32(&pli, 0x1122_3344)
        await streamer.handleRTCP(try controller.protectRTCP(pli), channel: .video)

        var rr = Data([0x81, 201, 0x00, 0x07])
        appendUInt32(&rr, 0xAAAA_BBBB)
        appendUInt32(&rr, 0x1122_3344)
        rr.append(64)
        rr.append(contentsOf: [0, 0, 0])
        appendUInt32(&rr, 0x0001_0000)
        appendUInt32(&rr, 120)
        appendUInt32(&rr, 10)
        appendUInt32(&rr, 20)
        await streamer.handleRTCP(try controller.protectRTCP(rr), channel: .video)

        var tmmbr = Data([0x83, 205, 0x00, 0x04])
        appendUInt32(&tmmbr, 0xAAAA_BBBB)
        appendUInt32(&tmmbr, 0)
        appendUInt32(&tmmbr, 0x1122_3344)
        appendUInt32(&tmmbr, (4 << 26) | (125_000 << 9) | 40)
        await streamer.handleRTCP(try controller.protectRTCP(tmmbr), channel: .video)

        let feedback = recorder.values
        #expect(feedback.contains(.keyFrameRequested(channel: .video)))
        #expect(feedback.contains(.packetLoss(channel: .video, fractionLost: 0.25)))
        #expect(feedback.contains(.bitrateLimit(channel: .video, bitrateBps: 2_000_000)))

        // TMMBR triggers an SRTCP TMMBN response on the video channel.
        let tmmbnDatagrams = transport.video.filter(isRTCP)
        #expect(tmmbnDatagrams.count == 2)
        let tmmbnDatagram = try #require(tmmbnDatagrams.last)
        let tmmbnPlain = try videoReceiver.unprotectRTCP(tmmbnDatagram)
        #expect(HAPRTCP.parse(tmmbnPlain) == [.unknown(packetType: 205, format: 4)])
        await streamer.stop()
    }
}

private final class FeedbackRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HAPRTCPFeedback] = []
    func record(_ feedback: HAPRTCPFeedback) {
        lock.lock(); storage.append(feedback); lock.unlock()
    }
    var values: [HAPRTCPFeedback] {
        lock.lock(); defer { lock.unlock() }; return storage
    }
}

@Suite("HAP UDP RTCP reception")
struct HAPUDPRTCPReceiveTests {
    private final class Received: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [(Data, HAPRTPChannel)] = []
        func add(_ data: Data, _ channel: HAPRTPChannel) {
            lock.lock(); storage.append((data, channel)); lock.unlock()
        }
        var values: [(Data, HAPRTPChannel)] {
            lock.lock(); defer { lock.unlock() }; return storage
        }
    }

    @Test("transport receives RTCP sent to the bound local port")
    func receivesRTCP() async throws {
        let receiver = try HAPStreamingUDPReceiver()
        let received = Received()
        let transport = try HAPUDPRTPTransport(
            address: "127.0.0.1",
            videoPort: receiver.port,
            audioPort: receiver.port,
            ipVersion: .ipv4,
            localAddress: "127.0.0.1",
            rtcpHandler: { data, channel in received.add(data, channel) }
        )
        defer { transport.close() }
        #expect(transport.localVideoPort != 0)
        #expect(transport.localAudioPort != 0)
        #expect(transport.localVideoPort != receiver.port)

        let sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        #expect(sock >= 0)
        defer { Darwin.close(sock) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = transport.localVideoPort.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let payload = Data([0x80, 206, 0x00, 0x02, 1, 2, 3, 4, 5, 6, 7, 8])
        let sent = payload.withUnsafeBytes { raw in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(sock, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        #expect(sent == payload.count)

        var arrived = false
        for _ in 0..<200 {
            if !received.values.isEmpty { arrived = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(arrived)
        #expect(received.values.first?.0 == payload)
        #expect(received.values.first?.1 == .video)
    }
}
