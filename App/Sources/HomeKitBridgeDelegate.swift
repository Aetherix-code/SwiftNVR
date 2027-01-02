import CoreMedia
import CoreVideo
import Foundation
import os
import SwiftNVRKit

/// Connects SwiftNVR's accessory database, camera pipelines and characteristic state to the HAP
/// server.
///
/// Pairing/transport and accessory definitions live in SwiftNVRKit's HomeKit core. This delegate
/// answers characteristic reads/writes, handles legacy RTP live-stream setup and `/resource`
/// snapshots, and holds the HomeKit Secure Video recording state (selected recording
/// configuration, recording/active switches, audio and snapshot toggles) per camera.
private let homeKitDelegateLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")

@MainActor
final class HomeKitBridgeDelegate: HAPAccessoryDelegate {
    /// One advertised `CameraRTPStreamManagement` service instance, corresponding to one
    /// simultaneously streamable live-view slot. HAP 11.7 requires multiple instances so
    /// separate controllers can watch the same camera at the same time.
    private struct StreamSlot: Hashable {
        let key: String
        let aid: Int
        let cameraID: String
        let serviceIID: Int
        let setupIID: Int
        let selectedIID: Int
        let statusIID: Int
    }

    private struct PendingSetup {
        let slot: StreamSlot
        let request: HAPLegacySetupEndpointsRequest
        let response: HAPLegacySetupEndpointsResponse
        let transport: HAPUDPRTPTransport
    }

    private struct ActiveStream {
        let slot: StreamSlot
        let sessionID: UUID
        let sink: HomeKitCameraStreamSink
    }

    var database: HAPAccessoryDatabase
    private let cameraIDByAID: [Int: String]
    private let streamSlots: [StreamSlot]
    private let mediaRouter: HomeKitMediaRouter
    private let dataStreamServer: HAPDataStreamServer
    private let nativeVideoSize: @MainActor (String) -> (width: Int, height: Int)?
    private let snapshotProvider: @MainActor (String, Int, Int) async -> Data?
    private let notifyCallback: @MainActor (Int, Int, HAPCharacteristicValue) -> Void
    private let onHKSVStateChange: @MainActor (String, HKSVCameraRecordingState) -> Void
    private let keyFrameRequest: @MainActor (String) -> Void
    private let talkbackURL: @MainActor (String) -> RTSPURL?
    private var overrides: [String: HAPCharacteristicValue] = [:]
    private var pendingSetups: [String: PendingSetup] = [:]
    private var pendingSetupTimeouts: [String: Task<Void, Never>] = [:]
    private var activeStreams: [String: ActiveStream] = [:]
    private var hksvStates: [String: HKSVCameraRecordingState] = [:]
    private let hksv1799Handlers: [String: HKSV1799RecordingHandler]
    private let multiTierHandlers: [String: HAPMultiTierHandler]
    private let webRTCHandlers: [String: HAPWebRTCHandler]

    init(
        database: HAPAccessoryDatabase,
        cameraIDByAID: [Int: String],
        mediaRouter: HomeKitMediaRouter,
        dataStreamServer: HAPDataStreamServer,
        nativeVideoSize: @escaping @MainActor (String) -> (width: Int, height: Int)?,
        hksvStates: [String: HKSVCameraRecordingState],
        snapshotProvider: @escaping @MainActor (String, Int, Int) async -> Data?,
        notifyCallback: @escaping @MainActor (Int, Int, HAPCharacteristicValue) -> Void,
        onHKSVStateChange: @escaping @MainActor (String, HKSVCameraRecordingState) -> Void,
        keyFrameRequest: @escaping @MainActor (String) -> Void,
        talkbackURL: @escaping @MainActor (String) -> RTSPURL? = { _ in nil },
        hksv1799Handlers: [String: HKSV1799RecordingHandler] = [:],
        multiTierHandlers: [String: HAPMultiTierHandler] = [:],
        webRTCHandlers: [String: HAPWebRTCHandler] = [:]
    ) {
        self.database = database
        self.cameraIDByAID = cameraIDByAID
        var slots: [StreamSlot] = []
        for accessory in database.accessories {
            guard let cameraID = cameraIDByAID[accessory.aid] else { continue }
            for service in accessory.services where service.type == HAPServiceType.cameraRTPStreamManagement {
                let characteristics = service.characteristics
                guard let setupIID = characteristics.first(where: { $0.type == HAPCharacteristicType.setupEndpoints })?.iid,
                      let selectedIID = characteristics.first(where: { $0.type == HAPCharacteristicType.selectedRTPStreamConfiguration })?.iid,
                      let statusIID = characteristics.first(where: { $0.type == HAPCharacteristicType.streamingStatus })?.iid else {
                    continue
                }
                slots.append(StreamSlot(
                    key: "\(accessory.aid)-\(service.iid)",
                    aid: accessory.aid,
                    cameraID: cameraID,
                    serviceIID: service.iid,
                    setupIID: setupIID,
                    selectedIID: selectedIID,
                    statusIID: statusIID
                ))
            }
        }
        self.streamSlots = slots
        self.mediaRouter = mediaRouter
        self.dataStreamServer = dataStreamServer
        self.nativeVideoSize = nativeVideoSize
        self.hksvStates = hksvStates
        self.snapshotProvider = snapshotProvider
        self.notifyCallback = notifyCallback
        self.onHKSVStateChange = onHKSVStateChange
        self.keyFrameRequest = keyFrameRequest
        self.talkbackURL = talkbackURL
        self.hksv1799Handlers = hksv1799Handlers
        self.multiTierHandlers = multiTierHandlers
        self.webRTCHandlers = webRTCHandlers
    }

