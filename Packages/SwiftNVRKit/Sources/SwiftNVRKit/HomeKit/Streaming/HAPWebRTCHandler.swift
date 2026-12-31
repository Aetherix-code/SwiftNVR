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
        let codec = HAPCameraAccessoryBuilder.hksv1799VideoCodec(for: spec)
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec).tiers
        self.manager = HAPWebRTCSessionManager(
            videoTiers: tiers,
            codec: codec == .h265 ? .h265 : .h264,
            localAddress: localAddressProvider(),
            localPort: 9,
            transportFactory: { [localAddressProvider] in
                // Fall back to a recording transport if the socket cannot
                // bind (e.g. restricted address); sessions still negotiate.
                (try? HAPDTLSTransport(localAddress: localAddressProvider())) ?? HAPWebRTCNullTransport() as HAPWebRTCTransport
            }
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
