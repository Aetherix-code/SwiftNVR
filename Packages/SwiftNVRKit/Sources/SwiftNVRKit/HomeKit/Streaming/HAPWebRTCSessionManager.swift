import CoreMedia
import Foundation
import os

// MARK: - Offer options

/// Solicit Offer / Reoffer options for the WebRTC session manager. The
/// HAP TLV form (`HKSV1799SolicitOfferOptions`) carries only `sframeEnabled`;
/// `quality` selects which supported tier the offer advertises (nil = the
/// MEDIUM tier, else the smallest tier).
public struct WebRTCOfferOptions: Sendable, Equatable {
    public var quality: HKSV1799Quality?
    public var sframeEnabled: Bool

    public init(quality: HKSV1799Quality? = nil, sframeEnabled: Bool = false) {
        self.quality = quality
        self.sframeEnabled = sframeEnabled
    }

    public init(hksv1799 options: HKSV1799SolicitOfferOptions) {
        self.init(quality: nil, sframeEnabled: options.sframeEnabled)
    }
}

// MARK: - Transport seam

/// Peer description handed to a transport when an answer is accepted:
/// the adopted payload types, the local SSRCs, ICE credentials, the local
/// DTLS fingerprint, and the remote candidates (parsed from the answer SDP
/// plus any candidates carried next to it in the Provide Answer write).
public struct HAPWebRTCPeer: Sendable, Equatable {
    public var sessionID: UUID
    public var videoPayloadType: UInt8
    public var audioPayloadType: UInt8
    public var videoSSRC: UInt32
    public var audioSSRC: UInt32
    public var iceUfrag: String
    public var icePwd: String
    public var fingerprintSHA256: String
    public var candidates: [HKSV1799IceCandidate]

    public init(
        sessionID: UUID,
        videoPayloadType: UInt8,
        audioPayloadType: UInt8,
        videoSSRC: UInt32,
        audioSSRC: UInt32,
        iceUfrag: String,
        icePwd: String,
        fingerprintSHA256: String,
        candidates: [HKSV1799IceCandidate] = []
    ) {
        self.sessionID = sessionID
        self.videoPayloadType = videoPayloadType
        self.audioPayloadType = audioPayloadType
        self.videoSSRC = videoSSRC
        self.audioSSRC = audioSSRC
        self.iceUfrag = iceUfrag
        self.icePwd = icePwd
        self.fingerprintSHA256 = fingerprintSHA256
        self.candidates = candidates
    }
}

/// DTLS-SRTP transport for one WebRTC session. DTLS itself is a separate
/// task; this seam carries the peer, raw datagrams, and lifecycle only.
public protocol HAPWebRTCTransport: Sendable {
    /// SHA-256 fingerprint of the local DTLS certificate, as advertised in
    /// the offer's `a=fingerprint` line.
    var fingerprintSHA256: String { get }
    /// Address and port the transport actually bound; ICE candidates must
    /// advertise these, not a placeholder.
    var localAddress: String { get }
    var localPort: UInt16 { get }
    /// Sets the ICE password used to sign STUN Binding responses.
    func configureICE(password: String)
    /// Sends outbound Binding requests to the peer until a response arrives.
    func beginICEChecks(localUfrag: String, remoteUfrag: String, remotePassword: String)
    func start(peer: HAPWebRTCPeer) async throws
    func send(_ datagram: Data) async
    func stop() async
}

/// Transport that records instead of sending, for tests.
public final class HAPWebRTCNullTransport: HAPWebRTCTransport, @unchecked Sendable {
    public static let fixedFingerprint = "AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99"

    public let fingerprintSHA256: String
    public let localAddress: String
    public let localPort: UInt16
    private let lock = NSLock()
    private var recorded: [Data] = []
    private var startedPeers: [HAPWebRTCPeer] = []
    private var stoppedFlag = false

    public init(
        fingerprintSHA256: String = HAPWebRTCNullTransport.fixedFingerprint,
        localAddress: String = "127.0.0.1",
        localPort: UInt16 = 9
    ) {
        self.fingerprintSHA256 = fingerprintSHA256
        self.localAddress = localAddress
        self.localPort = localPort
    }