    // MARK: - HKSV 17.99 handlers

    func has1799Handler(cameraID: String) -> Bool {
        hksv1799Handlers[cameraID] != nil
    }

    nonisolated func feed1799Video(cameraID: String, frame: EncodedVideoFrame) {
        hksv1799Handlers[cameraID]?.enqueueVideo(frame)
    }

    nonisolated func feed1799Audio(cameraID: String, tap: AudioTapChunk) {
        hksv1799Handlers[cameraID]?.enqueueAudio(tap)
    }

    // MARK: - Multi-tier RTP (00008031) feeds

    nonisolated func feedMultiTierVideo(cameraID: String, frame: EncodedVideoFrame) {
        guard let handler = multiTierHandlers[cameraID] else { return }
        Task { await handler.feedVideo(frame) }
    }

    nonisolated func feedMultiTierDecoded(cameraID: String, frame: DecodedVideoFrame) {
        guard let handler = multiTierHandlers[cameraID] else { return }
        Task { await handler.feedDecodedVideo(frame) }
    }

    nonisolated func feedMultiTierAudio(cameraID: String, tap: AudioTapChunk) {
        guard let handler = multiTierHandlers[cameraID] else { return }
        Task { await handler.feedAudio(tap) }
    }

    // MARK: - WebRTC (00008033) feeds

    nonisolated func feedWebRTCDecoded(cameraID: String, frame: DecodedVideoFrame) {
        guard let handler = webRTCHandlers[cameraID] else { return }
        Task { await handler.feedDecodedVideo(frame) }
    }

    nonisolated func feedWebRTCAudio(cameraID: String, tap: AudioTapChunk) {
        guard let handler = webRTCHandlers[cameraID] else { return }
        Task { await handler.feedAudio(tap) }
    }

    /// Handles a WebRTC characteristic write on service 8033.
    func handleWebRTCWrite(_ request: HAPCharacteristicWriteRequest, cameraID: String) async -> HAPCharacteristicWriteResult {
        homeKitDelegateLog.notice("WebRTC write camera=\(cameraID, privacy: .public) char=\(request.characteristic.type, privacy: .public)")
        guard let handler = webRTCHandlers[cameraID],
              let service = serviceType(aid: request.aid, iid: request.iid), service == "8033",
              case .tlv8(let data)? = request.value else { return .failure(.unableToCommunicate) }
        do {
            switch request.characteristic.type {
            case "8053":
                let response = await handler.solicitOffer(options: try HKSV1799SolicitOfferRequest(tlv: data).options)
                let candidate = response.sdpOffer?.components(separatedBy: .newlines).first { $0.hasPrefix("a=candidate:") } ?? "-"
                homeKitDelegateLog.notice("WebRTC solicitOffer camera=\(cameraID, privacy: .public) status=\(response.status.rawValue, privacy: .public) session=\(response.sessionID?.uuidString ?? "-", privacy: .public) offer=\(response.sdpOffer != nil, privacy: .public) candidate=\(candidate, privacy: .public)")
                return .success(.tlv8(response.encoded))
            case "8054":
                let request = try HKSV1799ProvideAnswerRequest(tlv: data)
                let status = await handler.provideAnswer(sessionID: request.sessionID, sdpAnswer: request.sdpAnswer, candidates: request.candidates)
                let firstCandidate = request.candidates.first?.candidate ?? request.sdpAnswer.components(separatedBy: .newlines).first { $0.hasPrefix("a=candidate:") } ?? "-"
                homeKitDelegateLog.notice("WebRTC provideAnswer camera=\(cameraID, privacy: .public) session=\(request.sessionID.uuidString, privacy: .public) status=\(status.status.rawValue, privacy: .public) tlvCandidates=\(request.candidates.count, privacy: .public) first=\(firstCandidate, privacy: .public)")
                return .success(.tlv8(status.encoded))
            case "8056":
                let command = try HKSV1799WebRTCStreamingControlCommand(tlv: data)
                let status = await handler.streamingControl(sessionID: command.sessionID, command: command.command)
                return .success(.tlv8(status.encoded))
            case "8058":
                let request = try HKSV1799WebRTCReofferRequest(tlv: data)
                let response = await handler.reoffer(sessionID: request.sessionID, sdpOffer: request.sdpOffer, options: request.options)
                return .success(.tlv8(response.encoded))
            case "805C":
                let request = try HKSV1799WebRTCUpdateSessionRequest(tlv: data)
                let status = await handler.updateSession(sessionID: request.sessionID, addKeys: request.receiveKeysToAdd, removeKIDs: request.receiveKIDsToRemove)
                return .success(.tlv8(status.encoded))
            default:
                return .failure(.unableToCommunicate)
            }
        } catch {
            homeKitDelegateLog.notice("WebRTC write parse failed camera=\(cameraID, privacy: .public) char=\(request.characteristic.type, privacy: .public) bytes=\(data.count, privacy: .public) error=\(error, privacy: .public)")
            return .failure(.invalidValueInRequest)
        }
    }

    func setMotion1799(cameraID: String, active: Bool) async {
        guard let handler = hksv1799Handlers[cameraID] else { return }
        apply1799Notifications(await handler.setMotion(active: active), aid: cameraIDByAID.first(where: { $0.value == cameraID })?.key)
    }

