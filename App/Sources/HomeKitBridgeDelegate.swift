import Foundation
import SwiftNVRKit

/// Connects SwiftNVR's accessory database, camera pipelines and characteristic state to the HAP
/// server.
///
/// Pairing/transport and accessory definitions live in SwiftNVRKit's HomeKit core. This delegate
/// answers characteristic reads/writes, handles legacy RTP live-stream setup and `/resource`
/// snapshots, and holds the current database snapshot. HKSV recording transport is wired in the
/// HKSV integration layer.
@MainActor
final class HomeKitBridgeDelegate: HAPAccessoryDelegate {
    private struct PendingSetup {
        let request: HAPLegacySetupEndpointsRequest
        let response: HAPLegacySetupEndpointsResponse
        let aid: Int
    }

    private struct ActiveStream {
        let sessionID: UUID
        let sink: HomeKitCameraStreamSink
        let aid: Int
    }

    private struct HKSVProvisioning {
        var keyPair: HAPClientKeyPair?
        var clientIdentity: HAPCMAFClientIdentity?
        var cameraKey: HAPCMAFContentKey?
        var publishingPoint: HKSVCameraRecordingPublishingPoint?
    }

    var database: HAPAccessoryDatabase
    private let cameraIDByAID: [Int: String]
    private let mediaRouter: HomeKitMediaRouter
    private let dataStreamServer: HAPDataStreamServer
    private let snapshotProvider: @MainActor (String, Int, Int) async -> Data?
    private let notifyCallback: @MainActor (Int, Int, HAPCharacteristicValue) -> Void
    private var overrides: [String: HAPCharacteristicValue] = [:]
    private var pendingSetups: [String: PendingSetup] = [:]
    private var activeStreams: [String: ActiveStream] = [:]
    private var hksvProvisioning: [String: HKSVProvisioning] = [:]

    init(
        database: HAPAccessoryDatabase,
        cameraIDByAID: [Int: String],
        mediaRouter: HomeKitMediaRouter,
        dataStreamServer: HAPDataStreamServer,
        snapshotProvider: @escaping @MainActor (String, Int, Int) async -> Data?,
        notifyCallback: @escaping @MainActor (Int, Int, HAPCharacteristicValue) -> Void
    ) {
        self.database = database
        self.cameraIDByAID = cameraIDByAID
        self.mediaRouter = mediaRouter
        self.dataStreamServer = dataStreamServer
        self.snapshotProvider = snapshotProvider
        self.notifyCallback = notifyCallback
    }

    func accessoryDatabase() async -> HAPAccessoryDatabase {
        database
    }

    func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult {
        let key = Self.key(aid: request.aid, iid: request.iid)
        if let override = overrides[key] {
            return .success(override)
        }
        if request.characteristic.type == HAPCharacteristicType.setupEndpoints {
            return .success(.tlv8(HAPLegacySetupEndpointsResponse.notConfigured.encodedTLV))
        }
        guard let value = Self.convert(request.characteristic.value, format: request.characteristic.format) else {
            return .failure(.unableToCommunicate)
        }
        return .success(value)
    }