    public func configureICE(password: String) {}

    public func beginICEChecks(localUfrag: String, remoteUfrag: String, remotePassword: String) {}

    public func start(peer: HAPWebRTCPeer) async {
        lock.withLock { startedPeers.append(peer) }
    }

    public func send(_ datagram: Data) async {
        lock.withLock { recorded.append(datagram) }
    }

    public func stop() async {
        lock.withLock { stoppedFlag = true }
    }

    public var datagrams: [Data] {
        lock.withLock { recorded }
    }

    public var peers: [HAPWebRTCPeer] {
        lock.withLock { startedPeers }
    }

    public var isStopped: Bool {
        lock.withLock { stoppedFlag }
    }
}

// MARK: - Session manager

/// WebRTC signalling and media session manager for one 17.99 camera.
///
/// Mirrors the `HKSV1799` WebRTC TLV handlers: `solicitOffer` issues an SDP
/// offer, `provideAnswer` accepts the controller's answer and starts the
/// transport, `streamingControl` ends a session, `reoffer` answers a
/// controller re-offer, and `updateSession` installs receive SFrame keys.
/// Media fed through `feedVideo` / `feedDecodedVideo` / `feedAudio` is
/// packetized per session and sent through that session's transport,
/// SFrame-encrypted when the session has a send key.
///
/// State transitions: `new` → `solicited` (offer issued) → `answering`
/// (answer accepted, transport starting) → `active`; any state → `ended`
/// on timeout, error, or `streamingControl(.end)`. Sessions not answered
/// within `answerTimeout` end. When streaming is disallowed,
/// `solicitOffer` answers with `HKSV1799WebRTCSolicitStatus.error` (2)
/// rather than `privacyModeActive` (1): the manager only knows the global
/// Streaming Enabled flag, not privacy-mode state.
public actor HAPWebRTCSessionManager {
    private static let log = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")
    public enum State: Sendable, Equatable {
        case new
        case solicited
        case answering
        case active
        case ended
    }

    public static let defaultMaxSessions = 6
    public static let defaultAnswerTimeout: Duration = .seconds(30)
    public static let maxReceiveKeys = HAPSFrame.maxReceiveKeys

    private struct Session {
        var state: State
        var tier: HKSV1799VideoStreamTier
        var videoPT: UInt8
        var audioPT: UInt8
        var videoSSRC: UInt32
        var audioSSRC: UInt32
        var iceUfrag: String
        var icePwd: String
        var fingerprintSHA256: String
        var transport: HAPWebRTCTransport
        var videoPacketizer: HAPH264RTPPacketizer?
        var hevcPacketizer: HAPHEVCRTPPacketizer?
        var audioPacketizer: HAPOpusRTPPacketizer
        var videoSender: HAPSFrameSender?
        var audioSender: HAPSFrameSender?
        var receiveKeys: [UInt64: Data] = [:]
        var timeoutTask: Task<Void, Never>?
    }

    private let videoTiers: [HKSV1799VideoStreamTier]
    private let codec: HAPWebRTCCodec
    private let offeredVideoPT: UInt8
    private let offeredAudioPT: UInt8
    private let transportFactory: @Sendable () -> HAPWebRTCTransport
    private let maxSessions: Int
    private let answerTimeout: Duration
    private let answerTimeoutSleep: @Sendable (Duration) async throws -> Void
    private let decodedFrameTransformer: (@Sendable (DecodedVideoFrame) async -> [EncodedVideoFrame])?
    private let audioPacketProvider: (@Sendable (AudioTapChunk) async -> [Data])?

    private var sessions: [UUID: Session] = [:]
    private var streamingAllowed = true
    private var audioEncoder: HAPAudioEncoder?
    private var audioEncoderFormat: (sampleRate: Int, channels: Int)?

    public init(
        videoTiers: [HKSV1799VideoStreamTier],
        codec: HAPWebRTCCodec = .h265,
        videoPayloadType: UInt8 = HKSV1799Identifiers.videoPayloadType,
        audioPayloadType: UInt8 = HKSV1799Identifiers.audioPayloadType,
        transportFactory: @escaping @Sendable () -> HAPWebRTCTransport = { HAPWebRTCNullTransport() },
        maxSessions: Int = HAPWebRTCSessionManager.defaultMaxSessions,
        answerTimeout: Duration = HAPWebRTCSessionManager.defaultAnswerTimeout,
        answerTimeoutSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        decodedFrameTransformer: (@Sendable (DecodedVideoFrame) async -> [EncodedVideoFrame])? = nil,
        audioPacketProvider: (@Sendable (AudioTapChunk) async -> [Data])? = nil
    ) {
        self.videoTiers = videoTiers
        self.codec = codec
        self.offeredVideoPT = videoPayloadType
        self.offeredAudioPT = audioPayloadType
        self.transportFactory = transportFactory
        self.maxSessions = max(1, maxSessions)
        self.answerTimeout = answerTimeout
        self.answerTimeoutSleep = answerTimeoutSleep
        self.decodedFrameTransformer = decodedFrameTransformer
        self.audioPacketProvider = audioPacketProvider
    }

    /// Number of sessions not yet ended (the `NumberOfActiveSessions`
    /// characteristic value).
    public var activeSessionCount: Int { sessions.count }

    /// Whether new sessions may be solicited.
    public var isStreamingAllowed: Bool { streamingAllowed }

    public func setStreamingAllowed(_ allowed: Bool) {
        streamingAllowed = allowed
    }

    // MARK: Solicit Offer

    public func solicitOffer(options: WebRTCOfferOptions) -> HKSV1799SolicitOfferResponse {
        solicitOffer(quality: options.quality)
    }

    public func solicitOffer(options: HKSV1799SolicitOfferOptions) -> HKSV1799SolicitOfferResponse {
        solicitOffer(quality: nil)
    }

    private func solicitOffer(quality: HKSV1799Quality?) -> HKSV1799SolicitOfferResponse {
        guard streamingAllowed else {
            return HKSV1799SolicitOfferResponse(status: .error)
        }
        guard sessions.count < maxSessions, let tier = Self.remoteTier(from: videoTiers, quality: quality ?? .medium) else {
            return HKSV1799SolicitOfferResponse(status: .error)
        }
        let transport = transportFactory()
        let fingerprint = transport.fingerprintSHA256
        let ufrag = Self.randomCredential(length: 8)
        let pwd = Self.randomCredential(length: 24)
        transport.configureICE(password: pwd)
        Self.log.notice("WebRTC solicit transport local=\(transport.localAddress, privacy: .public):\(transport.localPort, privacy: .public) candidates=\(HAPWebRTCICE.gatherHostCandidates(localAddress: transport.localAddress, port: transport.localPort).count, privacy: .public)")
        let sessionID = UUID()
        // SSRCs belong to the offer's a=ssrc lines; the low sixteen bits
        // identify the stream to the viewer, so keep them distinct.
        var videoSSRC = HAPRTPRandom.uint32()
        var audioSSRC = HAPRTPRandom.uint32()
        while audioSSRC & 0xFFFF == videoSSRC & 0xFFFF {
            audioSSRC = HAPRTPRandom.uint32()
        }
        let offer = HAPWebRTCSDP.buildOffer(
            tier: tier,
            codec: codec,
            videoPT: offeredVideoPT,
            audioPT: offeredAudioPT,
            iceUfrag: ufrag,
            icePwd: pwd,
            fingerprintSHA256: fingerprint,
            candidates: HAPWebRTCICE.gatherHostCandidates(localAddress: transport.localAddress, port: transport.localPort),
            videoSSRC: videoSSRC,
            audioSSRC: audioSSRC
        )
        // Always return an SFrame key: hubs send an empty solicit (no
        // Options), yet expect the offer to carry the SFrame configuration
        // for the accessory-to-relay leg (HKSV3 field testing).
        var videoSender: HAPSFrameSender?
        var audioSender: HAPSFrameSender?
        var sframeConfiguration: HKSV1799SFrameConfiguration?
        let key = HAPCrypto.randomBytes(HAPSFrame.homekitKeyLength)
        let kid = HAPCrypto.randomBytes(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        if let video = try? HAPSFrameSender(key: key, kid: kid, ssrc: videoSSRC, suite: .homekitVideo),
           let audio = try? HAPSFrameSender(key: key, kid: kid, ssrc: audioSSRC, suite: .homekitAudio) {
            videoSender = video
            audioSender = audio
            sframeConfiguration = HKSV1799SFrameConfiguration(key: key, kid: kid)
        }
        var session = Session(
            state: .solicited,
            tier: tier,
            videoPT: offeredVideoPT,
            audioPT: offeredAudioPT,
            videoSSRC: videoSSRC,
            audioSSRC: audioSSRC,
            iceUfrag: ufrag,
            icePwd: pwd,
            fingerprintSHA256: fingerprint,
            transport: transport,
            videoPacketizer: HAPH264RTPPacketizer(ssrc: videoSSRC, payloadType: offeredVideoPT),
            hevcPacketizer: HAPHEVCRTPPacketizer(ssrc: videoSSRC, payloadType: offeredVideoPT),
            audioPacketizer: HAPOpusRTPPacketizer(ssrc: audioSSRC, payloadType: offeredAudioPT),
            videoSender: videoSender,
            audioSender: audioSender
        )
        let timeout = answerTimeout
        let sleep = answerTimeoutSleep
        session.timeoutTask = Task { [weak self] in
            try? await sleep(timeout)
            guard let self else { return }
            await self.expireSession(sessionID)
        }
        sessions[sessionID] = session
        return HKSV1799SolicitOfferResponse(
            sessionID: sessionID,
            sdpOffer: offer,
            candidates: [],
            status: .success,
            sframeConfiguration: sframeConfiguration
        )
    }

    // MARK: Provide Answer

    public func provideAnswer(
        sessionID: UUID,
        sdpAnswer: String,
        candidates: [HKSV1799IceCandidate] = []
    ) async -> HKSV1799WebRTCSessionStatus {
        guard var session = sessions[sessionID] else {
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .unknownSession)
        }
        guard session.state == .solicited else {
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .error)
        }
        let parsed = HAPWebRTCSDP.parseAnswer(sdpAnswer)
        guard parsed.isUsable, let videoPT = parsed.videoPT else {
            await endSession(sessionID)
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .error)
        }
        session.state = .answering
        session.videoPT = videoPT
        session.audioPT = parsed.audioPT ?? session.audioPT
        session.videoPacketizer = HAPH264RTPPacketizer(ssrc: session.videoSSRC, payloadType: videoPT)
        session.hevcPacketizer = HAPHEVCRTPPacketizer(ssrc: session.videoSSRC, payloadType: videoPT)
        session.audioPacketizer = HAPOpusRTPPacketizer(ssrc: session.audioSSRC, payloadType: session.audioPT)
        sessions[sessionID] = session

        let peer = HAPWebRTCPeer(
            sessionID: sessionID,
            videoPayloadType: videoPT,
            audioPayloadType: session.audioPT,
            videoSSRC: session.videoSSRC,
            audioSSRC: session.audioSSRC,
            iceUfrag: parsed.iceUfrag ?? session.iceUfrag,
            icePwd: parsed.icePwd ?? session.icePwd,
            fingerprintSHA256: parsed.fingerprintSHA256 ?? session.fingerprintSHA256,
            candidates: parsed.candidates.map(\.iceCandidate) + candidates
        )
        do {
            try await session.transport.start(peer: peer)
        } catch {
            await endSession(sessionID)
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .error)
        }
        Self.log.notice("WebRTC ICE checks localUfrag=\(session.iceUfrag, privacy: .public) remoteUfrag=\(parsed.iceUfrag ?? "-", privacy: .public) remotePwd=\(parsed.icePwd != nil, privacy: .public)")
        // MESSAGE-INTEGRITY is keyed with the *sender's* password, with
        // the header length including the integrity attribute and the
        // integrity header included in the HMAC input (libwebrtc).
        session.transport.beginICEChecks(
            localUfrag: session.iceUfrag,
            remoteUfrag: parsed.iceUfrag ?? session.iceUfrag,
            remotePassword: session.icePwd
        )
        session.state = .active
        session.timeoutTask?.cancel()
        session.timeoutTask = nil
        sessions[sessionID] = session
        return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .success)
    }

    // MARK: Streaming Control

    public func streamingControl(
        sessionID: UUID,
        command: HKSV1799WebRTCCommand
    ) async -> HKSV1799WebRTCSessionStatus {
        guard sessions[sessionID] != nil else {
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .unknownSession)
        }
        switch command {
        case .end:
            await endSession(sessionID)
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .success)
        case .unknownValue:
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .error)
        }
    }

    // MARK: Reoffer

    public func reoffer(
        sessionID: UUID,
        sdpOffer: String,
        options: WebRTCOfferOptions
    ) -> HKSV1799WebRTCReofferResponse {
        reoffer(sessionID: sessionID, sdpOffer: sdpOffer, quality: options.quality, sframeEnabled: options.sframeEnabled)
    }

    public func reoffer(
        sessionID: UUID,
        sdpOffer: String,
        options: HKSV1799SolicitOfferOptions
    ) -> HKSV1799WebRTCReofferResponse {
        reoffer(sessionID: sessionID, sdpOffer: sdpOffer, quality: nil, sframeEnabled: options.sframeEnabled)
    }

    private func reoffer(
        sessionID: UUID,
        sdpOffer: String,
        quality: HKSV1799Quality?,
        sframeEnabled: Bool
    ) -> HKSV1799WebRTCReofferResponse {
        guard var session = sessions[sessionID] else {
            return HKSV1799WebRTCReofferResponse(sessionID: sessionID, status: .unknownSession)
        }
        guard let tier = Self.remoteTier(from: videoTiers, quality: quality ?? session.tier.quality) else {
            return HKSV1799WebRTCReofferResponse(sessionID: sessionID, status: .error)
        }
        let parsed = HAPWebRTCSDP.parseAnswer(sdpOffer)
        guard parsed.isUsable, let videoPT = parsed.videoPT else {
            return HKSV1799WebRTCReofferResponse(sessionID: sessionID, status: .error)
        }
        session.transport.configureICE(password: session.icePwd)
        let params = HAPWebRTCVideoOfferParams(
            tier: tier,
            codec: codec,
            videoPT: videoPT,
            audioPT: parsed.audioPT ?? session.audioPT,
            iceUfrag: session.iceUfrag,
            icePwd: session.icePwd,
            fingerprintSHA256: session.fingerprintSHA256,
            candidates: HAPWebRTCICE.gatherHostCandidates(localAddress: session.transport.localAddress, port: session.transport.localPort),
            videoSSRC: session.videoSSRC,
            audioSSRC: session.audioSSRC
        )
        guard let answer = try? HAPWebRTCSDP.buildAnswer(offer: sdpOffer, params: params) else {
            return HKSV1799WebRTCReofferResponse(sessionID: sessionID, status: .error)
        }
        session.tier = tier
        session.videoPT = videoPT
        session.audioPT = parsed.audioPT ?? session.audioPT
        session.videoPacketizer = HAPH264RTPPacketizer(ssrc: session.videoSSRC, payloadType: videoPT)
        session.hevcPacketizer = HAPHEVCRTPPacketizer(ssrc: session.videoSSRC, payloadType: videoPT)
        session.audioPacketizer = HAPOpusRTPPacketizer(ssrc: session.audioSSRC, payloadType: session.audioPT)
        var sframeConfiguration: HKSV1799SFrameConfiguration?
        if sframeEnabled {
            let key = HAPCrypto.randomBytes(HAPSFrame.homekitKeyLength)
            let kid = HAPCrypto.randomBytes(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            if let video = try? HAPSFrameSender(key: key, kid: kid, ssrc: session.videoSSRC, suite: .homekitVideo),
               let audio = try? HAPSFrameSender(key: key, kid: kid, ssrc: session.audioSSRC, suite: .homekitAudio) {
                session.videoSender = video
                session.audioSender = audio
                sframeConfiguration = HKSV1799SFrameConfiguration(key: key, kid: kid)
            }
        }
        sessions[sessionID] = session
        return HKSV1799WebRTCReofferResponse(
            sessionID: sessionID,
            sdpAnswer: answer,
            status: .success,
            sframeConfiguration: sframeConfiguration
        )
    }

    // MARK: Update Session

    public func updateSession(
        sessionID: UUID,
        addKeys: [HKSV1799WebRTCReceiveKey],
        removeKIDs: [HKSV1799WebRTCReceiveKeyID]
    ) -> HKSV1799WebRTCSessionStatus {
        updateSession(
            sessionID: sessionID,
            addKeys: addKeys.map { (key: $0.key, kid: $0.kid) },
            removeKIDs: removeKIDs.map(\.kid)
        )
    }

    public func updateSession(
        sessionID: UUID,
        addKeys: [(key: Data, kid: UInt64)],
        removeKIDs: [UInt64]
    ) -> HKSV1799WebRTCSessionStatus {
        guard var session = sessions[sessionID] else {
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .unknownSession)
        }
        guard addKeys.allSatisfy({ $0.key.count == HAPSFrame.homekitKeyLength }) else {
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .error)
        }
        let kept = Set(session.receiveKeys.keys).subtracting(removeKIDs)
        guard kept.union(Set(addKeys.map(\.kid))).count <= Self.maxReceiveKeys else {
            return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .error)
        }
        for kid in removeKIDs { session.receiveKeys.removeValue(forKey: kid) }
        for entry in addKeys { session.receiveKeys[entry.kid] = entry.key }
        sessions[sessionID] = session
        return HKSV1799WebRTCSessionStatus(sessionID: sessionID, status: .success)
    }

    // MARK: Media feeds

    /// Packetizes one encoded access unit for every active session whose
    /// codec matches, SFrame-encrypting when the session has a send key.
    public func feedVideo(_ frame: EncodedVideoFrame) async {
        let ids = sessions.filter { $0.value.state == .active }.map(\.key)
        for sessionID in ids {
            guard var session = sessions[sessionID] else { continue }
            let packets: [Data]
            switch frame.codec {
            case .h264:
                guard codec == .h264, var packetizer = session.videoPacketizer else { continue }
                let timestamp = Self.rtpTimestamp(frame.timestamp)
                packets = packetizer.packetize(nalUnits: frame.nalUnits, timestamp: timestamp)
                session.videoPacketizer = packetizer
            case .hevc:
                guard codec == .h265, var packetizer = session.hevcPacketizer else { continue }
                let timestamp = Self.rtpTimestamp(frame.timestamp)
                packets = packetizer.packetize(nalUnits: frame.nalUnits, timestamp: timestamp)
                session.hevcPacketizer = packetizer
            }
            sessions[sessionID] = session
            for packet in packets {
                await sendVideo(sessionID: sessionID, packet: packet)
            }
        }
    }

    /// Feeds a decoded frame through the injected encoder transformer
    /// (the transcode fallback). Without a transformer this is a no-op:
    /// decoded-frame encoding is owned by the multi-tier streamer.
    public func feedDecodedVideo(_ frame: DecodedVideoFrame) async {
        guard let transformer = decodedFrameTransformer else { return }
        for encoded in await transformer(frame) {
            await feedVideo(encoded)
        }
    }

    /// Encodes one PCM audio tap chunk to Opus (via the injected provider,
    /// or a built-in `HAPAudioEncoder`) and packetizes it for every active
    /// session.
    public func feedAudio(_ tap: AudioTapChunk) async {
        let opusPackets: [Data]
        if let provider = audioPacketProvider {
            opusPackets = await provider(tap)
        } else {
            opusPackets = encodeOpus(tap)
        }
        guard !opusPackets.isEmpty else { return }
        let sessionIDs = sessions.filter { $0.value.state == .active }.map(\.key)
        for sessionID in sessionIDs {
            guard var session = sessions[sessionID] else { continue }
            for opusPacket in opusPackets {
                let packet = session.audioPacketizer.packetize(opusPacket)
                sessions[sessionID] = session
                await sendAudio(sessionID: sessionID, packet: packet)
            }
        }
    }

    // MARK: Sending

    private func sendVideo(sessionID: UUID, packet: Data) async {
        guard let session = sessions[sessionID], let header = HAPRTPHeader(packet: packet) else { return }
        let payload = Data(packet.dropFirst(HAPRTPHeader.length))
        if var sender = session.videoSender {
            guard let protected = try? sender.protect(payload),
                  let chunks = try? HAPSFrame.packetize(frame: protected) else { return }
            sessions[sessionID]?.videoSender = sender
            await sendChunks(sessionID: sessionID, header: header, chunks: chunks)
        } else {
            await session.transport.send(packet)
        }
    }

    private func sendAudio(sessionID: UUID, packet: Data) async {
        guard let session = sessions[sessionID], let header = HAPRTPHeader(packet: packet) else { return }
        let payload = Data(packet.dropFirst(HAPRTPHeader.length))
        if var sender = session.audioSender {
            guard let protected = try? sender.protect(payload),
                  let chunks = try? HAPSFrame.packetize(frame: protected) else { return }
            sessions[sessionID]?.audioSender = sender
            await sendChunks(sessionID: sessionID, header: header, chunks: chunks)
        } else {
            await session.transport.send(packet)
        }
    }

    /// Sends SFrame descriptor chunks of one protected frame as RTP packets
    /// sharing the original header fields; the marker is set only on the
    /// last chunk.
    private func sendChunks(sessionID: UUID, header: HAPRTPHeader, chunks: [Data]) async {
        guard let session = sessions[sessionID] else { return }
        for (index, chunk) in chunks.enumerated() {
            let out = HAPRTPHeader(
                marker: index == chunks.count - 1,
                payloadType: header.payloadType,
                sequenceNumber: header.sequenceNumber &+ UInt16(index),
                timestamp: header.timestamp,
                ssrc: header.ssrc
            ).encoded(payload: [UInt8](chunk))
            await session.transport.send(out)
        }
    }

    // MARK: Lifecycle helpers

    private func expireSession(_ sessionID: UUID) async {
        guard sessions[sessionID]?.state == .solicited else { return }
        await endSession(sessionID)
    }

    private func endSession(_ sessionID: UUID) async {
        guard let session = sessions.removeValue(forKey: sessionID) else { return }
        session.timeoutTask?.cancel()
        await session.transport.stop()
    }

    // MARK: Helpers

    /// Smallest tier of `quality` (by area, then id), else the smallest tier.
    private static func remoteTier(from tiers: [HKSV1799VideoStreamTier], quality: HKSV1799Quality) -> HKSV1799VideoStreamTier? {
        let matching = tiers.filter { $0.quality == quality }
        let pool = matching.isEmpty ? tiers : matching
        return pool.min(by: { (UInt32($0.width) * UInt32($0.height), $0.id) < (UInt32($1.width) * UInt32($1.height), $1.id) })
    }

    private static func randomCredential(length: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        return HAPCrypto.randomBytes(length).reduce("") {
            $0 + String(alphabet[Int($1) % alphabet.count])
        }
    }

    private static func rtpTimestamp(_ time: CMTime) -> UInt32 {
        guard time.isValid else { return 0 }
        return UInt32(clamping: Int64(Double(CMTimeGetSeconds(time)) * 90_000))
    }

    private func encodeOpus(_ tap: AudioTapChunk) -> [Data] {
        let sampleRate = [16_000, 24_000].contains(Int(tap.chunk.sampleRate)) ? Int(tap.chunk.sampleRate) : 24_000
        let channels = [1, 2].contains(tap.chunk.channelCount) ? tap.chunk.channelCount : 1
        if audioEncoder == nil || audioEncoderFormat?.sampleRate != sampleRate || audioEncoderFormat?.channels != channels {
            audioEncoder = HAPAudioEncoder(
                configuration: HAPAudioEncoderConfiguration(codec: .opus, sampleRate: sampleRate, channels: channels)
            )
            audioEncoderFormat = (sampleRate, channels)
        }
        guard let encoder = audioEncoder, let frames = try? encoder.encode(tap.chunk, timestamp: tap.timestamp) else {
            return []
        }
        return frames.map(\.data)
    }
}