    private func apply1799Notifications(_ notifications: [HKSV1799CharacteristicNotification], aid: Int?) {
        guard let aid else { return }
        for notification in notifications {
            guard let iid = database.accessory(aid: aid)?.services
                .first(where: { $0.type == notification.serviceType })?
                .characteristics.first(where: { $0.type == notification.characteristicType })?.iid else { continue }
            overrides[Self.key(aid: aid, iid: iid)] = notification.value
            notifyCallback(aid, iid, notification.value)
        }
    }

    func accessoryDatabase() async -> HAPAccessoryDatabase {
        database
    }

    /// Current persisted HomeKit Secure Video state for all cameras known to this delegate.
    func hksvStateSnapshot() -> [String: HKSVCameraRecordingState] {
        hksvStates
    }

    /// Recording pipeline inputs for a camera when HomeKit recording is switched on and configured.
    func recordingPipelineRequest(for cameraID: String) -> (selected: HKSVSelectedRecordingConfiguration, audioEnabled: Bool)? {
        guard let state = hksvStates[cameraID],
              state.recordingActive,
              state.homeKitCameraActive,
              let selected = state.selectedConfiguration else { return nil }
        return (selected, state.recordingAudioActive)
    }

    func readCharacteristic(_ request: HAPCharacteristicReadRequest) async -> HAPCharacteristicReadResult {
        homeKitDelegateLog.notice("HAP read aid=\(request.aid, privacy: .public) iid=\(request.iid, privacy: .public) char=\(request.characteristic.type, privacy: .public)")
        // HAP 9.75: event-only ProgrammableSwitchEvent reads always return null for IP accessories.
        if request.characteristic.type == HAPCharacteristicType.programmableSwitchEvent {
            return .successNull
        }
        if let cameraID = cameraIDByAID[request.aid], let handler = hksv1799Handlers[cameraID],
           let service = serviceType(aid: request.aid, iid: request.iid) {
            let result = await handler.handleRead(serviceType: service, characteristic: request.characteristic)
            if result != .failure(.unableToCommunicate) {
                return result
            }
        }
        if let cameraID = cameraIDByAID[request.aid], let handler = multiTierHandlers[cameraID],
           let service = serviceType(aid: request.aid, iid: request.iid) {
            let result = await handler.handleRead(serviceType: service, characteristic: request.characteristic)
            if result != .failure(.unableToCommunicate) {
                homeKitDelegateLog.notice("MultiTier read camera=\(cameraID, privacy: .public) char=\(request.characteristic.type, privacy: .public)")
                return result
            }
        }
        if let cameraID = cameraIDByAID[request.aid], let handler = webRTCHandlers[cameraID],
           serviceType(aid: request.aid, iid: request.iid) == "8033",
           request.characteristic.type == "8057" {
            return .success(.uint(UInt64(await handler.activeSessionCount)))
        }
        let key = Self.key(aid: request.aid, iid: request.iid)
        if let override = overrides[key] {
            return .success(override)
        }
        if let cameraID = cameraIDByAID[request.aid], let state = hksvStates[cameraID] {
            switch request.characteristic.type {
            case HAPCharacteristicType.selectedCameraRecordingConfiguration:
                return .success(.tlv8(state.selectedConfigurationData ?? Data()))
            case HAPCharacteristicType.homeKitCameraActive:
                return .success(.uint(state.homeKitCameraActive ? 1 : 0))
            case HAPCharacteristicType.eventSnapshotsActive:
                return .success(.uint(state.eventSnapshotsActive ? 1 : 0))
            case HAPCharacteristicType.periodicSnapshotsActive:
                return .success(.uint(state.periodicSnapshotsActive ? 1 : 0))
            case HAPCharacteristicType.recordingAudioActive:
                return .success(.uint(state.recordingAudioActive ? 1 : 0))
            case HAPCharacteristicType.statusActive:
                return .success(.bool(state.homeKitCameraActive))
            case HAPCharacteristicType.active
                where serviceType(aid: request.aid, iid: request.iid) == HAPServiceType.cameraRecordingManagement:
                return .success(.uint(state.recordingActive ? 1 : 0))
            default:
                break
            }
        }
        if request.characteristic.type == HAPCharacteristicType.setupEndpoints {
            return .success(.tlv8(HAPLegacySetupEndpointsResponse.notConfigured.encodedTLV))
        }
        if request.characteristic.type == HAPCharacteristicType.selectedCameraRecordingConfiguration {
            return .success(.tlv8(Data()))
        }
        guard let value = Self.convert(request.characteristic.value, format: request.characteristic.format) else {
            return .failure(.unableToCommunicate)
        }
        return .success(value)
    }

