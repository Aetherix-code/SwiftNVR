import CoreMedia
import Foundation
import os

private let recording1799Log = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HKSVRecording")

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

/// Per-camera HKSV 17.99 recording state machine, driven by the bridge delegate's
/// `(aid, iid)` characteristic dispatch (resolved to `(serviceType,
/// characteristicType)` by the delegate). Owns the encoded pre-buffer, ingest
/// credential provisioning, publishing-point/key/CSR state, zones and the
/// motion/streaming/active toggles.
///
/// Recording: the buffer holds the camera's video as fragments. The hub pulls them
/// over the data stream to judge them, then names a span with Buffer Upload
/// Commands, and the handler uploads the fragments of that span as a clip.
public actor HKSV1799RecordingHandler {
    public let cameraID: String
    public let sensorUUID: UUID

    private let credentials: any HKSVIngestCredentialsStore
    private let videoWidth: Int
    private let videoHeight: Int
    private let userAgent: String
    private let uploadConfiguration: URLSessionConfiguration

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

    private struct Clip {
        let folder: UInt64
        var stop: TimeInterval?
        var stopReceived: Date?
        var task: Task<Void, Never>?
    }

    /// Clips being uploaded, by the hub's session ID.
    private var clips: [UInt64: Clip] = [:]
    private var bufferParameterSets: [Data] = []
    /// The hub's recent verdicts on the fragments it pulled, by fragment start.
    private var verdicts: [(start: TimeInterval, record: Bool)] = []

    private enum Input: Sendable {
        case video(EncodedVideoFrame)
        case encodedAudio(EncodedAudioFrame)
        case audio(AudioTapChunk)
    }

    /// Camera taps are synchronous; one stream keeps their frames in order.
    private let input: AsyncStream<Input>.Continuation

    public init(
        cameraID: String,
        credentials: any HKSVIngestCredentialsStore,
        sensorUUID: UUID,
        videoWidth: Int = 1920,
        videoHeight: Int = 1080,
        homeKitCameraActive: Bool = true,
        recordingActive: Bool = false,
        recordingAudioActive: Bool = true,
        userAgent: String = "HKSV/3.0 SwiftNVR-1.0 (SwiftNVR; RTSP Camera; 1.0)",
        uploadConfiguration: URLSessionConfiguration = .ephemeral
    ) {
        self.userAgent = userAgent
        self.uploadConfiguration = uploadConfiguration
        let (stream, continuation) = AsyncStream.makeStream(of: Input.self, bufferingPolicy: .bufferingNewest(1_000))
        self.input = continuation
        self.homeKitCameraActive = homeKitCameraActive
        self.recordingActive = recordingActive
        self.recordingAudioActive = recordingAudioActive
        self.cameraID = cameraID
        self.credentials = credentials
        self.sensorUUID = sensorUUID
        self.videoWidth = max(16, videoWidth)
        self.videoHeight = max(16, videoHeight)
        Task { [weak self] in
            for await item in stream {
                switch item {
                case .video(let frame): await self?.feedVideo(frame)
                case .encodedAudio(let frame): await self?.feedEncodedAudio(frame)
                case .audio(let tap): await self?.feedAudio(tap)
                }
            }
        }
    }

    deinit { input.finish() }

    public nonisolated func enqueueVideo(_ frame: EncodedVideoFrame) { input.yield(.video(frame)) }
    public nonisolated func enqueueEncodedAudio(_ frame: EncodedAudioFrame) { input.yield(.encodedAudio(frame)) }
    public nonisolated func enqueueAudio(_ tap: AudioTapChunk) { input.yield(.audio(tap)) }

    /// The feed a hub's `ipcamera.recording` stream reads, while recording is on.
    public func recordingSource() -> HKSVBufferManager? {
        recordingActive && homeKitCameraActive ? buffer : nil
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
    /// created on the first keyframe carrying parameter sets (its track
    /// configuration embeds them), and again if they change.
    public func feedVideo(_ frame: EncodedVideoFrame) async {
        if frame.isKeyframe, frame.containsParameterSets {
            let sets = frame.nalUnits.filter { EncodedVideoFrame.isParameterSet($0, codec: frame.codec) }
            if buffer != nil, sets != bufferParameterSets { await dropBuffer() }
            if buffer == nil {
                ensureBuffer(from: frame)
                bufferParameterSets = sets
            }
        }
        await buffer?.appendVideo(frame)
    }

    private func dropBuffer() async {
        let old = buffer
        buffer = nil
        await old?.finishStreams()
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
        guard let buffer, recordingAudioActive else { return }
        guard Self.audioTrackMatches(buffer.audioTrack, frame.codec) else {
            // The buffer began before any audio had arrived; start it over.
            pendingAudioInfo = Self.audioInfo(from: frame)
            await dropBuffer()
            return
        }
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
            let record = try? await credentials.load(cameraID: cameraID)
            return .success(.tlv8(HKSV1799CameraClientCertificateStatus(needsUpdate: Self.needsUpdate(record)).encoded))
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
            if !active { stopAllClips() }
            return .success(notifications: [HKSV1799CharacteristicNotification(serviceType: serviceType, characteristicType: characteristic.type, value: .uint(active ? 1 : 0))])
        case (HAPServiceType.cameraRecordingManagement, HAPCharacteristicType.recordingAudioActive):
            guard let enabled = Self.boolValue(value) else { return .failure(.invalidValueInRequest) }
            if recordingAudioActive != enabled {
                recordingAudioActive = enabled
                await dropBuffer()
            }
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

    private func handleBufferUpload(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value, let command = try? HKSV1799BufferUploadCommand(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        let hubSession = command.sessionID
        switch command.command {
        case .start, .startAndStop:
            guard recordingActive, homeKitCameraActive else { return .failure(.insufficientAuthorization) }
            if let clip = clips[hubSession] {
                return .success(.tlv8(HKSV1799BufferUploadResponse(clipID: clip.folder).encoded))
            }
            guard let buffer else { return .failure(.unableToCommunicate) }
            guard var record = try? await credentials.load(cameraID: cameraID) else {
                return .failure(.unableToCommunicate)
            }
            record.sessionNumber += 1
            guard (try? await credentials.save(cameraID: cameraID, record: record)) != nil else {
                return .failure(.unableToCommunicate)
            }
            let folder = record.sessionNumber
            let start = command.start.map(HKSVBufferManager.unixTime(ntp:)) ?? Date().timeIntervalSince1970
            let stop = command.stop.map(HKSVBufferManager.unixTime(ntp:))
            clips[hubSession] = Clip(folder: folder, stop: stop, stopReceived: stop.map { _ in Date() })
            await buffer.recordSessionStart(sessionID: hubSession)
            recording1799Log.notice("clip start camera=\(self.cameraID, privacy: .public) folder=\(folder, privacy: .public)")
            clips[hubSession]?.task = Task { await self.upload(hubSession: hubSession, folder: folder, start: start, buffer: buffer, record: record) }
            return .success(.tlv8(HKSV1799BufferUploadResponse(clipID: folder).encoded))
        case .stop:
            await buffer?.recordSessionStop(sessionID: hubSession)
            let folder = clips[hubSession]?.folder ?? hubSession
            clips[hubSession]?.stop = command.stop.map(HKSVBufferManager.unixTime(ntp:)) ?? Date().timeIntervalSince1970
            clips[hubSession]?.stopReceived = Date()
            recording1799Log.notice("clip stop camera=\(self.cameraID, privacy: .public) folder=\(folder, privacy: .public)")
            return .success(.tlv8(HKSV1799BufferUploadResponse(clipID: folder).encoded))
        case .unknownValue:
            return .failure(.invalidValueInRequest)
        }
    }

    private func stopAllClips() {
        for key in clips.keys where clips[key]?.stop == nil {
            clips[key]?.stop = Date().timeIntervalSince1970
            clips[key]?.stopReceived = Date()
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
        guard case .tlv8(let data)? = value, let command = try? HKSV1799BufferActivityCommand(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        // The hub's verdict on a fragment it pulled; the upload commands act on it.
        verdicts.append((HKSVBufferManager.unixTime(ntp: command.start), command.activity == .shouldRecord))
        if verdicts.count > 64 { verdicts.removeFirst(verdicts.count - 64) }
        recording1799Log.notice("verdict camera=\(self.cameraID, privacy: .public) record=\(command.activity == .shouldRecord, privacy: .public)")
        return .success()
    }

    // MARK: - Provisioning

    private static func needsUpdate(_ record: HKSVIngestCredentialRecord?) -> Bool {
        guard let record else { return true }
        return record.clientCertificateDER == nil || record.publishingPointURL == nil || record.currentKey() == nil
    }

    private static func statusNotifications(_ record: HKSVIngestCredentialRecord) -> [HKSV1799CharacteristicNotification] {
        guard !needsUpdate(record) else { return [] }
        return [HKSV1799CharacteristicNotification(serviceType: "8080", characteristicType: "8083", value: .tlv8(HKSV1799CameraClientCertificateStatus(needsUpdate: false).encoded))]
    }

    /// An empty value means the hub is clearing what the camera holds.
    private func handlePublishingPoint(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value else { return .failure(.invalidValueInRequest) }
        let point = try? HKSV1799CameraRecordingPublishingPoint(tlv: data)
        guard data.isEmpty || point != nil else { return .failure(.invalidValueInRequest) }
        do {
            var record = try await ensureCredentials()
            record.publishingPointURL = point?.url
            record.publishingPointServerCACertificates = point?.serverCACertificates.map(\.certificate) ?? []
            try await credentials.save(cameraID: cameraID, record: record)
            recording1799Log.notice("publishing point \(point == nil ? "cleared" : "set", privacy: .public) camera=\(self.cameraID, privacy: .public)")
            return .success(notifications: Self.statusNotifications(record))
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func handleCameraKey(_ value: HAPCharacteristicValue?) async -> HKSV1799WriteOutcome {
        guard case .tlv8(let data)? = value else { return .failure(.invalidValueInRequest) }
        let key = try? HKSV1799CameraKey(tlv: data)
        guard data.isEmpty || key != nil else { return .failure(.invalidValueInRequest) }
        do {
            var record = try await ensureCredentials()
            if let key {
                record.setKey(key.key, keyNumber: key.keyNumber)
            } else {
                record.keys = [:]
                record.currentKeyID = nil
            }
            try await credentials.save(cameraID: cameraID, record: record)
            currentKeyID = record.currentKeyID
            recording1799Log.notice("camera key \(key == nil ? "cleared" : "set", privacy: .public) camera=\(self.cameraID, privacy: .public)")
            let keyID = key.map { HKSV1799CameraKeyID(keyID: $0.keyNumber).encoded } ?? Data()
            return .success(notifications: [
                HKSV1799CharacteristicNotification(serviceType: "8050", characteristicType: "8052", value: .tlv8(keyID)),
            ] + Self.statusNotifications(record))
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
        guard case .tlv8(let data)? = value else { return .failure(.invalidValueInRequest) }
        let certificate = try? HKSV1799CameraClientCertificate(tlv: data)
        guard data.isEmpty || certificate != nil else { return .failure(.invalidValueInRequest) }
        do {
            var record = try await ensureCredentials()
            record.clientCertificateDER = certificate?.clientCertificate
            record.caDER = certificate?.ca
            try await credentials.save(cameraID: cameraID, record: record)
            recording1799Log.notice("client certificate \(certificate == nil ? "cleared" : "set", privacy: .public) camera=\(self.cameraID, privacy: .public)")
            return .success(notifications: Self.statusNotifications(record))
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func ensureCredentials() async throws -> HKSVIngestCredentialRecord {
        if let record = try await credentials.load(cameraID: cameraID) {
            if let keyID = record.currentKeyID { currentKeyID = keyID }
            return record
        }
        let keyMaterial = try HKSVIngestKeyMaterial.generate()
        let record = HKSVIngestCredentialRecord(keyMaterial: keyMaterial)
        try await credentials.save(cameraID: cameraID, record: record)
        return record
    }

    // MARK: - Publishing

    private func upload(hubSession: UInt64, folder: UInt64, start: TimeInterval, buffer: HKSVBufferManager, record: HKSVIngestCredentialRecord) async {
        defer { clips[hubSession] = nil }
        do {
            let segments = try await publishClip(hubSession: hubSession, folder: folder, start: start, buffer: buffer, record: record)
            recording1799Log.notice("clip uploaded camera=\(self.cameraID, privacy: .public) folder=\(folder, privacy: .public) segments=\(segments, privacy: .public)")
        } catch {
            let failure = error as? CMAFIngestError ?? CMAFIngestError.from(error)
            recording1799Log.error("clip upload failed camera=\(self.cameraID, privacy: .public) folder=\(folder, privacy: .public) error=\(failure.localizedDescription, privacy: .public) underlying=\(String(describing: error), privacy: .public)")
            await buffer.recordCMAFError(sessionID: hubSession, code: failure.code)
        }
    }

    private func makePublisher(_ record: HKSVIngestCredentialRecord) throws -> HKSVPublisher {
        guard let string = record.publishingPointURL, let url = URL(string: string) else { throw CMAFIngestError.invalidURL }
        var material: HKSVIngestTLSMaterial?
        if url.scheme?.lowercased() == "https" {
            guard let certificate = record.clientCertificateDER, let ca = record.caDER else {
                throw CMAFIngestError.certConnectionFailure
            }
            material = try HKSVIngestKeyMaterial
                .restore(privateKeyDER: record.privateKeyDER, publicKeySPKIDER: record.publicKeySPKIDER)
                .makeTLSMaterial(clientCertificateDER: certificate, caDER: ca, serverCACertificates: record.publishingPointServerCACertificates)
        }
        return HKSVPublisher(baseURL: url, tlsMaterial: material, clientCADER: record.caDER, userAgent: userAgent, configuration: uploadConfiguration)
    }

    /// Whether a fragment can go before the Stop is known. One the hub judged not worth
    /// recording goes only once a later one is wanted (it may also be the lead-up);
    /// otherwise the Stop that follows usually leaves it out.
    private func isWanted(_ fragment: HKSVMediaSegment) -> Bool {
        guard let wallClock = fragment.wallClock else { return false }
        let time = HKSVBufferManager.unixTime(ntp: wallClock)
        if verdicts.contains(where: { $0.record && $0.start > time - 0.5 }) { return true }
        // No verdict at all: do not hold it for ever.
        let end = time + CMTimeGetSeconds(fragment.presentationEndTime - fragment.presentationStartTime)
        return !verdicts.contains { abs($0.start - time) < 0.5 } && Date().timeIntervalSince1970 - end > 8
    }

    /// Uploads fragments from the hub's Start to its Stop as they are produced.
    /// Returns the number of media segments sent.
    private func publishClip(hubSession: UInt64, folder: UInt64, start: TimeInterval, buffer: HKSVBufferManager, record: HKSVIngestCredentialRecord) async throws -> Int {
        let publisher = try makePublisher(record)
        defer { publisher.invalidate() }
        guard let keyNumber = record.currentKeyID, let cameraKey = record.currentKey() else { throw CMAFIngestError.publishFailed }
        let key = HKSVClipFormat.contentKey(cameraKey: cameraKey)
        let identifier = HKSVClipFormat.keyIdentifier(keyNumber: keyNumber)
        let path = "session_\(folder)/"
        let playlistType = "application/vnd.apple.mpegurl"

        var listed: [(name: String, duration: Double)] = []
        var origin: CMTime?
        var lastWallClock: UInt64 = 0
        var lastProgress = Date()
        let began = Date()
        while true {
            let clip = clips[hubSession]
            let stop = clip?.stop
            let fragments = await buffer.bufferedFragments
            let pending = fragments.filter { fragment in
                guard let wallClock = fragment.wallClock, wallClock > lastWallClock else { return false }
                let time = HKSVBufferManager.unixTime(ntp: wallClock)
                return time >= start - 0.5 && stop.map { time < $0 - 0.5 } != false
            }
            for fragment in pending {
                guard let wallClock = fragment.wallClock else { continue }
                if stop == nil, !isWanted(fragment) { break }
                if origin == nil {
                    guard let initialization = await buffer.initializationSegment,
                          let first = HKSVMediaSegment.earliestPresentationTime(in: fragment) else {
                        throw CMAFIngestError.invalidInitSegment
                    }
                    origin = first
                    let seconds = max(0.1, CMTimeGetSeconds(fragment.presentationEndTime - fragment.presentationStartTime))
                    try await publisher.put(path + "index.m3u8", body: try HKSVClipFormat.multivariantPlaylist(
                        identifier: identifier, key: key,
                        start: Date(timeIntervalSince1970: HKSVBufferManager.unixTime(ntp: wallClock)),
                        bandwidth: Int(Double(fragment.byteCount * 8) / seconds),
                        width: videoWidth, height: videoHeight,
                        codecs: HKSVClipFormat.codecs(video: buffer.videoTrack, audio: buffer.audioTrack)
                    ), contentType: playlistType)
                    try await publisher.put(path + "high/index.m3u8", body: HKSVClipFormat.mediaPlaylist(identifier: identifier, segments: [], closed: false), contentType: playlistType)
                    try await publisher.put(path + "high/high.init", body: try HKSVClipFormat.seal(initialization, key: key), contentType: "video/mp4")
                }
                guard let origin, let prft = fragment.producerReferenceTimeBox(presentationOrigin: origin) else { continue }
                let name = "segment_\(1001 + listed.count).m4s"
                let body = prft + fragment.rebased(sequenceNumber: UInt32(listed.count + 1), presentationOrigin: origin)
                try await publisher.put(path + "high/" + name, body: try HKSVClipFormat.seal(body, key: key), contentType: "video/iso.segment")
                listed.append((name, CMTimeGetSeconds(fragment.presentationEndTime - fragment.presentationStartTime)))
                lastWallClock = wallClock
                lastProgress = Date()
            }
            if let stop, let last = fragments.last, let wallClock = last.wallClock {
                // Done once the buffer has passed the Stop.
                let end = HKSVBufferManager.unixTime(ntp: wallClock) + CMTimeGetSeconds(last.presentationEndTime - last.presentationStartTime)
                if end >= stop - 0.5 { break }
            }
            if let received = clip?.stopReceived, Date().timeIntervalSince(received) > 20 { break }
            if Date().timeIntervalSince(lastProgress) > 30 || Date().timeIntervalSince(began) > 330 || self.buffer !== buffer { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        if !listed.isEmpty {
            try await publisher.put(path + "high/index.m3u8", body: HKSVClipFormat.mediaPlaylist(identifier: identifier, segments: listed, closed: true), contentType: playlistType)
        }
        return listed.count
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
        buffer = HKSVBufferManager(
            videoTrack: videoTrack,
            audioTrack: recordingAudioActive ? Self.audioTrack(from: pendingAudioInfo) : nil
        )
        let codecs = buffer.map { HKSVClipFormat.codecs(video: $0.videoTrack, audio: $0.audioTrack) } ?? "-"
        recording1799Log.notice("recording buffer camera=\(self.cameraID, privacy: .public) codecs=\(codecs, privacy: .public)")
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
