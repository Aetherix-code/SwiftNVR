import CoreMedia
import Foundation
import os

private let multiTierLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")

/// Per-camera handler for the multi-tier RTP stream management service (`00008031`).
///
/// Owns up to five concurrent `Setup Endpoints` sessions. Setup validates the
/// controller's SRTP keying material (suite 0 only, 16-byte key, 14-byte salt),
/// binds a `HAPUDPRTPTransport` for the controller address, and responds with the
/// accessory address/ports, the controller's SRTP keys echoed back, and freshly
/// generated distinct video/audio SSRCs. `RTP Streaming Control` Start creates or
/// reconfigures a `HAPMultiTierStreamer` for the session; End stops it and tears
/// the sockets down.
///
/// State: the handler tracks its own `streamingEnabled` (the `8041` characteristic
/// under `8031`) and `homeKitCameraActive`. `StatusActive` is
/// `streamingEnabled && homeKitCameraActive`. The delegate must call
/// `setCameraActive(_:)` whenever `HomeKitCameraActive` changes so this handler's
/// StatusActive stays in sync.
///
/// AppModel wiring (not done here): build one handler per 17.99 camera and pass
/// them to `HomeKitBridgeDelegate` as `multiTierHandlers:`, then fan the pipeline
/// taps out to the delegate's `feedMultiTierVideo` / `feedMultiTierDecoded` /
/// `feedMultiTierAudio` alongside the existing `feed1799*` calls.
public actor HAPMultiTierHandler {
    /// Maximum concurrent Setup Endpoints sessions per camera.
    public static let maximumSessions = 5

    public let cameraID: String
    public let sensorUUID: UUID
    public let videoTiers: [HKSV1799VideoStreamTier]
    public let audioTiers: [HKSV1799AudioStreamTier]
    public let videoCodec: HKSV1799VideoCodec

    private var streamingEnabled: Bool
    private var homeKitCameraActive: Bool
    private var sessions: [UUID: Session] = [:]
    private var lastSetupResponse: HKSV1799SetupEndpointsResponse?
    private var lastControlResponse: HKSV1799RTPStreamingControlResponse?
    private let nativeWidth: Int
    private let nativeHeight: Int
    /// Codec of the camera's native capture stream. Pass-through requires this
    /// to match the tier codec; otherwise decoded frames are transcoded.
    private let nativeCodec: HKSV1799VideoCodec
    private let localAddressProvider: @Sendable (HKSV1799EndpointAddress) -> String

    private struct Session {
        var request: HKSV1799SetupEndpointsRequest
        var response: HKSV1799SetupEndpointsResponse
        var transport: HAPUDPRTPTransport
        var videoKeys: HAPSRTPKeys
        var audioKeys: HAPSRTPKeys
        var controllerVideoKeys: HAPSRTPKeys
        var controllerAudioKeys: HAPSRTPKeys
        var streamer: HAPMultiTierStreamer?
        var started: Bool
        var videoTierID: UInt32?
        var audioTierID: UInt32?
        var transportClosed: Bool
    }

    public init(
        cameraID: String,
        videoTiers: [HAPCameraAccessoryBuilder.HKSV1799VideoTier],
        codec: HKSV1799VideoCodec,
        sensorUUID: UUID,
        nativeWidth: Int = 1920,
        nativeHeight: Int = 1080,
        streamingEnabled: Bool = true,
        homeKitCameraActive: Bool = true,
        localAddressProvider: @escaping @Sendable (HKSV1799EndpointAddress) -> String = HAPMultiTierHandler.defaultLocalAddress
    ) {
        self.cameraID = cameraID
        self.sensorUUID = sensorUUID
        self.videoCodec = codec
        self.nativeCodec = codec
        self.videoTiers = videoTiers.enumerated().map { index, tier in
            HKSV1799VideoStreamTier(
                id: UInt32(index + 1),
                quality: tier.quality,
                targetBitrateKbps: tier.averageBitrateKbps,
                width: tier.width,
                height: tier.height,
                frameRate: tier.frameRate
            )
        }
        self.audioTiers = HAPCameraAccessoryBuilder.hksv1799SupportedAudioStreamTiers().tiers
        self.nativeWidth = max(16, nativeWidth)
        self.nativeHeight = max(16, nativeHeight)
        self.streamingEnabled = streamingEnabled
        self.homeKitCameraActive = homeKitCameraActive
        self.localAddressProvider = localAddressProvider
    }

    /// Builds a handler from the accessory spec: tiers from
    /// `hksv1799SupportedVideoStreamTiers(spec:)`, native size from the first
    /// streaming resolution. Live tiers are always H.265; the native codec
    /// (from the spec's codec string) decides pass-through vs. transcode.
    public init(
        spec: HAPCameraAccessorySpec,
        sensorUUID: UUID,
        streamingEnabled: Bool = true,
        homeKitCameraActive: Bool = true,
        localAddressProvider: @escaping @Sendable (HKSV1799EndpointAddress) -> String = HAPMultiTierHandler.defaultLocalAddress
    ) {
        self.cameraID = spec.id
        self.sensorUUID = sensorUUID
        self.videoCodec = HAPCameraAccessoryBuilder.hksv1799LiveVideoCodec
        self.nativeCodec = HAPCameraAccessoryBuilder.hksv1799SourceVideoCodec(for: spec)
        self.videoTiers = HAPCameraAccessoryBuilder.hksv1799SupportedVideoStreamTiers(spec: spec).tiers
        self.audioTiers = HAPCameraAccessoryBuilder.hksv1799SupportedAudioStreamTiers().tiers
        let native = spec.streaming.resolutions.first ?? .hd1080p30
        self.nativeWidth = Int(native.width)
        self.nativeHeight = Int(native.height)
        self.streamingEnabled = streamingEnabled
        self.homeKitCameraActive = homeKitCameraActive
        self.localAddressProvider = localAddressProvider
    }

    /// `streamingEnabled && homeKitCameraActive`, the `StatusActive` value.
    public var statusActive: Bool { streamingEnabled && homeKitCameraActive }
    public var isStreamingEnabled: Bool { streamingEnabled }
    public var isHomeKitCameraActive: Bool { homeKitCameraActive }

    /// Records a `HomeKitCameraActive` change (called by the delegate). Returns
    /// StatusActive notifications for the delegate to apply when it changed.
    public func setCameraActive(_ active: Bool) -> [HKSV1799CharacteristicNotification] {
        guard homeKitCameraActive != active else { return [] }
        homeKitCameraActive = active
        return [
            HKSV1799CharacteristicNotification(
                serviceType: "8031",
                characteristicType: HAPCharacteristicType.statusActive,
                value: .bool(statusActive)
            ),
        ]
    }

    public func isStarted(sessionID: UUID) -> Bool { sessions[sessionID]?.started ?? false }

    public func activeVideoTier(sessionID: UUID) -> UInt32? { sessions[sessionID]?.videoTierID }

    /// Routes the camera's encoded video tap to every started session. In
    /// pass-through mode this drives the streamer; transcoded tiers use the
    /// decoded-frame tap instead.
    public func feedVideo(_ frame: EncodedVideoFrame) async {
        for session in sessions.values {
            if let streamer = session.streamer { await streamer.feedVideo(frame) }
        }
    }

    /// Routes a decoded camera frame to every started session's transcoder.
    public func feedDecodedVideo(_ frame: DecodedVideoFrame) async {
        for session in sessions.values {
            if let streamer = session.streamer { await streamer.feedDecodedVideo(frame) }
        }
    }

    /// Routes decoded PCM audio to every started session.
    public func feedAudio(_ tap: AudioTapChunk) async {
        for session in sessions.values {
            if let streamer = session.streamer { await streamer.feedAudio(tap) }
        }
    }

    /// Tears down every session (bridge shutdown / pipeline restart).
    public func shutdown() async {
        for session in sessions.values {
            if let streamer = session.streamer { await streamer.stop() }
            session.transport.close()
        }
        sessions.removeAll()
    }

    // MARK: - Reads

    public func handleRead(serviceType: String, characteristic: HAPCharacteristic) -> HAPCharacteristicReadResult {
        guard serviceType == "8031" else { return .failure(.unableToCommunicate) }
        switch characteristic.type {
        case "8041":
            return .success(.bool(streamingEnabled))
        case HAPCharacteristicType.statusActive:
            let active = statusActive
            multiTierLog.notice("MultiTier StatusActive camera=\(self.cameraID, privacy: .public) value=\(active, privacy: .public) streamingEnabled=\(self.streamingEnabled, privacy: .public) homeKitCameraActive=\(self.homeKitCameraActive, privacy: .public)")
            return .success(.bool(active))
        case "8043":
            return .success(.tlv8(HKSV1799SupportedVideoStreamTiers(
                codec: videoCodec, payloadType: HKSV1799Identifiers.videoPayloadType, tiers: videoTiers
            ).encoded))
        case "8044":
            return .success(.tlv8(HKSV1799SupportedAudioStreamTiers(
                codec: .opus, payloadType: HKSV1799Identifiers.audioPayloadType, tiers: audioTiers
            ).encoded))
        case HAPCharacteristicType.supportedRTPConfiguration:
            return .success(.tlv8(HAPCameraAccessoryBuilder.hksv1799SupportedRTPConfiguration()))
        case HAPCharacteristicType.setupEndpoints:
            // Before any Setup Endpoints write there is no response yet: read
            // as null, not an error TLV (hubs treat an error here as a broken
            // service and fall back to the classic stream service).
            guard let lastSetupResponse else { return .successNull }
            return .success(.tlv8(lastSetupResponse.encoded))
        case "8045":
            guard let lastControlResponse else { return .successNull }
            return .success(.tlv8(lastControlResponse.encoded))
        case "805B":
            return .success(.data(HAPUUIDBytes.data(from: sensorUUID)))
        default:
            return .failure(.unableToCommunicate)
        }
    }

    // MARK: - Writes

    public func handleWrite(serviceType: String, characteristic: HAPCharacteristic, value: HAPCharacteristicValue?, responseRequested: Bool) async -> HKSV1799WriteOutcome {
        guard serviceType == "8031" else { return .failure(.unableToCommunicate) }
        switch characteristic.type {
        case "8041":
            guard let enabled = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            streamingEnabled = enabled
            return .success(notifications: [
                HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .bool(enabled)),
                HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: HAPCharacteristicType.statusActive, value: .bool(statusActive)),
            ])
        case HAPCharacteristicType.setupEndpoints:
            return await handleSetupEndpoints(value)
        case "8045":
            return await handleRTPStreamingControl(value)
        default:
            return .failure(.unableToCommunicate)
        }
    }

    private func handleSetupEndpoints(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value,
              let request = try? HKSV1799SetupEndpointsRequest(tlv: data) else {
            multiTierLog.notice("MultiTier SetupEndpoints parse failed camera=\(self.cameraID, privacy: .public) value=\(String(describing: value), privacy: .public)")
            return .failure(.invalidValueInRequest)
        }
        multiTierLog.notice("MultiTier SetupEndpoints camera=\(self.cameraID, privacy: .public) session=\(request.sessionID.uuidString, privacy: .public) endpoint=\(request.endpointAddress.address, privacy: .public):\(request.endpointAddress.videoPort, privacy: .public)/\(request.endpointAddress.audioPort, privacy: .public)")
        guard Self.isValidKeyingMaterial(request.videoSRTP), Self.isValidKeyingMaterial(request.audioSRTP) else {
            let failure = HKSV1799SetupEndpointsResponse.failure(sessionID: request.sessionID, status: .error)
            lastSetupResponse = failure
            return .success(.tlv8(failure.encoded))
        }
        if let previous = sessions.removeValue(forKey: request.sessionID) {
            if let streamer = previous.streamer { await streamer.stop() }
            previous.transport.close()
        }
        guard sessions.count < Self.maximumSessions else {
            let busy = HKSV1799SetupEndpointsResponse.failure(sessionID: request.sessionID, status: .busy)
            lastSetupResponse = busy
            return .success(.tlv8(busy.encoded))
        }
        let videoKeys: HAPSRTPKeys
        let audioKeys: HAPSRTPKeys
        do {
            videoKeys = try HAPSRTPKeys(masterKey: request.videoSRTP.masterKey, masterSalt: request.videoSRTP.masterSalt)
            audioKeys = try HAPSRTPKeys(masterKey: request.audioSRTP.masterKey, masterSalt: request.audioSRTP.masterSalt)
        } catch {
            let failure = HKSV1799SetupEndpointsResponse.failure(sessionID: request.sessionID, status: .error)
            lastSetupResponse = failure
            return .success(.tlv8(failure.encoded))
        }
        let localAddress = localAddressProvider(request.endpointAddress)
        let transport: HAPUDPRTPTransport
        do {
            transport = try HAPUDPRTPTransport(
                address: request.endpointAddress.address,
                videoPort: request.endpointAddress.videoPort,
                audioPort: request.endpointAddress.audioPort,
                ipVersion: request.endpointAddress.isIPv6 ? .ipv6 : .ipv4,
                localAddress: localAddress
            )
        } catch {
            let failure = HKSV1799SetupEndpointsResponse.failure(sessionID: request.sessionID, status: .error)
            lastSetupResponse = failure
            return .success(.tlv8(failure.encoded))
        }
        let videoSSRC = randomSSRC(excluding: usedSSRCs())
        let audioSSRC = randomSSRC(excluding: usedSSRCs().union([videoSSRC]))
        let response = HKSV1799SetupEndpointsResponse(
            sessionID: request.sessionID,
            status: .success,
            endpointAddress: HKSV1799EndpointAddress(
                isIPv6: request.endpointAddress.isIPv6,
                address: localAddress,
                videoPort: transport.localVideoPort,
                audioPort: transport.localAudioPort
            ),
            videoSRTP: request.videoSRTP,
            audioSRTP: request.audioSRTP,
            videoSSRC: videoSSRC,
            audioSSRC: audioSSRC
        )
        sessions[request.sessionID] = Session(
            request: request,
            response: response,
            transport: transport,
            videoKeys: videoKeys,
            audioKeys: audioKeys,
            controllerVideoKeys: videoKeys,
            controllerAudioKeys: audioKeys,
            streamer: nil,
            started: false,
            videoTierID: nil,
            audioTierID: nil,
            transportClosed: false
        )
        lastSetupResponse = response
        return .success(.tlv8(response.encoded))
    }

    private func handleRTPStreamingControl(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        let payload: Data?
        if case .tlv8(let data)? = value { payload = data } else { payload = nil }
        guard let data = payload, let command = try? HKSV1799RTPStreamingControlCommand(tlv: data) else {
            multiTierLog.notice("MultiTier RTPStreamingControl parse failed camera=\(self.cameraID, privacy: .public) hex=\(payload?.map { String(format: "%02x", $0) }.joined(separator: " ") ?? "<non-tlv8>", privacy: .public)")
            return .failure(.invalidValueInRequest)
        }
        multiTierLog.notice("MultiTier RTPStreamingControl camera=\(self.cameraID, privacy: .public) session=\(command.sessionID.uuidString, privacy: .public) command=\(command.command.rawValue, privacy: .public) videoTier=\(String(describing: command.videoTier), privacy: .public) audioTier=\(String(describing: command.audioTier), privacy: .public)")
        guard var session = sessions[command.sessionID] else {
            let response = HKSV1799RTPStreamingControlResponse(sessionID: command.sessionID, status: .unknownSession)
            lastControlResponse = response
            return .success(.tlv8(response.encoded))
        }
        switch command.command {
        case .start:
            guard let videoTierID = command.videoTier,
                  let tier = videoTiers.first(where: { $0.id == videoTierID }) else {
                return controlResponse(for: command.sessionID, status: .error)
            }
            var audioTier: HKSV1799AudioStreamTier?
            if let audioTierID = command.audioTier {
                guard let found = audioTiers.first(where: { $0.id == audioTierID }) else {
                    return controlResponse(for: command.sessionID, status: .error)
                }
                audioTier = found
            }
            if let streamer = session.streamer {
                await streamer.reconfigure(videoTier: tier, audioTier: audioTier)
                session.videoTierID = videoTierID
                session.audioTierID = audioTier?.id
                sessions[command.sessionID] = session
                return controlResponse(for: command.sessionID, status: .success)
            }
            guard !session.transportClosed else {
                return controlResponse(for: command.sessionID, status: .error)
            }
            let streamer = HAPMultiTierStreamer(
                configuration: HAPMultiTierStreamerConfiguration(
                    videoTier: tier,
                    audioTier: audioTier,
                    codec: videoCodec,
                    nativeWidth: nativeWidth,
                    nativeHeight: nativeHeight,
                    nativeCodec: nativeCodec,
                    videoSSRC: session.response.videoSSRC ?? randomSSRC(excluding: usedSSRCs()),
                    audioSSRC: session.response.audioSSRC ?? randomSSRC(excluding: usedSSRCs()),
                    closeTransportOnStop: true
                ),
                videoSRTPKeys: session.videoKeys,
                audioSRTPKeys: session.audioKeys,
                transport: session.transport,
                controllerVideoSRTPKeys: session.controllerVideoKeys,
                controllerAudioSRTPKeys: session.controllerAudioKeys
            )
            session.transport.setRTCPHandler { datagram, channel in
                Task { await streamer.handleRTCP(datagram, channel: channel) }
            }
            session.streamer = streamer
            session.started = true
            session.videoTierID = videoTierID
            session.audioTierID = audioTier?.id
            sessions[command.sessionID] = session
            return controlResponse(for: command.sessionID, status: .success)
        case .end:
            guard let streamer = session.streamer else {
                return controlResponse(for: command.sessionID, status: .noSuchStream)
            }
            await streamer.stop()
            session.streamer = nil
            session.started = false
            session.transportClosed = true
            sessions[command.sessionID] = session
            return controlResponse(for: command.sessionID, status: .success)
        case .unknownValue:
            return .failure(.invalidValueInRequest)
        }
    }

    private func controlResponse(for sessionID: UUID, status: HKSV1799RTPStreamingStatus) -> HKSV1799WriteOutcome {
        let response = HKSV1799RTPStreamingControlResponse(sessionID: sessionID, status: status)
        lastControlResponse = response
        return .success(.tlv8(response.encoded))
    }

    private func usedSSRCs() -> Set<UInt32> {
        Set(sessions.values.flatMap { session in
            [session.response.videoSSRC, session.response.audioSSRC].compactMap { $0 }
        })
    }

    private func randomSSRC(excluding used: Set<UInt32>) -> UInt32 {
        while true {
            let candidate = UInt32.random(in: 1..<0x7FFF_FFFF)
            if !used.contains(candidate) { return candidate }
        }
    }

    private static func isValidKeyingMaterial(_ material: HKSV1799SRTPKeyingMaterial) -> Bool {
        material.suite == .aesCM128HMACSHA180
            && material.masterKey.count == HAPSRTPKeys.masterKeyLength
            && material.masterSalt.count == HAPSRTPKeys.masterSaltLength
    }

    private static func boolValue(_ value: HAPCharacteristicValue?) -> Bool? {
        switch value {
        case .bool(let flag): return flag
        case .uint(let raw) where raw == 0 || raw == 1: return raw == 1
        case .int(let raw) where raw == 0 || raw == 1: return raw == 1
        default: return nil
        }
    }

    /// Picks the local address the system routes to the controller (mirroring the
    /// classic `SetupEndpoints` path): routing lookup first, then same-/24 IPv4,
    /// then the first local address, then the controller address itself.
    public static func defaultLocalAddress(_ endpoint: HKSV1799EndpointAddress) -> String {
        let ipVersion: HAPLegacyIPVersion = endpoint.isIPv6 ? .ipv6 : .ipv4
        if let routed = HAPNetwork.routedLocalAddress(to: endpoint.address, port: endpoint.videoPort, ipVersion: ipVersion) {
            return routed
        }
        switch ipVersion {
        case .ipv4:
            let candidates = HAPNetwork.localIPv4Addresses()
            if let peerPrefix = ipv4Prefix24(endpoint.address),
               let match = candidates.first(where: { ipv4Prefix24($0) == peerPrefix }) {
                return match
            }
            return candidates.first ?? endpoint.address
        case .ipv6:
            return HAPNetwork.localIPv6Addresses().first ?? endpoint.address
        }
    }

    private static func ipv4Prefix24(_ address: String) -> String? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        return parts.prefix(3).joined(separator: ".")
    }
}