    func writeCharacteristic(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        homeKitDelegateLog.notice("HAP write aid=\(request.aid, privacy: .public) iid=\(request.iid, privacy: .public) char=\(request.characteristic.type, privacy: .public)")
        if let cameraID = cameraIDByAID[request.aid], let handler = hksv1799Handlers[cameraID],
           let service = serviceType(aid: request.aid, iid: request.iid) {
            let outcome = await handler.handleWrite(serviceType: service, characteristic: request.characteristic, value: request.value, responseRequested: request.responseRequested)
            if outcome.result.status != .unableToCommunicate {
                if outcome.result.status != .success {
                    // Types and lengths only: these writes carry keys.
                    var layout = "-"
                    if case .tlv8(let data)? = request.value, let tlv = try? TLV8(data: data) {
                        layout = tlv.items.map { "\($0.type):\($0.value.count)" }.joined(separator: ",")
                    }
                    homeKitDelegateLog.error("1799 write failed camera=\(cameraID, privacy: .public) char=\(request.characteristic.type, privacy: .public) status=\(String(describing: outcome.result.status), privacy: .public) tlv=\(layout, privacy: .public)")
                }
                apply1799Notifications(outcome.notifications, aid: request.aid)
                persist1799Switch(request, cameraID: cameraID, service: service)
                // Keep the multi-tier handler's StatusActive in sync when the
                // recording handler handled a HomeKitCameraActive write.
                if request.characteristic.type == HAPCharacteristicType.homeKitCameraActive,
                   let active = Self.boolValue(request.value) {
                    notifyMultiTierCameraActive(active, aid: request.aid)
                }
                return outcome.result
            }
        }
        if let cameraID = cameraIDByAID[request.aid], let handler = multiTierHandlers[cameraID],
           let service = serviceType(aid: request.aid, iid: request.iid) {
            let outcome = await handler.handleWrite(serviceType: service, characteristic: request.characteristic, value: request.value, responseRequested: request.responseRequested)
            if outcome.result.status != .unableToCommunicate {
                homeKitDelegateLog.notice("MultiTier write camera=\(cameraID, privacy: .public) char=\(request.characteristic.type, privacy: .public) status=\(outcome.result.status, privacy: .public)")
                apply1799Notifications(outcome.notifications, aid: request.aid)
                return outcome.result
            }
        }
        if let cameraID = cameraIDByAID[request.aid], webRTCHandlers[cameraID] != nil,
           serviceType(aid: request.aid, iid: request.iid) == "8033" {
            if request.characteristic.type == "8041", let enabled = Self.boolValue(request.value) {
                await webRTCHandlers[cameraID]?.setStreamingAllowed(enabled)
                return .success()
            }
            return await handleWebRTCWrite(request, cameraID: cameraID)
        }
        switch request.characteristic.type {
        case HAPCharacteristicType.identify:
            return .success()
        case HAPCharacteristicType.setupEndpoints:
            return handleSetupEndpoints(request)
        case HAPCharacteristicType.selectedRTPStreamConfiguration:
            return handleSelectedRTPStreamConfiguration(request)
        case HAPCharacteristicType.setupDataStreamTransport:
            return await handleSetupDataStreamTransport(request)
        case HAPCharacteristicType.selectedCameraRecordingConfiguration:
            return handleSelectedRecordingConfiguration(request)
        case HAPCharacteristicType.recordingAudioActive:
            return handleRecordingAudioActive(request)
        case HAPCharacteristicType.homeKitCameraActive:
            return handleHomeKitCameraActive(request)
        case HAPCharacteristicType.eventSnapshotsActive, HAPCharacteristicType.periodicSnapshotsActive:
            return handleSnapshotsActive(request)
        case HAPCharacteristicType.active
            where serviceType(aid: request.aid, iid: request.iid) == HAPServiceType.cameraRecordingManagement:
            return handleRecordingActive(request)
        default:
            return defaultWrite(request)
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
            homeKitDelegateLog.error("HAP snapshot unavailable camera=\(cameraID, privacy: .public) aid=\(snapshot.aid ?? 0, privacy: .public) size=\(snapshot.imageWidth, privacy: .public)x\(snapshot.imageHeight, privacy: .public)")
            return HAPCameraSnapshotResource.captureFailedResponse
        }
        homeKitDelegateLog.debug("HAP snapshot camera=\(cameraID, privacy: .public) aid=\(snapshot.aid ?? 0, privacy: .public) bytes=\(jpeg.count, privacy: .public)")
        return HAPCameraSnapshotResource.response(jpeg: jpeg)
    }

    /// Stops all active HomeKit streams for a camera whose pipeline is being restarted or stopped.
    func stopStreams(forPipelineCameraID cameraID: String) {
        let activeKeys = activeStreams
            .filter { $0.value.slot.cameraID == cameraID }
            .map(\.key)
        for key in activeKeys {
            stopActiveStream(slotKey: key)
        }
        let pendingKeys = pendingSetups
            .filter { $0.value.slot.cameraID == cameraID }
            .map(\.key)
        for key in pendingKeys {
            pendingSetupTimeouts.removeValue(forKey: key)?.cancel()
            if let pending = pendingSetups.removeValue(forKey: key) {
                pending.transport.close()
            }
        }
    }

