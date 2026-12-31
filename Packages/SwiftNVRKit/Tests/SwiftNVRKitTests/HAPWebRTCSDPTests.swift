import Foundation
import Testing

@testable import SwiftNVRKit

@Suite("HAP WebRTC SDP (offer, answer parsing, ICE)")
struct HAPWebRTCSDPTests {
    private let fingerprint = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"

    private func params(
        codec: HAPWebRTCCodec = .h265,
        width: UInt16 = 1920,
        height: UInt16 = 1080,
        fps: UInt8 = 30,
        peakBitrateKbps: UInt32 = 1800,
        videoPT: UInt8 = 99,
        audioPT: UInt8 = 110,
        candidates: [String] = ["1 1 UDP 2130706431 192.168.1.10 5004 typ host"]
    ) -> HAPWebRTCVideoOfferParams {
        HAPWebRTCVideoOfferParams(
            codec: codec,
            width: width,
            height: height,
            fps: fps,
            peakBitrateKbps: peakBitrateKbps,
            videoPT: videoPT,
            audioPT: audioPT,
            iceUfrag: "abcd1234",
            icePwd: "0123456789abcdef01234567",
            fingerprintSHA256: fingerprint,
            candidates: candidates,
            videoSSRC: 2890137601,
            audioSSRC: 902114308
        )
    }

    private func lines(_ sdp: String) -> [String] {
        sdp.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n").map(String.init)
    }

    @Test("offer has the session-level lines, ICE-lite, fingerprint and candidates")
    func offerSessionLines() {
        let offer = HAPWebRTCSDP.buildOffer(params: params())
        let offerLines = lines(offer)
        #expect(offerLines[0] == "v=0")
        #expect(offerLines[1].hasPrefix("o=- ") && offerLines[1].hasSuffix(" 2 IN IP4 127.0.0.1"))
        #expect(offerLines[2] == "s=-")
        #expect(offerLines[3] == "t=0 0")
        #expect(offerLines.contains("a=group:BUNDLE 0 1"))
        #expect(offerLines.contains("a=ice-lite"))
        #expect(offerLines.contains("a=ice-ufrag:abcd1234"))
        #expect(offerLines.contains("a=ice-pwd:0123456789abcdef01234567"))
        #expect(offerLines.contains("a=fingerprint:sha-256 \(fingerprint)"))
        #expect(offerLines.contains("a=setup:actpass"))
        #expect(offerLines.contains("a=rtcp-mux"))
        #expect(offerLines.contains("a=candidate:1 1 UDP 2130706431 192.168.1.10 5004 typ host"))
    }

    @Test("H.265 offer video section: rtpmap, rid, simulcast, ssrc, feedback, extensions, sendonly")
    func offerVideoSectionH265() {
        let offerLines = lines(HAPWebRTCSDP.buildOffer(params: params()))
        #expect(offerLines.contains("m=video 9 UDP/TLS/RTP/SAVPF 99"))
        #expect(offerLines.contains("a=rtpmap:99 H265/90000"))
        #expect(!offerLines.contains { $0.hasPrefix("a=fmtp:99") })
        #expect(offerLines.contains("a=rid:1 send max-width=1920;max-height=1080;max-fps=30;max-br=1800000"))
        #expect(offerLines.contains("a=simulcast:send 1"))
        #expect(offerLines.contains("a=ssrc:2890137601 cname:camera"))
        #expect(offerLines.contains("a=rtcp-fb:99 nack"))
        #expect(offerLines.contains("a=rtcp-fb:99 nack pli"))
        #expect(offerLines.contains("a=rtcp-fb:99 ccm fir"))
        #expect(offerLines.contains("a=extmap:1 urn:ietf:params:rtp-hdrext:sdes:mid"))
        #expect(offerLines.contains("a=extmap:2 urn:ietf:params:rtp-hdrext:sdes:rtp-stream-id"))
        let videoIndex = offerLines.firstIndex(of: "m=video 9 UDP/TLS/RTP/SAVPF 99")!
        let audioIndex = offerLines.firstIndex { $0.hasPrefix("m=audio") }!
        #expect(offerLines[videoIndex..<audioIndex].contains("a=sendonly"))
    }

    @Test("H.264 offer video section: rtpmap and H.264 fmtp")
    func offerVideoSectionH264() {
        let offerLines = lines(HAPWebRTCSDP.buildOffer(params: params(codec: .h264)))
        #expect(offerLines.contains("a=rtpmap:99 H264/90000"))
        #expect(offerLines.contains("a=fmtp:99 profile-level-id=42e01f;level-asymmetry-allowed=1;packetization-mode=1"))
    }

    @Test("offer audio section: opus rtpmap and fmtp, sendonly")
    func offerAudioSection() {
        let offerLines = lines(HAPWebRTCSDP.buildOffer(params: params()))
        #expect(offerLines.contains("m=audio 9 UDP/TLS/RTP/SAVPF 110"))
        #expect(offerLines.contains("a=rtpmap:110 opus/48000"))
        #expect(offerLines.contains("a=fmtp:110 minptime=20;useinbandfec=0"))
        #expect(offerLines.contains("a=ssrc:902114308 cname:camera"))
        #expect(offerLines.contains("a=sendonly"))
    }

    @Test("offer built from a tier uses the tier geometry and target bitrate as peak")
    func offerFromTier() {
        let tier = HKSV1799VideoStreamTier(id: 1, quality: .medium, targetBitrateKbps: 800, width: 1280, height: 720, frameRate: 30)
        let offerLines = lines(HAPWebRTCSDP.buildOffer(
            tier: tier, codec: .h265, iceUfrag: "u", icePwd: "p", fingerprintSHA256: fingerprint
        ))
        #expect(offerLines.contains("a=rid:1 send max-width=1280;max-height=720;max-fps=30;max-br=800000"))
    }

