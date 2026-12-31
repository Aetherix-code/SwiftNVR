import CoreMedia
import CoreVideo
import Foundation
import Testing

@testable import SwiftNVRKit

/// Thread-safe box collecting transports created by a factory closure.
final class TransportBox: @unchecked Sendable {
    private let lock = NSLock()
    private var transports: [HAPWebRTCNullTransport] = []
    func add(_ transport: HAPWebRTCNullTransport) {
        lock.lock()
        transports.append(transport)
        lock.unlock()
    }
    var all: [HAPWebRTCNullTransport] {
        lock.lock()
        defer { lock.unlock() }
        return transports
    }
}

/// Answer-timeout sleep that parks until `release()` resumes every waiter.
final class ManualSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func sleep(for duration: Duration) async {
        await withCheckedContinuation { continuation in
            lock.lock()
            continuations.append(continuation)
            lock.unlock()
        }
    }
    var waiterCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return continuations.count
    }
    func release() {
        lock.lock()
        let pending = continuations
        continuations.removeAll()
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}

@Suite("HAP WebRTC session manager")
struct HAPWebRTCSessionManagerTests {
    private let tiers = [
        HKSV1799VideoStreamTier(id: 1, quality: .high, targetBitrateKbps: 1800, width: 1920, height: 1080, frameRate: 30),
        HKSV1799VideoStreamTier(id: 2, quality: .medium, targetBitrateKbps: 800, width: 1280, height: 720, frameRate: 30),
        HKSV1799VideoStreamTier(id: 3, quality: .low, targetBitrateKbps: 190, width: 640, height: 360, frameRate: 15),
    ]

    private func makeManager(
        codec: HAPWebRTCCodec = .h265,
        maxSessions: Int = 6,
        sleep: ManualSleep? = nil,
        decodedFrameTransformer: (@Sendable (DecodedVideoFrame) async -> [EncodedVideoFrame])? = nil,
        audioPacketProvider: (@Sendable (AudioTapChunk) async -> [Data])? = nil
    ) -> (HAPWebRTCSessionManager, TransportBox) {
        let box = TransportBox()
        let manager = HAPWebRTCSessionManager(
            videoTiers: tiers,
            codec: codec,
            transportFactory: { let t = HAPWebRTCNullTransport(); box.add(t); return t },
            maxSessions: maxSessions,
            answerTimeoutSleep: { duration in
                if let sleep { await sleep.sleep(for: duration) } else { try await Task.sleep(for: duration) }
            },
            decodedFrameTransformer: decodedFrameTransformer,
            audioPacketProvider: audioPacketProvider
        )
        return (manager, box)
    }

    private func answerSDP(videoPT: UInt8 = 120, audioPT: UInt8 = 111) -> String {
        """
        v=0
        o=- 42 2 IN IP4 127.0.0.1
        s=-
        t=0 0
        a=group:BUNDLE 0 1
        a=ice-ufrag:remoteU
        a=ice-pwd:remotePassword0123456789
        a=fingerprint:sha-256 BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99
        m=video 9 UDP/TLS/RTP/SAVPF \(videoPT)
        c=IN IP4 0.0.0.0
        a=mid:0
        a=candidate:1 1 UDP 2130706431 10.0.0.5 6000 typ host
        a=rtpmap:\(videoPT) H265/90000
        a=sendonly
        m=audio 9 UDP/TLS/RTP/SAVPF \(audioPT)
        c=IN IP4 0.0.0.0
        a=mid:1
        a=rtpmap:\(audioPT) opus/48000/2
        a=sendonly
        """
    }