    /// Stops all active streams (bridge disabled, restarted or app quitting).
    func shutdown() {
        for key in Array(activeStreams.keys) {
            stopActiveStream(slotKey: key, notifyAvailable: false)
        }
        for timeout in pendingSetupTimeouts.values {
            timeout.cancel()
        }
        pendingSetupTimeouts.removeAll()
        for pending in pendingSetups.values {
            pending.transport.close()
        }
        pendingSetups.removeAll()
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
        guard let slot = streamSlots.first(where: { $0.aid == request.aid && $0.setupIID == request.iid }) else {
            return .failure(.resourceDoesNotExist)
        }
        let cameraID = slot.cameraID
        if activeStreams[slot.key] != nil {
            let refusal = HAPLegacySetupEndpointsResponse.refuse(setup, status: .busy)
            overrides[Self.key(aid: slot.aid, iid: slot.setupIID)] = .tlv8(refusal.encodedTLV)
            return .success()
        }
        // HAP spec 9.92/11.9: bind local RTP/RTCP sockets now and report their ports in the
        // Accessory Address so the controller can send RTCP feedback (RR/PLI/TMMBR) back.
        let localAddress = localAddress(for: setup.controllerAddress)
        let controller = setup.controllerAddress
        let transport: HAPUDPRTPTransport
        do {
            transport = try HAPUDPRTPTransport(
                address: controller.address,
                videoPort: controller.videoRTPPort,
                audioPort: controller.audioRTPPort,
                ipVersion: controller.ipVersion,
                localAddress: localAddress
            )
        } catch {
            homeKitDelegateLog.error("SetupEndpoints socket bind failed camera=\(cameraID, privacy: .public) slot=\(slot.serviceIID, privacy: .public) controller=\(controller.address, privacy: .public) local=\(localAddress, privacy: .public) error=\(String(describing: error), privacy: .public)")
            return .failure(.unableToCommunicate)
        }
        homeKitDelegateLog.notice("SetupEndpoints camera=\(cameraID, privacy: .public) slot=\(slot.serviceIID, privacy: .public) controller=\(controller.address, privacy: .public):\(controller.videoRTPPort, privacy: .public)/\(controller.audioRTPPort, privacy: .public) local=\(localAddress, privacy: .public):\(transport.localVideoPort, privacy: .public)/\(transport.localAudioPort, privacy: .public)")
        if let previous = pendingSetups.removeValue(forKey: slot.key) {
            previous.transport.close()
        }
        pendingSetupTimeouts.removeValue(forKey: slot.key)?.cancel()
        let accessoryAddress = HAPLegacyEndpointAddress(
            ipVersion: controller.ipVersion,
            address: localAddress,
            videoRTPPort: transport.localVideoPort,
            audioRTPPort: transport.localAudioPort
        )
        let response = HAPLegacySetupEndpointsResponse.respond(
            to: setup,
            accessoryAddress: accessoryAddress
        )
        pendingSetups[slot.key] = PendingSetup(
            slot: slot,
            request: setup,
            response: response,
            transport: transport
        )
        schedulePendingSetupTimeout(slotKey: slot.key, sessionID: setup.sessionID)
        overrides[Self.key(aid: slot.aid, iid: slot.setupIID)] = .tlv8(response.encodedTLV)
        return .success()
    }