    func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        switch request.characteristic.type {
        case HAPCharacteristicType.identify:
            return .success()
        case HAPCharacteristicType.setupEndpoints:
            return handleSetupEndpoints(request)
        case HAPCharacteristicType.selectedRTPStreamConfiguration:
            return handleSelectedRTPStreamConfiguration(request)
        case HAPCharacteristicType.setupDataStreamTransport:
            return await handleSetupDataStreamTransport(request)
        case HAPCharacteristicType.cameraClientCSR:
            return handleCameraClientCSR(request)
        case HAPCharacteristicType.cameraClientCertificate:
            return handleCameraClientCertificate(request)
        case HAPCharacteristicType.cameraKey:
            return handleCameraKey(request)
        case HAPCharacteristicType.cameraRecordingPublishingPoint:
            return handleCameraRecordingPublishingPoint(request)
        case HAPCharacteristicType.bufferEventCommand:
            return handleBufferEventCommand(request)
        case HAPCharacteristicType.bufferActivityCommand:
            return .success()
        case HAPCharacteristicType.selectedCameraRecordingConfiguration,
             HAPCharacteristicType.rtpStreamingControl,
             HAPCharacteristicType.bufferUploadCommand,
             HAPCharacteristicType.webRTCSolicitOffer,
             HAPCharacteristicType.webRTCProvideAnswer,
             HAPCharacteristicType.webRTCStreamingControl,
             HAPCharacteristicType.webRTCReoffer,
             HAPCharacteristicType.webRTCUpdateSession:
            // HKSV media/recording and WebRTC transport hooks are not wired yet.
            return .failure(.unableToCommunicate)
        default:
            guard request.characteristic.perms.contains(.pairedWrite) else {
                return .failure(.readOnly)
            }
            if let value = request.value {
                overrides[Self.key(aid: request.aid, iid: request.iid)] = value
            }
            if request.responseRequested, let value = request.value {
                return .success(value)
            }
            return .success()
        }
    }

    func identifyPrimaryAccessory() async {}

    func handleCustomRequest(_ request: HAPHTTPRequest, context: HAPRequestContext) async -> HAPHTTPResponse? {
        guard request.method.uppercased() == "POST", request.path.lowercased() == HAPCameraSnapshotResource.path else {
            return nil
        }
        guard let snapshot = HAPCameraSnapshotRequest(httpRequest: request) else {
            return HAPCameraSnapshotResource.invalidRequestResponse
        }
        let cameraID: String?
        if let aid = snapshot.aid {
            cameraID = cameraIDByAID[aid]
        } else {
            cameraID = cameraIDByAID.keys.sorted().first.flatMap { cameraIDByAID[$0] }
        }
        guard let cameraID else {
            return HAPCameraSnapshotResource.notFoundResponse
        }
        guard let jpeg = await snapshotProvider(cameraID, snapshot.imageWidth, snapshot.imageHeight) else {
            return HAPCameraSnapshotResource.captureFailedResponse
        }
        return HAPCameraSnapshotResource.response(jpeg: jpeg)
    }

    /// Stops any active HomeKit stream for a camera whose pipeline is being restarted or stopped.
    func stopStreams(forPipelineCameraID cameraID: String) {
        guard activeStreams[cameraID] != nil else { return }
        stopStream(cameraID: cameraID, matching: nil)
        setStreamingStatus(cameraID: cameraID, state: .available)
    }

    /// Stops all active streams (bridge disabled, restarted or app quitting).
    func shutdown() {
        for cameraID in Array(activeStreams.keys) {
            stopStream(cameraID: cameraID, matching: nil)
        }
        pendingSetups.removeAll()
        hksvProvisioning.removeAll()
        mediaRouter.removeAll()
    }

    /// Updates a characteristic value (for example a motion sensor) cached on this delegate.
    func setValue(_ value: HAPCharacteristicValue, aid: Int, iid: Int) {
        overrides[Self.key(aid: aid, iid: iid)] = value
    }

    // MARK: - Legacy RTP streaming

    private func handleSetupEndpoints(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let setup = try? HAPLegacySetupEndpointsRequest(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        guard let cameraID = cameraIDByAID[request.aid] else {
            return .failure(.resourceDoesNotExist)
        }
        if activeStreams[cameraID] != nil {
            let refusal = HAPLegacySetupEndpointsResponse.refuse(setup, status: .busy)
            overrides[Self.key(aid: request.aid, iid: request.iid)] = .tlv8(refusal.encodedTLV)
            return .success()
        }
        let response = HAPLegacySetupEndpointsResponse.respond(to: setup)
        pendingSetups[cameraID] = PendingSetup(request: setup, response: response, aid: request.aid)
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .tlv8(response.encodedTLV)
        return .success()
    }

    private func handleSelectedRTPStreamConfiguration(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let selected = try? HAPLegacySelectedStreamConfiguration(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        guard let cameraID = cameraIDByAID[request.aid] else {
            return .failure(.resourceDoesNotExist)
        }
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .tlv8(data)
        let sessionID = selected.sessionControl.sessionID

        switch selected.sessionControl.command {
        case .end:
            stopStream(cameraID: cameraID, matching: sessionID)
            setStreamingStatus(cameraID: cameraID, state: .available)
            return .success()
        case .suspend:
            // Keep the negotiated session alive; the streamer has no pause primitive and the
            // controller will send .end when it is done.
            return .success()
        case .resume:
            if activeStreams[cameraID]?.sessionID == sessionID { return .success() }
            return selected.video == nil ? .failure(.invalidValueInRequest) : startStream(cameraID: cameraID, selected: selected)
        case .start, .reconfigure:
            return startStream(cameraID: cameraID, selected: selected)
        }
    }

    private func startStream(
        cameraID: String,
        selected: HAPLegacySelectedStreamConfiguration
    ) -> HAPCharacteristicWriteResult {
        let sessionID = selected.sessionControl.sessionID
        guard let pending = pendingSetups[cameraID], pending.request.sessionID == sessionID else {
            return .failure(.invalidValueInRequest)
        }
        guard let video = selected.video else {
            return .failure(.invalidValueInRequest)
        }
        guard let videoKeys = pending.response.videoSRTP?.srtpKeys,
              let audioKeys = pending.response.audioSRTP?.srtpKeys else {
            return .failure(.unableToCommunicate)
        }
        let address = pending.request.controllerAddress
        let transport: HAPUDPRTPTransport
        do {
            transport = try HAPUDPRTPTransport(
                address: address.address,
                videoPort: address.videoRTPPort,
                audioPort: address.audioRTPPort,
                ipVersion: address.ipVersion
            )
        } catch {
            return .failure(.unableToCommunicate)
        }

        stopStream(cameraID: cameraID, matching: nil)
        let parameterSets = mediaRouter.cachedParameterSets(for: cameraID)
        let configuration = HAPLegacyStreamerConfiguration.make(
            selected: selected,
            setupResponse: pending.response,
            parameterSets: parameterSets
        )
        let streamer = HAPLegacyStreamer(
            configuration: configuration,
            videoSRTPKeys: videoKeys,
            audioSRTPKeys: audioKeys,
            transport: transport
        )
        let audioEncoder = Self.makeAudioEncoder(selected.audio)
        let sink = HomeKitCameraStreamSink(streamer: streamer, audioEncoder: audioEncoder)
        mediaRouter.setSink(sink, for: cameraID)
        activeStreams[cameraID] = ActiveStream(sessionID: sessionID, sink: sink, aid: pending.aid)
        setStreamingStatus(cameraID: cameraID, state: .inUse)
        _ = video
        return .success()
    }

    private func stopStream(cameraID: String, matching sessionID: UUID?) {
        guard let active = activeStreams[cameraID] else { return }
        if let sessionID, active.sessionID != sessionID { return }
        activeStreams[cameraID] = nil
        mediaRouter.setSink(nil, for: cameraID)
        active.sink.stop()
    }

    private func setStreamingStatus(cameraID: String, state: HAPLegacyStreamingState) {
        guard let aid = cameraIDByAID.first(where: { $0.value == cameraID })?.key,
              let iid = characteristicIID(aid: aid, type: HAPCharacteristicType.streamingStatus) else {
            return
        }
        let value = HAPLegacyStreamingStatus(state: state).encodedTLV
        overrides[Self.key(aid: aid, iid: iid)] = .tlv8(value)
        notifyCallback(aid, iid, .tlv8(value))
    }

    private func characteristicIID(aid: Int, type: String) -> Int? {
        database.accessory(aid: aid)?.services
            .flatMap(\.characteristics)
            .first { $0.type == type }?
            .iid
    }

    private static func makeAudioEncoder(_ audio: HAPLegacySelectedAudioParameters?) -> HAPAudioEncoder? {
        // The advertised legacy profile offers Opus; other codecs fall back to video-only.
        guard let audio, audio.codecType == HAPLegacySelectedAudioParameters.codecOpus else { return nil }
        let sampleRate = audio.sampleRate == HAPLegacySelectedAudioParameters.sampleRate16kHz ? 16_000 : 24_000
        let channels = min(max(Int(audio.channels), 1), 2)
        return HAPAudioEncoder(codec: .opus, sampleRate: sampleRate, channels: channels)
    }

    // MARK: - HKSV v2 provisioning

    private func handleSetupDataStreamTransport(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let sharedSecret = request.pairVerifySharedSecret else {
            return .failure(.unableToCommunicate)
        }
        do {
            let response = try await dataStreamServer.handleSetupDataStreamTransportWrite(data, hapSharedSecret: sharedSecret)
            overrides[Self.key(aid: request.aid, iid: request.iid)] = .tlv8(response)
            return .success(.tlv8(response))
        } catch {
            return .failure(.invalidValueInRequest)
        }
    }

    private func handleCameraClientCSR(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let cameraID = cameraIDByAID[request.aid],
              let csrRequest = try? HKSVCameraClientCSRRequest.decode(data) else {
            return .failure(.invalidValueInRequest)
        }
        do {
            var state = hksvProvisioning[cameraID] ?? HKSVProvisioning()
            if state.keyPair == nil {
                state.keyPair = try HAPClientKeyPair.generateP256(
                    commonName: "SwiftNVR \(cameraID)",
                    permanent: true,
                    label: "SwiftNVR-HKSV-\(cameraID)"
                )
            }
            guard let keyPair = state.keyPair else { return .failure(.unableToCommunicate) }
            let response = try keyPair.csrResponse(for: csrRequest)
            hksvProvisioning[cameraID] = state
            return .success(.tlv8(response.encoded))
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func handleCameraClientCertificate(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let cameraID = cameraIDByAID[request.aid],
              let certificate = try? HKSVCameraClientCertificate.decode(data),
              var state = hksvProvisioning[cameraID],
              let keyPair = state.keyPair else {
            return .failure(.invalidValueInRequest)
        }
        do {
            state.clientIdentity = try keyPair.installClientCertificate(certificate.certificate, caDER: certificate.ca)
            hksvProvisioning[cameraID] = state
            setCharacteristicValue(
                cameraID: cameraID,
                type: HAPCharacteristicType.cameraClientCertificateStatus,
                value: .tlv8(HKSVCameraClientCertificateStatus(needsUpdate: false).encoded),
                notify: true
            )
            return .success()
        } catch {
            return .failure(.unableToCommunicate)
        }
    }

    private func handleCameraKey(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let cameraID = cameraIDByAID[request.aid],
              let key = try? HKSVCameraKey.decode(data) else {
            return .failure(.invalidValueInRequest)
        }
        let contentKey = HAPCMAFContentKey(characteristic: key)
        var state = hksvProvisioning[cameraID] ?? HKSVProvisioning()
        state.cameraKey = contentKey
        hksvProvisioning[cameraID] = state
        setCharacteristicValue(
            cameraID: cameraID,
            type: HAPCharacteristicType.cameraKeyID,
            value: .tlv8(HKSVCameraKeyID(keyID: contentKey.keyIdentifier).encoded),
            notify: true
        )
        return .success()
    }

    private func handleCameraRecordingPublishingPoint(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let cameraID = cameraIDByAID[request.aid],
              let point = try? HKSVCameraRecordingPublishingPoint.decode(data) else {
            return .failure(.invalidValueInRequest)
        }
        var state = hksvProvisioning[cameraID] ?? HKSVProvisioning()
        state.publishingPoint = point
        hksvProvisioning[cameraID] = state
        return .success()
    }

    private func handleBufferEventCommand(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              (try? HKSVBufferEventCommand.decode(data)) != nil else {
            return .failure(.invalidValueInRequest)
        }
        // No motion/CMAF events are queued yet; answer an empty (successful) event list.
        let response = HKSVBufferEventResponse(events: [])
        return .success(.tlv8(response.encoded))
    }

    private func setCharacteristicValue(
        cameraID: String,
        type: String,
        value: HAPCharacteristicValue,
        notify: Bool
    ) {
        guard let aid = cameraIDByAID.first(where: { $0.value == cameraID })?.key,
              let iid = characteristicIID(aid: aid, type: type) else { return }
        overrides[Self.key(aid: aid, iid: iid)] = value
        if notify {
            notifyCallback(aid, iid, value)
        }
    }

    // MARK: - Helpers

    private static func key(aid: Int, iid: Int) -> String {
        "\(aid).\(iid)"
    }

    private static func convert(_ json: HAPJSONValue?, format: HAPCharacteristicFormat) -> HAPCharacteristicValue? {
        guard let json else { return nil }
        switch format {
        case .bool:
            guard let value = json.boolValue else { return nil }
            return .bool(value)
        case .uint8, .uint16, .uint32, .uint64:
            switch json {
            case .int(let value) where value >= 0:
                return .uint(UInt64(value))
            case .uint(let value):
                return .uint(value)
            case .double(let value) where value >= 0:
                return .uint(UInt64(value))
            default:
                return nil
            }
        case .int:
            if let value = json.intValue {
                return .int(Int32(clamping: value))
            }
            if case .uint(let value) = json {
                return .int(Int32(clamping: value))
            }
            return nil
        case .float:
            guard let value = json.doubleValue else { return nil }
            return .float(value)
        case .string:
            guard let value = json.stringValue else { return nil }
            return .string(value)
        case .tlv8:
            guard let value = json.stringValue else { return nil }
            return .tlv8(Data(base64Encoded: value) ?? Data())
        case .data:
            guard let value = json.stringValue else { return nil }
            return .data(Data(base64Encoded: value) ?? Data())
        }
    }
}