    @Test("host candidates carry the IPv4 host foundation")
    func gatherHostCandidates() {
        #expect(HAPWebRTCICE.gatherHostCandidates(localAddress: "192.168.1.10", port: 5004)
            == ["candidate:1 1 UDP 2130706431 192.168.1.10 5004 typ host"])
        #expect(HAPWebRTCICE.gatherHostCandidates(localAddresses: ["10.0.0.2", "fe80::1"], port: 9).count == 2)
        #expect(HAPWebRTCICE.gatherHostCandidates(localAddress: " ", port: 9).isEmpty)
    }

    @Test("answer parsing adopts different payload types, fingerprint, ICE and candidates")
    func parseAnswerDifferentPTs() {
        let answer = """
        v=0
        o=- 123 2 IN IP4 127.0.0.1
        s=-
        t=0 0
        a=group:BUNDLE 0 1
        a=ice-ufrag:remoteU
        a=ice-pwd:remotePassword0123456789
        a=fingerprint:sha-256 BB:CC:DD
        m=video 9 UDP/TLS/RTP/SAVPF 120 126
        c=IN IP4 0.0.0.0
        a=mid:0
        a=candidate:1 1 UDP 2130706431 10.0.0.5 6000 typ host
        a=candidate:2 1 UDP 1694498815 fe80::9 6001 typ host
        a=rtpmap:120 H265/90000
        a=rtpmap:126 VP9/90000
        a=sendonly
        m=audio 9 UDP/TLS/RTP/SAVPF 111
        c=IN IP4 0.0.0.0
        a=mid:1
        a=candidate:1 1 UDP 2130706431 10.0.0.5 6000 typ host
        a=rtpmap:111 opus/48000/2
        a=sendonly
        a=unknown-thing:ignored
        x=not an attribute line
        """
        let parsed = HAPWebRTCSDP.parseAnswer(answer)
        #expect(parsed.videoPT == 120)
        #expect(parsed.audioPT == 111)
        #expect(parsed.videoMid == "0")
        #expect(parsed.audioMid == "1")
        #expect(parsed.fingerprintSHA256 == "BB:CC:DD")
        #expect(parsed.iceUfrag == "remoteU")
        #expect(parsed.icePwd == "remotePassword0123456789")
        #expect(parsed.status == .ok)
        #expect(parsed.isUsable)
        #expect(parsed.candidates.count == 3)
        #expect(parsed.candidates[0].mid == "0" && parsed.candidates[0].mLineIndex == 0)
        #expect(parsed.candidates[0].candidate == "1 1 UDP 2130706431 10.0.0.5 6000 typ host")
        #expect(parsed.candidates[2].mid == "1" && parsed.candidates[2].mLineIndex == 1)
        #expect(parsed.candidates[0].iceCandidate.sdpMLineIndex == 0)
    }

    @Test("answer parsing detects a rejected video section")
    func parseAnswerRejectedVideo() {
        let answer = """
        v=0
        o=- 1 2 IN IP4 127.0.0.1
        s=-
        t=0 0
        m=video 0 UDP/TLS/RTP/SAVPF 99
        c=IN IP4 0.0.0.0
        a=mid:0
        m=audio 9 UDP/TLS/RTP/SAVPF 110
        c=IN IP4 0.0.0.0
        a=mid:1
        a=rtpmap:110 opus/48000/2
        """
        let parsed = HAPWebRTCSDP.parseAnswer(answer)
        #expect(parsed.status == .videoRejected)
        #expect(!parsed.isUsable)
        #expect(parsed.videoPT == nil)
        #expect(parsed.audioPT == 110)
    }

    @Test("answer parsing tolerates garbage and reports no media")
    func parseAnswerNoMedia() {
        let parsed = HAPWebRTCSDP.parseAnswer("v=0\ns=-\n")
        #expect(parsed.status == .noMedia)
        #expect(!parsed.isUsable)
    }

    @Test("buildAnswer adopts the offer payload types")
    func buildAnswerAdoptsPTs() throws {
        let offer = """
        v=0
        o=- 1 2 IN IP4 127.0.0.1
        s=-
        t=0 0
        m=video 9 UDP/TLS/RTP/SAVPF 121
        c=IN IP4 0.0.0.0
        a=mid:0
        a=rtpmap:121 H264/90000
        m=audio 9 UDP/TLS/RTP/SAVPF 112
        c=IN IP4 0.0.0.0
        a=mid:1
        a=rtpmap:112 opus/48000/2
        """
        let answerLines = lines(try HAPWebRTCSDP.buildAnswer(offer: offer, params: params()))
        #expect(answerLines.contains("m=video 9 UDP/TLS/RTP/SAVPF 121"))
        #expect(answerLines.contains("m=audio 9 UDP/TLS/RTP/SAVPF 112"))
        #expect(answerLines.contains("a=rtpmap:121 H264/90000"))
        #expect(answerLines.contains("a=rtpmap:112 opus/48000"))
        #expect(HAPWebRTCSDP.parseAnswer(try HAPWebRTCSDP.buildAnswer(offer: offer, params: params())).videoPT == 121)
    }

    @Test("buildAnswer throws when the offer has no video payload type")
    func buildAnswerNoVideo() {
        #expect(throws: HAPWebRTCSDPError.self) {
            _ = try HAPWebRTCSDP.buildAnswer(offer: "v=0\ns=-\nt=0 0\n", params: params())
        }
    }
}