    private func handleSelectedRTPStreamConfiguration(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let selected = try? HAPLegacySelectedStreamConfiguration(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        guard let slot = streamSlots.first(where: { $0.aid == request.aid && $0.selectedIID == request.iid }) else {
            return .failure(.resourceDoesNotExist)
        }
        let cameraID = slot.cameraID
        overrides[Self.key(aid: slot.aid, iid: slot.selectedIID)] = .tlv8(data)
        let sessionID = selected.sessionControl.sessionID
        homeKitDelegateLog.notice("SelectedRTP camera=\(cameraID, privacy: .public) slot=\(slot.serviceIID, privacy: .public) command=\(String(describing: selected.sessionControl.command), privacy: .public) session=\(sessionID.uuidString, privacy: .public)")

        switch selected.sessionControl.command {
        case .end:
            stopActiveStream(slotKey: slot.key, matching: sessionID)
            if let pending = pendingSetups[slot.key], pending.request.sessionID == sessionID {
                pendingSetups.removeValue(forKey: slot.key)
                pendingSetupTimeouts.removeValue(forKey: slot.key)?.cancel()
                pending.transport.close()
            }
            if activeStreams[slot.key] == nil {
                setStreamingStatus(slot, state: .available)
            }
            return .success()
        case .suspend:
            // Keep the negotiated session alive; the streamer has no pause primitive and the
            // controller will send .end when it is done.
            return .success()
        case .resume:
            if activeStreams[slot.key]?.sessionID == sessionID { return .success() }
            return selected.video == nil ? .failure(.invalidValueInRequest) : startStream(slot: slot, selected: selected)
        case .reconfigure:
            if let active = activeStreams[slot.key], active.sessionID == sessionID {
                active.sink.reconfigure(video: selected.video)
                return .success()
            }
            return selected.video == nil ? .failure(.invalidValueInRequest) : startStream(slot: slot, selected: selected)
        case .start:
            return startStream(slot: slot, selected: selected)
        }
    }

    private func startStream(
        slot: StreamSlot,
        selected: HAPLegacySelectedStreamConfiguration
    ) -> HAPCharacteristicWriteResult {
        let cameraID = slot.cameraID
        let sessionID = selected.sessionControl.sessionID
        guard let pending = pendingSetups[slot.key], pending.request.sessionID == sessionID else {
            return .failure(.invalidValueInRequest)
        }
        guard let video = selected.video else {
            return .failure(.invalidValueInRequest)
        }
        guard let videoKeys = pending.response.videoSRTP?.srtpKeys,
              let audioKeys = pending.response.audioSRTP?.srtpKeys else {
            return .failure(.unableToCommunicate)
        }
        let cachedParameterSets = mediaRouter.cachedParameterSets(for: cameraID)
        let nativeSize = nativeVideoSize(cameraID)
        let passThroughNative = Self.canPassThroughNative(
            video: video,
            nativeSize: nativeSize,
            audioPacketTime: selected.audio?.packetTime,
            hasParameterSets: cachedParameterSets != nil
        )
        let videoTranscoder: HAPLegacyVideoTranscoder?
        if passThroughNative {
            videoTranscoder = nil
        } else {
            guard let transcodeConfiguration = HAPLegacyVideoTranscodeConfiguration(selected: video) else {
                return .failure(.invalidValueInRequest)
            }
            do {
                videoTranscoder = try HAPLegacyVideoTranscoder(configuration: transcodeConfiguration)
            } catch {
                homeKitDelegateLog.error("Live video encoder unavailable camera=\(cameraID, privacy: .public) error=\(String(describing: error), privacy: .public)")
                return .failure(.unableToCommunicate)
            }
        }
        let transport = pending.transport
        // Keep the pending transport for the lifetime of the stream.
        pendingSetupTimeouts.removeValue(forKey: slot.key)?.cancel()
        stopActiveStream(slotKey: slot.key, notifyAvailable: false)
        var configuration = HAPLegacyStreamerConfiguration.make(
            selected: selected,
            setupResponse: pending.response,
            parameterSets: passThroughNative ? cachedParameterSets : nil
        )
        // The pending-setup session owns the bound UDP sockets so a restarted RTP stream can
        // reuse the same local ports; they are closed when the HAP session ends.
        configuration.closeTransportOnStop = false
        let feedbackHandler: @Sendable (HAPRTCPFeedback) -> Void = { [weak self, weak videoTranscoder] feedback in
            switch feedback {
            case .keyFrameRequested(let channel) where channel == .video:
                if let videoTranscoder {
                    videoTranscoder.requestKeyFrame()
                } else {
                    // Pass-through mode: forward the controller's request to the camera.
                    Task { @MainActor [weak self] in
                        self?.keyFrameRequest(cameraID)
                    }
                }
            case .packetLoss(let channel, let fractionLost) where channel == .video:
                if fractionLost > 0.01 {
                    videoTranscoder?.noteCongestion()
                }
            case .bitrateLimit(let channel, let bitrateBps) where channel == .video:
                videoTranscoder?.setExternalBitrateCap(bitrateBps)
            default:
                break
            }
        }
        let streamer = HAPLegacyStreamer(
            configuration: configuration,
            videoSRTPKeys: videoKeys,
            audioSRTPKeys: audioKeys,
            transport: transport,
            feedbackHandler: feedbackHandler,
            controllerVideoSRTPKeys: pending.request.videoSRTP.srtpKeys,
            controllerAudioSRTPKeys: pending.request.audioSRTP.srtpKeys
        )
        transport.setRTCPHandler { [weak streamer] datagram, channel in
            guard let streamer else { return }
            Task {
                await streamer.handleRTCP(datagram, channel: channel)
            }
        }
        let audioEncoder = Self.makeAudioEncoder(selected.audio)
        // Two-way audio (Talk): doorbell cameras with an ONVIF backchannel. The controller sends
        // Opus talkback packets to this stream's audio port; forward them to the camera.
        var talkbackBridge: ONVIFTalkbackBridge?
        if let audio = selected.audio, let url = talkbackURL(cameraID) {
            let sampleRate = audio.sampleRateHertz ?? 16_000
            let bridge = ONVIFTalkbackBridge(
                url: url,
                sampleRate: sampleRate,
                packetTimeMs: Int(audio.packetTime)
            )
            if bridge.isSupported {
                talkbackBridge = bridge
                Task { [weak streamer] in
                    await streamer?.setTalkbackHandler { packet in
                        Task {
                            await bridge.handleOpusPacket(packet)
                        }
                    }
                }
                homeKitDelegateLog.notice("Talkback armed camera=\(cameraID, privacy: .public) rate=\(sampleRate, privacy: .public) packetTime=\(audio.packetTime, privacy: .public)")
            } else {
                homeKitDelegateLog.error("Talkback decoder unavailable camera=\(cameraID, privacy: .public) rate=\(sampleRate, privacy: .public)")
            }
        }
        let sink = HomeKitCameraStreamSink(
            streamer: streamer,
            audioEncoder: audioEncoder,
            videoTranscoder: videoTranscoder,
            audioPacketTime: selected.audio?.packetTime,
            talkback: talkbackBridge
        )
        homeKitDelegateLog.notice("StartStream camera=\(cameraID, privacy: .public) slot=\(slot.serviceIID, privacy: .public) selected=\(video.width, privacy: .public)x\(video.height, privacy: .public)@\(video.frameRate, privacy: .public) profile=\(video.profileID, privacy: .public) level=\(video.level, privacy: .public) maxKbps=\(video.rtp.maximumBitrate, privacy: .public) mtu=\(video.rtp.maximumMTU ?? 0, privacy: .public) audioPacketTime=\(selected.audio?.packetTime ?? 0, privacy: .public) native=\(nativeSize?.width ?? 0, privacy: .public)x\(nativeSize?.height ?? 0, privacy: .public) mode=\(passThroughNative ? "passthrough" : "transcode", privacy: .public)")
        activeStreams[slot.key] = ActiveStream(slot: slot, sessionID: sessionID, sink: sink)
        if passThroughNative {
            let replayed = mediaRouter.setPassThroughSink(sink, id: slot.key, for: cameraID)
            homeKitDelegateLog.notice("Replayed cached GOP camera=\(cameraID, privacy: .public) frames=\(replayed, privacy: .public)")
            if replayed == 0 {
                keyFrameRequest(cameraID)
            }
        } else {
            mediaRouter.setSink(sink, id: slot.key, for: cameraID)
        }
        setStreamingStatus(slot, state: .inUse)
        return .success()
    }

    /// Forward native H.264 without re-encoding, even when the Home app selected a lower
    /// resolution (Scrypted's HomeKit plugin does the same). Remote sessions (60 ms audio
    /// packets) and Apple Watch-sized requests still transcode to bound bandwidth.
    private static func canPassThroughNative(
        video: HAPLegacySelectedVideoParameters,
        nativeSize: (width: Int, height: Int)?,
        audioPacketTime: UInt8?,
        hasParameterSets: Bool
    ) -> Bool {
        guard nativeSize != nil, hasParameterSets,
              video.codecType == HAPLegacySelectedVideoParameters.codecH264,
              video.width >= 640,
              (audioPacketTime ?? 20) < 60 else { return false }
        return true
    }

    @discardableResult
    private func stopActiveStream(
        slotKey: String,
        matching sessionID: UUID? = nil,
        notifyAvailable: Bool = true
    ) -> Bool {
        guard let active = activeStreams[slotKey] else { return false }
        if let sessionID, active.sessionID != sessionID { return false }
        activeStreams.removeValue(forKey: slotKey)
        mediaRouter.setSink(nil, id: slotKey, for: active.slot.cameraID)
        if let stats = active.sink.videoStatistics {
            homeKitDelegateLog.notice("Live video stats camera=\(active.slot.cameraID, privacy: .public) slot=\(active.slot.serviceIID, privacy: .public) enqueued=\(stats.enqueuedFrames, privacy: .public) encoded=\(stats.encodedFrames, privacy: .public) queueDropped=\(stats.droppedFrames, privacy: .public) bitrate=\(stats.currentBitRate, privacy: .public)")
        }
        active.sink.stop()
        if notifyAvailable {
            setStreamingStatus(active.slot, state: .available)
        }
        homeKitDelegateLog.notice("StopStream camera=\(active.slot.cameraID, privacy: .public) slot=\(active.slot.serviceIID, privacy: .public) session=\(active.sessionID.uuidString, privacy: .public)")
        return true
    }

    /// Closes a negotiated-but-never-started media setup after 30 seconds so abandoned
    /// `SetupEndpoints` exchanges do not keep UDP sockets and 1 MB socket buffers allocated.
    private func schedulePendingSetupTimeout(slotKey: String, sessionID: UUID) {
        pendingSetupTimeouts[slotKey] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self else { return }
            guard let pending = self.pendingSetups[slotKey],
                  pending.request.sessionID == sessionID else { return }
            self.pendingSetups.removeValue(forKey: slotKey)
            self.pendingSetupTimeouts.removeValue(forKey: slotKey)
            pending.transport.close()
            homeKitDelegateLog.notice("PendingSetup timed out camera=\(pending.slot.cameraID, privacy: .public) slot=\(pending.slot.serviceIID, privacy: .public)")
        }
    }

