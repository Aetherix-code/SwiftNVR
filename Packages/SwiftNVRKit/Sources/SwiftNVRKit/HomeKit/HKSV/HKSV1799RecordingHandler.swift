import CoreMedia
import Foundation

/// One characteristic notification the bridge delegate should apply (override + push)
/// after a 17.99 handler operation. The delegate resolves `(serviceType,
/// characteristicType)` to an iid through the accessory database.
public struct HKSV1799CharacteristicNotification: Sendable, Equatable {
    public let serviceType: String
    public let characteristicType: String
    public let value: HAPCharacteristicValue

    public init(serviceType: String, characteristicType: String, value: HAPCharacteristicValue) {
        self.serviceType = serviceType
        self.characteristicType = characteristicType
        self.value = value
    }
}

/// Result of a 17.99 characteristic write: the HAP outcome plus notifications the
/// delegate should apply so subsequent reads and other controllers stay in sync.
public struct HKSV1799WriteOutcome: Sendable {
    public let result: HAPCharacteristicWriteResult
    public let notifications: [HKSV1799CharacteristicNotification]

    public init(result: HAPCharacteristicWriteResult, notifications: [HKSV1799CharacteristicNotification] = []) {
        self.result = result
        self.notifications = notifications
    }

    public static func success(_ value: HAPCharacteristicValue? = nil, notifications: [HKSV1799CharacteristicNotification] = []) -> HKSV1799WriteOutcome {
        HKSV1799WriteOutcome(result: .success(value), notifications: notifications)
    }

    public static func failure(_ status: HAPStatus) -> HKSV1799WriteOutcome {
        HKSV1799WriteOutcome(result: .failure(status))
    }
}

/// Weak indirection so the buffer's publish closure can call back into its handler
/// without a buffer <-> handler retain cycle.
private final class HKSV1799PublishShim: @unchecked Sendable {
    weak var handler: HKSV1799RecordingHandler?
}