    private func activate(_ manager: HAPWebRTCSessionManager, sframe: Bool = false) async -> UUID {
        let response = await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: sframe))
        guard response.status == .success, let sessionID = response.sessionID else {
            Issue.record("solicit failed: \(response.status)")
            return UUID()
        }
        let status = await manager.provideAnswer(sessionID: sessionID, sdpAnswer: answerSDP(), candidates: [])
        #expect(status.status == .success)
        return sessionID
    }

    private func makeNAL(type: UInt8, size: Int, seed: UInt8 = 0) -> Data {
        var bytes = [UInt8](repeating: 0, count: size)
        bytes[0] = (3 << 5) | (type & 0x1F)
        for index in 1..<size { bytes[index] = UInt8(truncatingIfNeeded: index &* 7 &+ Int(seed)) }
        return Data(bytes)
    }

    @Test("solicit returns an offer for the MEDIUM tier by default, no candidates, and an SFrame key when enabled")
    func solicitDefaultTierAndSFrame() async {
        let (manager, _) = makeManager()
        let response = await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: true))
        #expect(response.status == .success)
        #expect(response.sessionID != nil)
        #expect(response.candidates.isEmpty)
        #expect(response.sframeConfiguration?.key.count == 32)
        #expect(response.sdpOffer?.contains("a=rid:1 send max-width=1280;max-height=720;max-fps=30;max-br=800000") == true)
        #expect(response.sdpOffer?.contains("a=fingerprint:sha-256 \(HAPWebRTCNullTransport.fixedFingerprint)") == true)
        #expect(await manager.activeSessionCount == 1)
    }

    @Test("solicit offer advertises the transport's bound address and port as ICE candidates")
    func solicitAdvertisesTransportPort() async {
        let manager = HAPWebRTCSessionManager(
            videoTiers: tiers,
            codec: .h265,
            transportFactory: { HAPWebRTCNullTransport(localAddress: "192.168.0.248", localPort: 54321) }
        )
        let response = await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false))
        #expect(response.status == .success)
        #expect(response.sdpOffer?.contains("a=candidate:1 1 UDP 2130706431 192.168.0.248 54321 typ host") == true)
        #expect(response.sdpOffer?.contains(" 9 typ host") == false)
    }

    @Test("solicit with a requested quality picks the smallest tier of that quality")
    func solicitRequestedQuality() async {
        let (manager, _) = makeManager()
        let response = await manager.solicitOffer(options: WebRTCOfferOptions(quality: .low, sframeEnabled: false))
        #expect(response.sdpOffer?.contains("max-width=640;max-height=360") == true)
        // Hubs send an empty solicit yet expect an SFrame key in the offer.
        #expect(response.sframeConfiguration?.key.count == 32)
    }

    @Test("lifecycle: solicit -> answer -> active -> end, with adopted PTs on the transport")
    func lifecycle() async {
        let (manager, box) = makeManager()
        let sessionID = await activate(manager)
        #expect(await manager.activeSessionCount == 1)
        #expect(box.all.count == 1)
        #expect(box.all[0].peers.count == 1)
        #expect(box.all[0].peers[0].videoPayloadType == 120)
        #expect(box.all[0].peers[0].audioPayloadType == 111)
        #expect(box.all[0].peers[0].iceUfrag == "remoteU")

        let ended = await manager.streamingControl(sessionID: sessionID, command: .end)
        #expect(ended.status == .success)
        #expect(await manager.activeSessionCount == 0)
        #expect(box.all[0].isStopped)

        let again = await manager.streamingControl(sessionID: sessionID, command: .end)
        #expect(again.status == .unknownSession)
    }

    @Test("unknown sessions are reported for answer, control, reoffer and update")
    func unknownSession() async {
        let (manager, _) = makeManager()
        let id = UUID()
        #expect((await manager.provideAnswer(sessionID: id, sdpAnswer: answerSDP())).status == .unknownSession)
        #expect((await manager.streamingControl(sessionID: id, command: .end)).status == .unknownSession)
        #expect(await manager.reoffer(sessionID: id, sdpOffer: answerSDP(), options: HKSV1799SolicitOfferOptions(sframeEnabled: false)).status == .unknownSession)
        #expect(await manager.updateSession(
            sessionID: id, addKeys: [HKSV1799WebRTCReceiveKey](), removeKIDs: [HKSV1799WebRTCReceiveKeyID]()
        ).status == .unknownSession)
    }

    @Test("the seventh session is rejected with an error status")
    func maxSessions() async {
        let (manager, _) = makeManager(maxSessions: 6)
        for _ in 0..<6 {
            #expect(await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false)).status == .success)
        }
        #expect(await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false)).status == .error)
        #expect(await manager.activeSessionCount == 6)
    }

    @Test("an unanswered offer expires after the answer timeout")
    func answerTimeout() async {
        let sleep = ManualSleep()
        let (manager, box) = makeManager(sleep: sleep)
        let response = await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false))
        #expect(response.status == .success)
        #expect(await manager.activeSessionCount == 1)
        for _ in 0..<100 where sleep.waiterCount == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(sleep.waiterCount == 1)
        sleep.release()
        // Give the timeout task a chance to run on the actor.
        for _ in 0..<50 where await manager.activeSessionCount != 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await manager.activeSessionCount == 0)
        #expect(box.all[0].isStopped)
        if let sessionID = response.sessionID {
            #expect((await manager.provideAnswer(sessionID: sessionID, sdpAnswer: answerSDP())).status == .unknownSession)
        }
    }

    @Test("streaming disallowed makes solicit return Error")
    func streamingDisallowed() async {
        let (manager, _) = makeManager()
        await manager.setStreamingAllowed(false)
        let response = await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false))
        #expect(response.status == .error)
        #expect(response.sessionID == nil)
        await manager.setStreamingAllowed(true)
        #expect(await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false)).status == .success)
    }

    @Test("an answer with a rejected video section ends the session with an error")
    func rejectedAnswerEndsSession() async {
        let (manager, _) = makeManager()
        let response = await manager.solicitOffer(options: HKSV1799SolicitOfferOptions(sframeEnabled: false))
        let rejected = answerSDP().replacingOccurrences(of: "m=video 9", with: "m=video 0")
        let status = await manager.provideAnswer(sessionID: response.sessionID!, sdpAnswer: rejected)
        #expect(status.status == .error)
        #expect(await manager.activeSessionCount == 0)
    }

    @Test("reoffer adopts new payload types and returns an answer; SFrame key when enabled")
    func reoffer() async {
        let (manager, _) = makeManager()
        let sessionID = await activate(manager)
        let offer = answerSDP(videoPT: 121, audioPT: 112)
        let response = await manager.reoffer(
            sessionID: sessionID,
            sdpOffer: offer,
            options: HKSV1799SolicitOfferOptions(sframeEnabled: true)
        )
        #expect(response.status == .success)
        #expect(response.sdpAnswer?.contains("m=video 9 UDP/TLS/RTP/SAVPF 121") == true)
        #expect(response.sdpAnswer?.contains("m=audio 9 UDP/TLS/RTP/SAVPF 112") == true)
        #expect(response.sframeConfiguration?.key.count == 32)
        #expect(HAPWebRTCSDP.parseAnswer(response.sdpAnswer ?? "").videoPT == 121)
    }

    @Test("updateSession stores receive keys up to the cap and removes KIDs")
    func updateSession() async {
        let (manager, _) = makeManager()
        let sessionID = await activate(manager)
        let add = (0..<16).map { HKSV1799WebRTCReceiveKey(key: Data(repeating: UInt8($0 + 1), count: 32), kid: UInt64($0)) }
        #expect(await manager.updateSession(sessionID: sessionID, addKeys: add, removeKIDs: []).status == .success)
        let overflow = HKSV1799WebRTCReceiveKey(key: Data(repeating: 9, count: 32), kid: 99)
        #expect(await manager.updateSession(sessionID: sessionID, addKeys: [overflow], removeKIDs: []).status == .error)
        #expect(await manager.updateSession(
            sessionID: sessionID,
            addKeys: [overflow],
            removeKIDs: [HKSV1799WebRTCReceiveKeyID(kid: 1)]
        ).status == .success)
        #expect(await manager.updateSession(
            sessionID: sessionID,
            addKeys: [HKSV1799WebRTCReceiveKey(key: Data(count: 8), kid: 100)],
            removeKIDs: []
        ).status == .error)
    }

    @Test("feedVideo packetizes H.265 access units with PT 99 and the session SSRC")
    func feedVideoHEVC() async {
        let (manager, box) = makeManager(codec: .h265)
        _ = await activate(manager)
        let idr = Data([UInt8(19 << 1), 1, 2, 3, 4, 5, 6, 7, 8]) // HEVC IDR-WRADL type 19
        let frame = EncodedVideoFrame(nalUnits: [idr], timestamp: CMTime(value: 90_000, timescale: 90_000), isKeyframe: true, codec: .hevc)
        await manager.feedVideo(frame)
        let datagrams = box.all[0].datagrams
        #expect(!datagrams.isEmpty)
        guard let header = HAPRTPHeader(packet: datagrams[0]) else {
            Issue.record("datagram is not RTP")
            return
        }
        #expect(header.payloadType == 120) // adopted from the answer
        #expect(header.ssrc == box.all[0].peers[0].videoSSRC)
        #expect(header.timestamp == 90_000)
        #expect(header.marker)
    }

    @Test("feedVideo with an SFrame send key emits descriptor-prefixed payloads")
    func feedVideoSFrame() async {
        let (manager, box) = makeManager(codec: .h264)
        _ = await activate(manager, sframe: true)
        let idr = makeNAL(type: 5, size: 200, seed: 1)
        let frame = EncodedVideoFrame(nalUnits: [idr], timestamp: CMTime(value: 1, timescale: 90_000), isKeyframe: true, codec: .h264)
        await manager.feedVideo(frame)
        let datagrams = box.all[0].datagrams
        #expect(!datagrams.isEmpty)
        for datagram in datagrams {
            let header = HAPRTPHeader(packet: datagram)!
            #expect(header.payloadType == 120)
            #expect(header.ssrc == box.all[0].peers[0].videoSSRC)
            #expect(datagram[12] & 0xC0 != 0, "payload must start with an SFrame descriptor")
        }
        #expect(datagrams.last![12] & 0x40 != 0, "last payload must carry the end descriptor")
    }

    @Test("feedAudio packetizes Opus with PT 110 via the provider")
    func feedAudio() async {
        let (manager, box) = makeManager(audioPacketProvider: { _ in [Data([0xF8, 1, 2, 3, 4])] })
        _ = await activate(manager)
        let chunk = AudioChunk(sampleRate: 16_000, channels: [Data(repeating: 0, count: 4 * 320)], frameCount: 320)
        await manager.feedAudio(AudioTapChunk(chunk: chunk, timestamp: CMTime(value: 0, timescale: 16_000)))
        let datagrams = box.all[0].datagrams
        #expect(datagrams.count == 1)
        let header = HAPRTPHeader(packet: datagrams[0])!
        #expect(header.payloadType == 111)
        #expect(header.ssrc == box.all[0].peers[0].audioSSRC)
        // Solicit always provisions an SFrame key, so audio is sealed and
        // descriptor-prefixed rather than raw provider bytes.
        #expect(datagrams[0][12] & 0xC0 != 0, "payload must start with an SFrame descriptor")
        #expect(datagrams[0][12] & 0x40 != 0, "single packet must carry the end descriptor")
        #expect(Data(datagrams[0].dropFirst(12)) != Data([0xF8, 1, 2, 3, 4]))
    }

    @Test("feedDecodedVideo routes through the injected transformer")
    func feedDecodedVideo() async {
        let (manager, box) = makeManager(codec: .h264, decodedFrameTransformer: { _ in
            [EncodedVideoFrame(nalUnits: [Data([0x65, 9, 9])], timestamp: CMTime(value: 2, timescale: 90_000), isKeyframe: true, codec: .h264)]
        })
        _ = await activate(manager)
        var pixelBuffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &pixelBuffer) == kCVReturnSuccess)
        guard let pixelBuffer else {
            Issue.record("CVPixelBufferCreate failed")
            return
        }
        await manager.feedDecodedVideo(DecodedVideoFrame(pixelBuffer: pixelBuffer, timestamp: CMTime(value: 2, timescale: 90_000)))
        #expect(!box.all[0].datagrams.isEmpty)
    }
}