    private func setStreamingStatus(_ slot: StreamSlot, state: HAPLegacyStreamingState) {
        let value = HAPLegacyStreamingStatus(state: state).encodedTLV
        overrides[Self.key(aid: slot.aid, iid: slot.statusIID)] = .tlv8(value)
        notifyCallback(slot.aid, slot.statusIID, .tlv8(value))
    }

    private func characteristicIID(aid: Int, type: String) -> Int? {
        database.accessory(aid: aid)?.services
            .flatMap(\.characteristics)
            .first { $0.type == type }?
            .iid
    }

    private func serviceType(aid: Int, iid: Int) -> String? {
        database.accessory(aid: aid)?.services.first { service in
            service.iid == iid || service.characteristics.contains(where: { $0.iid == iid })
        }?.type
    }

    /// Chooses the local address the system routes to the controller. This also covers
    /// controllers on excluded/local virtual interfaces (such as the Mac's own HomeKit daemon);
    /// falling back to the same-subnet heuristic only if the routing lookup fails.
    private func localAddress(for controller: HAPLegacyEndpointAddress) -> String {
        if let routed = HAPNetwork.routedLocalAddress(
            to: controller.address,
            port: controller.videoRTPPort,
            ipVersion: controller.ipVersion
        ) {
            return routed
        }
        switch controller.ipVersion {
        case .ipv4:
            let candidates = HAPNetwork.localIPv4Addresses()
            if let peerPrefix = Self.ipv4Prefix24(controller.address),
               let match = candidates.first(where: { Self.ipv4Prefix24($0) == peerPrefix }) {
                return match
            }
            return candidates.first ?? controller.address
        case .ipv6:
            return HAPNetwork.localIPv6Addresses().first ?? controller.address
        }
    }