/// Per-camera HKSV 17.99 recording state machine, driven by the bridge delegate's
/// `(aid, iid)` characteristic dispatch (resolved to `(serviceType,
/// characteristicType)` by the delegate). Owns the encoded pre-buffer, ingest
/// credential provisioning, publishing-point/key/CSR state, zones and the
/// motion/streaming/active toggles.
///
/// Publishing: the buffer never does HTTP. The handler supplies the buffer's
/// publish closure and performs the CMAF ingest itself in `publish(sessionID:clip:)`.
/// Buffer Upload `start`/`stop` values are NTP seconds (seconds since 1900);
/// they are mapped onto the buffer's monotonic clock by anchoring on the
/// buffer's latest presentation time and the current wall-clock NTP time.
public actor HKSV1799RecordingHandler {
    public let cameraID: String
    public let sensorUUID: UUID

    private let credentials: any HKSVIngestCredentialsStore
    private let videoWidth: Int
    private let videoHeight: Int
    private let shim = HKSV1799PublishShim()

    private var buffer: HKSVBufferManager?
    private var audioEncoder: HAPAudioEncoder?
    /// True once the first encoded (Opus/AAC pass-through) audio frame arrived.
    /// While false, decoded PCM is re-encoded to Opus as a fallback (G.711
    /// cameras); once true, the PCM→Opus path is skipped for this camera.
    private var encodedAudioSeen = false
    /// Audio codec captured from the first encoded frame, before the buffer
    /// exists. `ensureBuffer` builds the buffer's audio track from it when
    /// the first keyframe arrives.
    private var pendingAudioInfo: CameraAudioCodecInfo?

    private var homeKitCameraActive = true
    private var motionEnabled = true
    private var streamingEnabled = true
    private var recordingActive = false
    private var recordingAudioActive = true
    private var motionActive = false
    private var zonesActive = true
    private var zones = HKSV1799CameraZones(zones: [])
    private var currentKeyID: UInt64?
    private var certificateNeedsUpdate = true

    public init(
        cameraID: String,
        credentials: any HKSVIngestCredentialsStore,
        sensorUUID: UUID,
        videoWidth: Int = 1920,
        videoHeight: Int = 1080,
        homeKitCameraActive: Bool = true,
        recordingActive: Bool = false,
        recordingAudioActive: Bool = true
    ) {
        self.homeKitCameraActive = homeKitCameraActive
        self.recordingActive = recordingActive
        self.recordingAudioActive = recordingAudioActive
        self.cameraID = cameraID
        self.credentials = credentials
        self.sensorUUID = sensorUUID
        self.videoWidth = max(16, videoWidth)
        self.videoHeight = max(16, videoHeight)
        self.shim.handler = self
    }

    /// The lazily created buffer, once a keyframe carrying parameter sets arrived.
    public var bufferManager: HKSVBufferManager? { buffer }

    public var isRecordingActive: Bool { recordingActive }
    public var isHomeKitCameraActive: Bool { homeKitCameraActive }

    /// Current motion zones as last written by the hub: the zones-service
    /// `Active` flag and the Camera Zones (`8022`) value. Callers that gate
    /// detection-driven motion build a `MotionZoneFilter` from this snapshot.
    public func currentMotionZones() async -> (active: Bool, zones: HKSV1799CameraZones) {
        (active: zonesActive, zones: zones)
    }

    // MARK: - Feeds

    /// Feeds one encoded video access unit from the camera pipeline. The buffer is
    /// created on the first access unit carrying parameter sets (its track
    /// configuration embeds them); frames before that are dropped.
    public func feedVideo(_ frame: EncodedVideoFrame) async {
        if buffer == nil, frame.containsParameterSets {
            ensureBuffer(from: frame)
        }
        guard let buffer else { return }
        let codec: HKSVBufferVideoCodec = frame.codec == .hevc ? .hevc : .h264
        await buffer.appendVideo(frame, codec: codec)
    }

    /// Feeds one raw encoded audio packet (Opus or AAC) from the pipeline's
    /// encoded-audio tap, preferring pass-through over decode+re-encode.
    /// The first frame records the camera's audio codec so the buffer's
    /// audio track is built from it (see `ensureBuffer`); frames arriving
    /// before the buffer exists are dropped, as with the PCM path, but the
    /// codec record is kept. Frames whose codec does not match the audio
    /// track fixed at buffer creation are dropped.
    public func feedEncodedAudio(_ frame: EncodedAudioFrame) async {
        encodedAudioSeen = true
        if pendingAudioInfo == nil {
            pendingAudioInfo = Self.audioInfo(from: frame)
        }
        guard let buffer else { return }
        guard Self.audioTrackMatches(buffer.audioTrack, frame.codec) else { return }
        await buffer.appendEncodedAudio(frame)
    }

    /// Feeds one decoded PCM audio tap: re-encoded to Opus (the only 17.99 audio
    /// codec) and appended to the buffer when it exists. Skipped once encoded
    /// pass-through audio has arrived for this camera, so Opus/AAC cameras are
    /// never decode+re-encoded; G.711 cameras (no encoded frames) keep this
    /// fallback.
    public func feedAudio(_ tap: AudioTapChunk) async {
        guard !encodedAudioSeen, buffer != nil else { return }
        if audioEncoder == nil {
            audioEncoder = HAPAudioEncoder(codec: .opus, sampleRate: 16_000, channels: 1, bitrate: 24_000)
        }
        guard let encoder = audioEncoder, let buffer else { return }
        guard let frames = try? encoder.encode(tap.chunk, timestamp: tap.timestamp) else { return }
        for frame in frames {
            let pts = frame.timestamp ?? tap.timestamp
            let duration = CMTime(seconds: Double(frame.frameCount) / Double(max(1, frame.sampleRate)), preferredTimescale: 90_000)
            await buffer.appendAudio(data: frame.data, pts: pts, duration: duration)
        }
    }

    /// Records a motion state change: buffer event plus MotionDetected / sequence
    /// notifications for the delegate to apply.
    public func setMotion(active: Bool) async -> [HKSV1799CharacteristicNotification] {
        guard motionActive != active else { return [] }
        motionActive = active
        await buffer?.recordMotion(active: active)
        var notifications = [
            HKSV1799CharacteristicNotification(serviceType: HAPServiceType.motionSensor, characteristicType: HAPCharacteristicType.motionDetected, value: .bool(active)),
        ]
        if let sequence = await buffer?.currentSequenceNumber {
            notifications.append(HKSV1799CharacteristicNotification(serviceType: "8000", characteristicType: "8015", value: .uint(UInt64(sequence))))
        }
        return notifications
    }

    // MARK: - Reads

    public func handleRead(serviceType: String, characteristic: HAPCharacteristic) async -> HAPCharacteristicReadResult {
        switch (serviceType, characteristic.type) {
        case (HAPServiceType.motionSensor, HAPCharacteristicType.motionDetected):
            return .success(.bool(motionActive))
        case (HAPServiceType.motionSensor, HAPCharacteristicType.statusActive):
            return .success(.bool(homeKitCameraActive))
        case (HAPServiceType.motionSensor, "8087"):
            return .success(.bool(motionEnabled))
        case (HAPServiceType.cameraOperatingMode, HAPCharacteristicType.homeKitCameraActive),
             (HAPServiceType.cameraGlobalOperatingMode, HAPCharacteristicType.homeKitCameraActive):
            return .success(.uint(homeKitCameraActive ? 1 : 0))
        case (HAPServiceType.cameraGlobalOperatingMode, "8041"):
            return .success(.bool(streamingEnabled))
        case (HAPServiceType.cameraRecordingManagement, HAPCharacteristicType.active):
            return .success(.uint(recordingActive ? 1 : 0))
        case (HAPServiceType.cameraRecordingManagement, HAPCharacteristicType.recordingAudioActive):
            return .success(.uint(recordingAudioActive ? 1 : 0))
        case ("8021", HAPCharacteristicType.active):
            return .success(.uint(zonesActive ? 1 : 0))
        case ("8021", "8022"):
            return .success(.tlv8(zones.encoded))
        case ("8000", "8015"):
            return .success(.uint(UInt64(await buffer?.currentSequenceNumber ?? 0)))
        case ("8000", "8016"):
            guard let record = try? await credentials.load(cameraID: cameraID), let url = record.publishingPointURL else {
                return .success(.tlv8(Data()))
            }
            return .success(.tlv8(HKSV1799CameraRecordingPublishingPoint(
                url: url,
                serverCACertificates: record.publishingPointServerCACertificates.map { HKSV1799ServerCACertificate(certificate: $0) }
            ).encoded))
        case ("8050", "8052"):
            var keyID = currentKeyID
            if keyID == nil {
                keyID = try? await credentials.currentKeyID(cameraID: cameraID)
            }
            guard let keyID else {
                return .success(.tlv8(Data()))
            }
            return .success(.tlv8(HKSV1799CameraKeyID(keyID: keyID).encoded))
        case ("8080", "8083"):
            return .success(.tlv8(HKSV1799CameraClientCertificateStatus(needsUpdate: certificateNeedsUpdate).encoded))
        case ("8033", "8041"):
            return .success(.bool(streamingEnabled))
        case ("8033", "805B"):
            return .success(.data(HKSV1799PlainCharacteristics.encodeSensorUUID(sensorUUID)))
        // Command characteristics carry no readable state; reads return null.
        case ("8000", "8013"), ("8000", "8014"), ("8000", "8017"),
             ("8050", "8051"), ("8080", "8081"), ("8080", "8082"):
            return .successNull
        default:
            return .failure(.unableToCommunicate)
        }
    }

    // MARK: - Writes

    public func handleWrite(serviceType: String, characteristic: HAPCharacteristic, value: HAPCharacteristicValue?, responseRequested: Bool) async -> HKSV1799WriteOutcome {
        switch (serviceType, characteristic.type) {
        case ("8000", "8013"):
            return await handleBufferUpload(value)
        case ("8000", "8014"):
            return await handleBufferEvent(value, responseRequested: responseRequested)
        case ("8000", "8016"):
            return await handlePublishingPoint(value)
        case ("8000", "8017"):
            return handleBufferActivity(value)
        case ("8050", "8051"):
            return await handleCameraKey(value)
        case ("8080", "8081"):
            return await handleCSR(value, responseRequested: responseRequested)
        case ("8080", "8082"):
            return await handleClientCertificate(value)
        case (HAPServiceType.motionSensor, "8087"):
            guard let enabled = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            motionEnabled = enabled
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .bool(enabled))])
        case (HAPServiceType.cameraOperatingMode, HAPCharacteristicType.homeKitCameraActive),
             (HAPServiceType.cameraGlobalOperatingMode, HAPCharacteristicType.homeKitCameraActive):
            guard let active = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            homeKitCameraActive = active
            return .success(notifications: [
                HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .uint(active ? 1 : 0)),
                HKSV1799CharacteristicNotification(serviceType: HAPServiceType.motionSensor, characteristicType: HAPCharacteristicType.statusActive, value: .bool(active)),
            ])
        case (HAPServiceType.cameraGlobalOperatingMode, "8041"):
            guard let enabled = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            streamingEnabled = enabled
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .bool(enabled))])
        case (HAPServiceType.cameraRecordingManagement, HAPCharacteristicType.active):
            guard let active = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            recordingActive = active
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .uint(active ? 1 : 0))])
        case (HAPServiceType.cameraRecordingManagement, HAPCharacteristicType.recordingAudioActive):
            guard let enabled = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            recordingAudioActive = enabled
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .uint(enabled ? 1 : 0))])
        case ("8021", HAPCharacteristicType.active):
            guard let active = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            zonesActive = active
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .uint(active ? 1 : 0))])
        case ("8021", "8022"):
            guard case .tlv8(let data)? = value, let decoded = try? HKSV1799CameraZones(tlv: data) else { return .failure(.invalidValueInRequest) }
            zones = decoded
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .tlv8(data))])
        case ("8033", "8041"):
            guard let enabled = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            streamingEnabled = enabled
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .bool(enabled))])
        default:
            return .failure(.unableToCommunicate)
        }
    }

    // MARK: - Buffer management

    /// Maps a hub timestamp (NTP seconds since 1900) onto the buffer's monotonic
    /// presentation clock, anchored on the buffer's latest frame and the current
    /// wall-clock NTP time. Small values (< 1e8) are treated as already-monotonic
    /// seconds (local tests / synthetic controllers). Returns nil when no anchor
    /// frame exists yet, letting the buffer fall back to its full ring.
    static func hubTimeToBufferTime(_ value: UInt64, latest: CMTime?) -> CMTime? {
        if value < 100_000_000 {
            return CMTime(seconds: TimeInterval(value), preferredTimescale: 90_000)
        }
        guard let latest, latest.isValid else { return nil }
        let ntpNow = Date().timeIntervalSince1970 + 2_208_988_800
        let offset = TimeInterval(value) - ntpNow
        return CMTimeAdd(latest, CMTime(seconds: offset, preferredTimescale: 90_000))
    }

    private func handleBufferUpload(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let command = try? HKSV1799BufferUploadCommand(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        // Inactive-recording guard: uploads only make sense while recording is armed.
        guard recordingActive, homeKitCameraActive else { return .failure(.insufficientAuthorization) }
        guard let buffer else { return .failure(.unableToCommunicate) }
        switch command.command {
        case .start, .startAndStop:
            await buffer.recordSessionStart(sessionID: command.sessionID)
            let latest = await buffer.latestPresentationTime
            let start = command.start.flatMap { Self.hubTimeToBufferTime($0, latest: latest) }
            let end = command.stop.flatMap { Self.hubTimeToBufferTime($0, latest: latest) }
            // Snapshot clip immediately from the ring; the publish closure does the HTTP.
            _ = try? await buffer.publishClip(sessionID: command.sessionID, start: start, end: end)
            return .success(.tlv8(HKSV1799BufferUploadResponse(clipID: command.sessionID).encoded))
        case .stop:
            await buffer.recordSessionStop(sessionID: command.sessionID)
            // Clip was already published at Start; Stop finalises and returns it.
            return .success(.tlv8(HKSV1799BufferUploadResponse(clipID: command.sessionID).encoded))
        case .unknownValue:
            return .failure(.invalidValueInRequest)
        }
    }

    private func handleBufferEvent(_ value: HAPCharacteristicValue?, responseRequested: Bool) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let command = try? HKSV1799BufferEventCommand(tlv: data), let buffer else {
            return .failure(.invalidValueInRequest)
        }
        switch command.command {
        case .query:
            let events = await buffer.query(after: command.sequenceNumber, limit: command.limit)
            return .success(.tlv8(HKSV1799BufferEventResponse(events: events).encoded))
        case .acknowledge:
            await buffer.acknowledge(through: command.sequenceNumber)
            return .success(.tlv8(HKSV1799BufferEventResponse(events: []).encoded))
        case .unknownValue:
            return .failure(.invalidValueInRequest)
        }
    }

    private func handleBufferActivity(_ value: HAPCharacteristicValue?) -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, (try? HKSV1799BufferActivityCommand(tlv: data)) != nil else {
            return .failure(.invalidValueInRequest)
        }
        // Advisory only in v1: the ring always collects; activity windows do not gate it.
        return .success()
    }

    // MARK: - Provisioning

    private func handlePublishingPoint(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let point = try? HKSV1799CameraRecordingPublishingPoint(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        do {
            var record = try await ensureCredentials()
            record.publishingPointURL = point.url
            record.publishingPointServerCACertificates = point.serverCACertificates.map(\.certificate)
            try await credentials.save(cameraID: cameraID, record: record)
            return .success()
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func handleCameraKey(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let key = try? HKSV1799CameraKey(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        do {
            _ = try await ensureCredentials()
            try await credentials.setKey(cameraID: cameraID, key: key.key, keyNumber: key.keyNumber)
            currentKeyID = key.keyNumber
            return .success(notifications: [
                HKSV1799CharacteristicNotification(serviceType: "8050", characteristicType: "8052", value: .tlv8(HKSV1799CameraKeyID(keyID: key.keyNumber).encoded)),
            ])
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func handleCSR(_ value: HAPCharacteristicValue?, responseRequested: Bool) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let request = try? HKSV1799CameraClientCSRRequest(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        do {
            let record = try await ensureCredentials()
            let keyMaterial = try HKSVIngestKeyMaterial.restore(privateKeyDER: record.privateKeyDER, publicKeySPKIDER: record.publicKeySPKIDER)
            let csr = try keyMaterial.makeCSR()
            let signature = try keyMaterial.signNonce(request.nonce)
            return .success(.tlv8(HKSV1799CameraClientCSRResponse(csr: csr, nonceSignature: signature).encoded))
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func handleClientCertificate(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let certificate = try? HKSV1799CameraClientCertificate(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        do {
            var record = try await ensureCredentials()
            record.clientCertificateDER = certificate.clientCertificate
            record.caDER = certificate.ca
            try await credentials.save(cameraID: cameraID, record: record)
            certificateNeedsUpdate = false
            return .success(notifications: [
                HKSV1799CharacteristicNotification(serviceType: "8080", characteristicType: "8083", value: .tlv8(HKSV1799CameraClientCertificateStatus(needsUpdate: false).encoded)),
            ])
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func ensureCredentials() async throws -> HKSVIngestCredentialRecord {
        if let record = try await credentials.load(cameraID: cameraID) {
            certificateNeedsUpdate = record.needsUpdate
            if let keyID = record.currentKeyID { currentKeyID = keyID }
            return record
        }
        let keyMaterial = try HKSVIngestKeyMaterial.generate()
        let record = HKSVIngestCredentialRecord(keyMaterial: keyMaterial)
        try await credentials.save(cameraID: cameraID, record: record)
        certificateNeedsUpdate = true
        return record
    }

    // MARK: - Publishing

    /// Publishes one built clip through `CMAFIngestClient`, recording ingest errors
    /// as buffer events. `http://` publishing points bypass mTLS identity
    /// presentation (as in go2rtc); `https` without a client certificate fails
    /// locally with CMAF error code 3 instead of attempting a doomed handshake.
    /// CENC parameters for the credentials store's current key, or nil
    /// when no usable key exists. A key counts as usable when it is at
    /// least 16 bytes (only the first 16 bytes are used, for AES-128)
    /// and a key number is recorded. The KID is the key number as a
    /// 16-byte big-endian value (`MP4Encryption.keyID(forKeyNumber:)`),
    /// so the same key number always maps to the same KID. Never
    /// throws: publishing must fall back to clear rather than fail for
    /// a missing or short key.
    static func encryption(from record: HKSVIngestCredentialRecord) -> MP4Encryption? {
        guard let keyNumber = record.currentKeyID, let key = record.currentKey(), key.count >= 16 else {
            return nil
        }
        return MP4Encryption(
            key: Data(key.prefix(16)),
            keyID: MP4Encryption.keyID(forKeyNumber: keyNumber),
            ivSize: 8
        )
    }

    public func publish(sessionID: UInt64, clip: CMAFClip) async {
        guard let buffer else { return }
        guard let record = try? await credentials.load(cameraID: cameraID),
              let urlString = record.publishingPointURL, let url = URL(string: urlString) else {
            await buffer.recordCMAFError(sessionID: sessionID, code: CMAFIngestError.invalidURL.code)
            return
        }
        // The buffer builds clear clips (it has no encryption seam), so
        // encrypt here when a usable key exists. Any failure — missing
        // or short key, unrecognised clip shape — publishes the clear
        // clip instead of failing the upload.
        let publishClip: CMAFClip
        if let encryption = Self.encryption(from: record) {
            publishClip = (try? FragmentedMP4Muxer.encryptClip(clip, encryption: encryption)) ?? clip
        } else {
            publishClip = clip
        }
        let client: CMAFIngestClient
        if url.scheme?.lowercased() == "https" {
            guard let clientCertificateDER = record.clientCertificateDER, let caDER = record.caDER else {
                await buffer.recordCMAFError(sessionID: sessionID, code: 3)
                return
            }
            guard let keyMaterial = try? HKSVIngestKeyMaterial.restore(privateKeyDER: record.privateKeyDER, publicKeySPKIDER: record.publicKeySPKIDER),
                  let tlsMaterial = try? keyMaterial.makeTLSMaterial(
                      clientCertificateDER: clientCertificateDER,
                      caDER: caDER,
                      serverCACertificates: record.publishingPointServerCACertificates
                  ) else {
                await buffer.recordCMAFError(sessionID: sessionID, code: CMAFIngestError.tlsHandshakeFailed.code)
                return
            }
            client = CMAFIngestClient(baseURL: url, tlsMaterial: CMAFIngestTLSMaterial(identity: tlsMaterial.identity, serverCACertificates: tlsMaterial.serverCACertificates))
        } else {
            client = CMAFIngestClient(baseURL: url)
        }
        do {
            try await client.publish(sessionID: sessionID, initSegment: publishClip.initSegment, segments: publishClip.mediaSegments)
        } catch let error as CMAFIngestError {
            await buffer.recordCMAFError(sessionID: sessionID, error: error)
        } catch {
            await buffer.recordCMAFError(sessionID: sessionID, error: CMAFIngestError.from(error))
        }
    }

    // MARK: - Buffer construction

    private func ensureBuffer(from frame: EncodedVideoFrame) {
        let videoTrack: MP4TrackConfiguration
        switch frame.codec {
        case .h264:
            let sps = frame.nalUnits.filter { EncodedVideoFrame.isParameterSet($0, codec: .h264) && EncodedVideoFrame.nalType(of: $0, codec: .h264) == 7 }
            let pps = frame.nalUnits.filter { EncodedVideoFrame.isParameterSet($0, codec: .h264) && EncodedVideoFrame.nalType(of: $0, codec: .h264) == 8 }
            guard let spsData = sps.first, let ppsData = pps.first else { return }
            videoTrack = .h264(parameterSets: H264ParameterSets(sps: spsData, pps: ppsData), width: videoWidth, height: videoHeight)
        case .hevc:
            guard let parameterSets = try? HEVCParameterSets(nalUnits: frame.nalUnits) else { return }
            videoTrack = .hevc(parameterSets: parameterSets, width: videoWidth, height: videoHeight)
        }
        let publishShim = shim
        buffer = HKSVBufferManager(
            videoTrack: videoTrack,
            audioTrack: Self.audioTrack(from: pendingAudioInfo),
            publish: { sessionID, clip in
                await publishShim.handler?.publish(sessionID: sessionID, clip: clip)
            }
        )
    }

    /// Buffer audio track for the camera's native audio codec: Opus at 48 kHz
    /// (the Opus RTP clock) or AAC with its AudioSpecificConfig. Falls back to
    /// the PCM→Opus track (16 kHz mono) when no encoded audio was seen before
    /// buffer creation — the G.711 path, which only ever feeds `feedAudio`.
    private static func audioTrack(from info: CameraAudioCodecInfo?) -> MP4TrackConfiguration {
        guard let info else {
            return .opus(OpusAudioConfiguration(inputSampleRate: 16_000, channels: 1))
        }
        switch info.codec {
        case .opus:
            if let opus = info.opusConfiguration {
                return .opus(opus)
            }
        case .aac:
            if let aac = info.aacConfiguration {
                return .aac(aac)
            }
        }
        return .opus(OpusAudioConfiguration(inputSampleRate: 16_000, channels: 1))
    }

    /// Captures a `CameraAudioCodecInfo` from the first encoded frame's SDP
    /// metadata. Opus uses the fixed 48 kHz RTP clock; AAC defaults to 48 kHz
    /// mono when the pipeline supplied no metadata (synthetic frames).
    private static func audioInfo(from frame: EncodedAudioFrame) -> CameraAudioCodecInfo {
        switch frame.codec {
        case .opus:
            return CameraAudioCodecInfo(
                codec: .opus,
                payloadType: 0,
                clockRate: 48_000,
                channels: max(1, min(2, frame.channels ?? 1))
            )
        case .aac:
            return CameraAudioCodecInfo(
                codec: .aac,
                payloadType: 0,
                clockRate: max(1, frame.sampleRate ?? 48_000),
                channels: max(1, frame.channels ?? 1),
                audioSpecificConfig: frame.audioSpecificConfig
            )
        }
    }

    private static func audioTrackMatches(_ track: MP4TrackConfiguration?, _ codec: EncodedAudioFrame.Codec) -> Bool {
        guard case .audio(let audioCodec, _) = track else { return false }
        switch audioCodec {
        case .opus: return codec == .opus
        case .aac: return codec == .aac
        }
    }

    private static func boolValue(_ value: HAPCharacteristicValue?) -> Bool? {
        switch value {
        case .bool(let flag): return flag
        case .uint(let raw) where raw == 0 || raw == 1: return raw == 1
        case .int(let raw) where raw == 0 || raw == 1: return raw == 1
        default: return nil
        }
    }
}
