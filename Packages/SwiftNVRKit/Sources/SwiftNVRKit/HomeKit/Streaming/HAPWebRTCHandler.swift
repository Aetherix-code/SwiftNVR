import Foundation

/// Per-camera WebRTC (00008033) handler: owns a `HAPWebRTCSessionManager`
/// backed by real DTLS-SRTP transports and translates HAP characteristic
/// writes/reads into session operations. The delegate owns one instance per
/// 17.99 camera and feeds it pipeline taps.
public actor HAPWebRTCHandler {
    public let cameraID: String
    public let sensorUUID: UUID

    private let manager: HAPWebRTCSessionManager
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
        // an H.264 source is decoded and re-encoded to H.265 by the injected
        // transformer (native-resolution HEVC; WebRTC sessions are not
        // tier-reconfigured — multi-tier handles per-tier switching).
        let transformer: (@Sendable (DecodedVideoFrame) async -> [EncodedVideoFrame])?
        if HAPCameraAccessoryBuilder.hksv1799SourceVideoCodec(for: spec) == .h264 {
            let native = spec.streaming.resolutions.first ?? .hd1080p30
            let encoder = HAPWebRTCHEVCEncoder(
                width: Int(native.width), height: Int(native.height),
                averageBitRate: max(1, Int(tiers.first?.targetBitrateKbps ?? 4500)) * 1000
            )
            transformer = { frame in await encoder.transform(frame) }
        } else {
            transformer = nil
        }
        self.manager = HAPWebRTCSessionManager(
            videoTiers: tiers,
            codec: .h265,
            localAddress: localAddressProvider(),
            localPort: 9,
            transportFactory: { [localAddressProvider] in
                // Fall back to a recording transport if the socket cannot
                // bind (e.g. restricted address); sessions still negotiate.
                (try? HAPDTLSTransport(localAddress: localAddressProvider())) ?? HAPWebRTCNullTransport() as HAPWebRTCTransport
            },
            decodedFrameTransformer: transformer
        )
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
        await manager.feedDecodedVideo(frame)
    }

    public func feedAudio(_ tap: AudioTapChunk) async {
        await manager.feedAudio(tap)
    }
}

/// Bridges the WebRTC session manager's async decoded-frame transformer to the
/// serial `HAPMultiTierTranscoder`: decoded frames are encoded to HEVC at
/// native resolution and handed back as access units.
public final class HAPWebRTCHEVCEncoder: @unchecked Sendable {
    private let width: Int
    private let height: Int
    private let averageBitRate: Int
    private let lock = NSLock()
    private var transcoder: HAPMultiTierTranscoder?

    public init(width: Int, height: Int, averageBitRate: Int) {
        self.width = width
        self.height = height
        self.averageBitRate = averageBitRate
    }

    public func transform(_ frame: DecodedVideoFrame) async -> [EncodedVideoFrame] {
        guard let encoder = lock.withLock({ () -> HAPMultiTierTranscoder? in
            if transcoder == nil {
                transcoder = try? HAPMultiTierTranscoder(
                    width: width, height: height, framesPerSecond: 30,
                    averageBitRate: averageBitRate, codec: .h265
                )
            }
            return transcoder
        }) else { return [] }
        return await withCheckedContinuation { continuation in
            encoder.enqueue(pixelBuffer: frame.pixelBuffer, timestamp: frame.timestamp) { nalUnits, outputTimestamp, isKeyframe in
                guard !nalUnits.isEmpty else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: [
                    EncodedVideoFrame(nalUnits: nalUnits, timestamp: outputTimestamp, isKeyframe: isKeyframe, codec: .hevc)
                ])
            }
        }
    }
}