    private static func ipv4Prefix24(_ address: String) -> String? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        return parts.prefix(3).joined(separator: ".")
    }

    private static func makeAudioEncoder(_ audio: HAPLegacySelectedAudioParameters?) -> HAPAudioEncoder? {
        // The advertised legacy profile offers Opus; other codecs fall back to video-only.
        guard let audio, audio.codecType == HAPLegacySelectedAudioParameters.codecOpus else { return nil }
        let sampleRate = audio.sampleRateHertz.flatMap { $0 == 16_000 || $0 == 24_000 ? $0 : nil } ?? 16_000
        let channels = min(max(Int(audio.channels), 1), 2)
        // HAP packets can request 20, 30, 40 or 60 ms. AudioToolbox supports 10/20/40/60 ms
        // packets directly; 30 ms is assembled by HAPOpusPacketRepacketizer from 10 ms frames.
        let requestedPacketTime = Int(audio.packetTime)
        let encoderPacketTime: Int
        switch requestedPacketTime {
        case 10, 20, 40, 60: encoderPacketTime = requestedPacketTime
        case 30: encoderPacketTime = 10
        default: encoderPacketTime = 20
        }
        return HAPAudioEncoder(configuration: HAPAudioEncoderConfiguration(
            codec: .opus,
            sampleRate: sampleRate,
            channels: channels,
            bitrate: channels > 1 ? 48_000 : 32_000,
            opusPacketTimeMs: encoderPacketTime
        ))
    }

    // MARK: - HomeKit Secure Video (classic Camera Recording Management)

    private func handleSetupDataStreamTransport(_ request: HAPCharacteristicWriteRequest) async -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let cameraID = cameraIDByAID[request.aid],
              let sharedSecret = request.pairVerifySharedSecret else {
            return .failure(.unableToCommunicate)
        }
        do {
            let response = try await dataStreamServer.handleSetupDataStreamTransportWrite(
                data,
                hapSharedSecret: sharedSecret,
                context: cameraID
            )
            overrides[Self.key(aid: request.aid, iid: request.iid)] = .tlv8(response)
            homeKitDelegateLog.notice("HDS transport setup camera=\(cameraID, privacy: .public) bytes=\(response.count, privacy: .public)")
            return .success(.tlv8(response))
        } catch {
            homeKitDelegateLog.error("HDS transport setup failed camera=\(cameraID, privacy: .public) \(String(describing: error), privacy: .public)")
            return .failure(.invalidValueInRequest)
        }
    }

    private func handleSelectedRecordingConfiguration(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard case .tlv8(let data)? = request.value,
              let cameraID = cameraIDByAID[request.aid] else {
            return .failure(.invalidValueInRequest)
        }
        guard let selected = try? HKSVSelectedRecordingConfiguration(tlv: data) else {
            return .failure(.invalidValueInRequest)
        }
        var state = stateForCamera(cameraID)
        state.selectedConfigurationData = data
        setState(state, cameraID: cameraID)
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .tlv8(data)
        _ = selected
        return .success()
    }

    private func handleRecordingActive(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard let cameraID = cameraIDByAID[request.aid],
              let active = Self.boolValue(request.value) else {
            return .failure(.invalidValueInRequest)
        }
        var state = stateForCamera(cameraID)
        state.recordingActive = active
        setState(state, cameraID: cameraID)
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .uint(active ? 1 : 0)
        return .success()
    }

    /// The 17.99 handler keeps these in memory; store them so they survive a restart.
    private func persist1799Switch(_ request: HAPCharacteristicWriteRequest, cameraID: String, service: String) {
        guard let enabled = Self.boolValue(request.value) else { return }
        var state = stateForCamera(cameraID)
        switch request.characteristic.type {
        case HAPCharacteristicType.homeKitCameraActive:
            state.homeKitCameraActive = enabled
        case HAPCharacteristicType.active where service == HAPServiceType.cameraRecordingManagement:
            state.recordingActive = enabled
        case HAPCharacteristicType.recordingAudioActive:
            state.recordingAudioActive = enabled
        default:
            return
        }
        setState(state, cameraID: cameraID)
    }

    private func handleRecordingAudioActive(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard let cameraID = cameraIDByAID[request.aid],
              let enabled = Self.boolValue(request.value) else {
            return .failure(.invalidValueInRequest)
        }
        var state = stateForCamera(cameraID)
        state.recordingAudioActive = enabled
        setState(state, cameraID: cameraID)
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .uint(enabled ? 1 : 0)
        return .success()
    }

    private func handleHomeKitCameraActive(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard let cameraID = cameraIDByAID[request.aid],
              let active = Self.boolValue(request.value) else {
            return .failure(.invalidValueInRequest)
        }
        var state = stateForCamera(cameraID)
        state.homeKitCameraActive = active
        setState(state, cameraID: cameraID)
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .uint(active ? 1 : 0)
        // The MotionSensor StatusActive mirrors the camera's activity detection switch.
        if let statusIID = characteristicIID(aid: request.aid, type: HAPCharacteristicType.statusActive) {
            overrides[Self.key(aid: request.aid, iid: statusIID)] = .bool(active)
        }
        notifyMultiTierCameraActive(active, aid: request.aid)
        return .success()
    }

    /// Forwards a HomeKitCameraActive change to the camera's multi-tier handler so
    /// its `StatusActive` (streamingEnabled && homeKitCameraActive) stays in sync.
    private func notifyMultiTierCameraActive(_ active: Bool, aid: Int) {
        guard let cameraID = cameraIDByAID[aid], let handler = multiTierHandlers[cameraID] else { return }
        Task { @MainActor in
            let notifications = await handler.setCameraActive(active)
            self.apply1799Notifications(notifications, aid: aid)
        }
    }

    private func handleSnapshotsActive(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
        guard let cameraID = cameraIDByAID[request.aid],
              let enabled = Self.boolValue(request.value) else {
            return .failure(.invalidValueInRequest)
        }
        var state = stateForCamera(cameraID)
        if request.characteristic.type == HAPCharacteristicType.eventSnapshotsActive {
            state.eventSnapshotsActive = enabled
        } else {
            state.periodicSnapshotsActive = enabled
        }
        setState(state, cameraID: cameraID)
        overrides[Self.key(aid: request.aid, iid: request.iid)] = .uint(enabled ? 1 : 0)
        return .success()
    }

    private func defaultWrite(_ request: HAPCharacteristicWriteRequest) -> HAPCharacteristicWriteResult {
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

    private func stateForCamera(_ cameraID: String) -> HKSVCameraRecordingState {
        hksvStates[cameraID] ?? HKSVCameraRecordingState()
    }

    private func setState(_ state: HKSVCameraRecordingState, cameraID: String) {
        hksvStates[cameraID] = state
        onHKSVStateChange(cameraID, state)
    }

    private static func boolValue(_ value: HAPCharacteristicValue?) -> Bool? {
        switch value {
        case .bool(let flag): return flag
        case .uint(let raw) where raw == 0 || raw == 1: return raw == 1
        case .int(let raw) where raw == 0 || raw == 1: return raw == 1
        default: return nil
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
