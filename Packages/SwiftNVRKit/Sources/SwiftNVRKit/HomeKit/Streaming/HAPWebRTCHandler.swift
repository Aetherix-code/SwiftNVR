import Foundation
import os

/// Per-camera WebRTC (00008033) handler: owns a `HAPWebRTCSessionManager`
/// backed by real DTLS-SRTP transports and translates HAP characteristic
/// writes/reads into session operations. The delegate owns one instance per
/// 17.99 camera and feeds it pipeline taps.
public actor HAPWebRTCHandler {
    public let cameraID: String
    public let sensorUUID: UUID

    private let manager: HAPWebRTCSessionManager
    private let encoder: HAPWebRTCHEVCEncoder

    public init(
        spec: HAPCameraAccessorySpec,
        sensorUUID: UUID,
        localAddressProvider: @escaping @Sendable () -> String
    ) {
        self.cameraID = spec.id
        self.sensorUUID = sensorUUID
        let tiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec).tiers
        // The offer names one tier and the viewer holds the camera to it, so
        // the stream is encoded to that size and bitrate whatever the source.
        let tier = HAPWebRTCSessionManager.remoteTier(from: tiers, quality: .medium)
        let managerBox = WebRTCManagerBox()
        let encoder = HAPWebRTCHEVCEncoder(
            width: Int(tier?.width ?? 1280), height: Int(tier?.height ?? 720),
            averageBitRate: Int(tier?.targetBitrateKbps ?? 768) * 1000,
            deliver: { frame in await managerBox.manager?.feedVideo(frame) }
        )
        self.encoder = encoder
        let manager = HAPWebRTCSessionManager(
            videoTiers: tiers,
            codec: .h265,
            transportFactory: {
                // Fall back to a recording transport if the socket cannot
                // bind (e.g. restricted address); sessions still negotiate.
                (try? HAPDTLSTransport(localAddress: localAddressProvider())) ?? HAPWebRTCNullTransport() as HAPWebRTCTransport
            },
            onKeyFrameRequested: { encoder.requestKeyFrame() }
        )
        managerBox.manager = manager
        self.manager = manager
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

    public func feedDecodedVideo(_ frame: DecodedVideoFrame) async {
        guard await manager.hasActiveSessions else {
            // Nobody is watching: release the encoder so it costs nothing and
            // the next view starts from a fresh timeline and keyframe.
            encoder.reset()
            return
        }
        encoder.enqueue(frame)
    }

    public func feedAudio(_ tap: AudioTapChunk) async {
        await manager.feedAudio(tap)
    }
}

/// Holder so the HEVC encoder's deliver closure can reach the session
/// manager, which is created after the encoder (it captures the encoder
/// for keyframe requests).
private final class WebRTCManagerBox: @unchecked Sendable {
    var manager: HAPWebRTCSessionManager?
}

/// Encodes decoded frames to HEVC at the offered tier for WebRTC sessions.
/// Mirrors `HAPMultiTierStreamer`'s transcode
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

    /// Forces the next encoded frame to be a keyframe (peer FIR/PLI).
    public func requestKeyFrame() {
        lock.withLock { transcoder }?.requestKeyFrame()
    }

    public func reset() {
        let old = lock.withLock {
            let old = transcoder
            transcoder = nil
            return old
        }
        old?.stop()
    }

    public func enqueue(_ frame: DecodedVideoFrame) {
        let encodeWidth = width, encodeHeight = height, encodeBitRate = averageBitRate
        guard let encoder = lock.withLock({ () -> HAPMultiTierTranscoder? in
            if transcoder == nil {
                transcoder = try? HAPMultiTierTranscoder(
                    width: encodeWidth, height: encodeHeight, framesPerSecond: 30,
                    averageBitRate: encodeBitRate, codec: .h265
                )
                if transcoder == nil {
                    Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit").error("WebRTC HEVC transcoder creation failed width=\(encodeWidth, privacy: .public) height=\(encodeHeight, privacy: .public)")
                }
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
