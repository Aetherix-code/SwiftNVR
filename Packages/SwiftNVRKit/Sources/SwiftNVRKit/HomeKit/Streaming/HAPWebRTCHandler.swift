import Foundation

/// Per-camera WebRTC (00008033) handler: owns a `HAPWebRTCSessionManager`
/// backed by real DTLS-SRTP transports and translates HAP characteristic
/// writes/reads into session operations. The delegate owns one instance per
/// 17.99 camera and feeds it pipeline taps.
public actor HAPWebRTCHandler {
    public let cameraID: String
    public let sensorUUID: UUID

    private let manager: HAPWebRTCSessionManager
    /// HEVC encoder for H.264 sources (nil for H.265 sources, which pass
    /// through via `feedVideo`).
    private let hevcEncoder: HAPWebRTCHEVCEncoder?
    private let localAddressProvider: @Sendable () -> String

    public init(
        spec: HAPCameraAccessorySpec,
        sensorUUID: UUID,
        localAddressProvider: @escaping @Sendable () -> String
    ) {
        self.cameraID = spec.id
        self.sensorUUID = sensorUUID
        self.localAddressProvider = localAddressProvider
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec).tiers
        // Live is always H.265. An H.265 source passes through via feedVideo;
        // an H.264 source is decoded and re-encoded to H.265 by the encoder
        // (native-resolution HEVC; WebRTC sessions are not tier-reconfigured —
        // multi-tier handles per-tier switching).
        let manager = HAPWebRTCSessionManager(
            videoTiers: tiers,
            codec: .h265,
            localAddress: localAddressProvider(),
            localPort: 9,
            transportFactory: { [localAddressProvider] in
                // Fall back to a recording transport if the socket cannot
                // bind (e.g. restricted address); sessions still negotiate.
                (try? HAPDTLSTransport(localAddress: localAddressProvider())) ?? HAPWebRTCNullTransport() as HAPWebRTCTransport
            }
        )
        self.manager = manager
        if HAPCameraAccessoryBuilder.hksv1799SourceVideoCodec(for: spec) == .h264 {
            let native = spec.streaming.resolutions.first ?? .hd1080p30
            self.hevcEncoder = HAPWebRTCHEVCEncoder(
                width: Int(native.width), height: Int(native.height),
                averageBitRate: max(1, Int(tiers.first?.targetBitrateKbps ?? 4500)) * 1000,
                deliver: { frame in await manager.feedVideo(frame) }
            )
        } else {
            self.hevcEncoder = nil
        }
    }

    public var activeSessionCount: Int { get async { await manager.activeSessionCount } }

    public func setStreamingAllowed(_ allowed: Bool) async {
        await manager.setStreamingAllowed(allowed)
    }

    public func solicitOffer(options: HKSV1799SolicitOfferOptions) async -> HKSV1799SolicitOfferResponse {
        await manager.solicitOffer(options: options)
    }

    public func provideAnswer(sessionID: UUID, sdpAnswer: String, candidates: [HKSV1799IceCandidate]) async -> HKSV1799WebRTCSessionStatus {
        await manager.provideAnswer(sessionID: sessionID, sdpAnswer: sdpAnswer, candidates: candidates)
    }

    public func streamingControl(sessionID: UUID, command: HKSV1799WebRTCCommand) async -> HKSV1799WebRTCSessionStatus {
        await manager.streamingControl(sessionID: sessionID, command: command)
    }

    public func reoffer(sessionID: UUID, sdpOffer: String, options: HKSV1799SolicitOfferOptions) async -> HKSV1799WebRTCReofferResponse {
        await manager.reoffer(sessionID: sessionID, sdpOffer: sdpOffer, options: options)
    }

    public func updateSession(sessionID: UUID, addKeys: [HKSV1799WebRTCReceiveKey], removeKIDs: [HKSV1799WebRTCReceiveKeyID]) async -> HKSV1799WebRTCSessionStatus {
        await manager.updateSession(sessionID: sessionID, addKeys: addKeys, removeKIDs: removeKIDs)
    }

    public func feedVideo(_ frame: EncodedVideoFrame) async {
        await manager.feedVideo(frame)
    }

    public func feedDecodedVideo(_ frame: DecodedVideoFrame) async {
        // H.264 sources are encoded to H.265 here; for H.265 sources the
        // encoded path already carries the stream, so this is a no-op.
        if let hevcEncoder {
            hevcEncoder.enqueue(frame)
            return
        }
        await manager.feedDecodedVideo(frame)
    }

    public func feedAudio(_ tap: AudioTapChunk) async {
        await manager.feedAudio(tap)
    }
}

/// Encodes decoded frames to HEVC at native resolution for WebRTC sessions
/// whose camera sources H.264. Mirrors `HAPMultiTierStreamer`'s transcode
/// path: the serial transcoder is fed with one stable, value-based output
/// closure (its `drain` processes every pending item with the first
/// enqueue's closure, so per-frame continuations would resume multiple
/// times), and encoded access units are delivered to the session manager in
/// presentation order via a chained task.
public final class HAPWebRTCHEVCEncoder: @unchecked Sendable {
    private let width: Int
    private let height: Int
    private let averageBitRate: Int
    private let deliver: @Sendable (EncodedVideoFrame) async -> Void
    private let lock = NSLock()
    private var transcoder: HAPMultiTierTranscoder?
    private var deliveryChain: Task<Void, Never>?

    public init(
        width: Int, height: Int, averageBitRate: Int,
        deliver: @escaping @Sendable (EncodedVideoFrame) async -> Void
    ) {
        self.width = width
        self.height = height
        self.averageBitRate = averageBitRate
        self.deliver = deliver
    }

    public func enqueue(_ frame: DecodedVideoFrame) {
        guard let encoder = lock.withLock({ () -> HAPMultiTierTranscoder? in
            if transcoder == nil {
                transcoder = try? HAPMultiTierTranscoder(
                    width: width, height: height, framesPerSecond: 30,
                    averageBitRate: averageBitRate, codec: .h265
                )
            }
            return transcoder
        }) else { return }
        encoder.enqueue(pixelBuffer: frame.pixelBuffer, timestamp: frame.timestamp) { [weak self] nalUnits, outputTimestamp, isKeyframe in
            guard let self, !nalUnits.isEmpty else { return }
            self.deliverFrame(EncodedVideoFrame(
                nalUnits: nalUnits, timestamp: outputTimestamp, isKeyframe: isKeyframe, codec: .hevc
            ))
        }
    }

    private func deliverFrame(_ frame: EncodedVideoFrame) {
        let previous = lock.withLock { deliveryChain }
        let task = Task { await previous?.value; await deliver(frame) }
        lock.withLock { deliveryChain = task }
    }
}
