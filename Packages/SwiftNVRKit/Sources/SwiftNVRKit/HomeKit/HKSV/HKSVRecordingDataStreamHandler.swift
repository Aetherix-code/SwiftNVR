import CoreMedia
import Foundation
import os

/// A camera's fragmented-MP4 recording feed: the classic pipeline or the 17.99 buffer.
public protocol HKSVRecordingSource: Actor {
    func attachRecording() -> HKSVRecordingStreamAttachment
    func detachStream(id: UUID)
}

/// Serves HomeKit Secure Video recording streams over HomeKit Data Stream (`dataSend`).
///
/// The home hub opens a `dataSend.open` request (`type: "ipcamera.recording"`) on the HDS
/// connection whose `Setup Data Stream Transport` session belongs to a camera. This handler
/// answers the open, then sends the camera pipeline's fMP4 initialization segment, its
/// prebuffer fragments and every subsequent fragment as `dataSend.data` events, chunked to the
/// 256 KiB HDS chunk size. A hub `dataSend.close` / `dataSend.ack`, a closed HDS connection or
/// `closeStream` ends the stream. One stream per camera is active at a time.
private let hdsHandlerLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HomeKit")

public actor HKSVRecordingDataStreamHandler {
    private struct ActiveStream {
        let cameraID: String
        let streamID: UInt64
        let connection: HAPDataStreamConnection
        let pipeline: any HKSVRecordingSource
        let attachmentID: UUID
        var task: Task<Void, Never>?
    }

    private var activeByCamera: [String: ActiveStream] = [:]
    private var pendingOpens: Set<String> = []

    public init() {}

    /// Number of recording streams currently open.
    public func activeStreamCount() -> Int {
        activeByCamera.count
    }

    /// Camera ID of the active recording stream on a connection, if any.
    public func activeCameraID(forConnection connectionID: UUID) -> String? {
        activeByCamera.first(where: { $0.value.connection.id == connectionID })?.key
    }

    // MARK: - HDS dataSend handlers

    /// Handles a controller `dataSend.open` request for `ipcamera.recording`, and for
    /// `ipcamera.snapshot`, the only way a 17.99 camera is asked for snapshots.
    public func handleOpenRequest(
        connection: HAPDataStreamConnection,
        message: HDSMessage,
        snapshotProvider: (@Sendable (_ cameraID: String, _ width: Int, _ height: Int) async -> Data?)? = nil,
        pipelineProvider: @escaping @Sendable (String) async -> (any HKSVRecordingSource)?
    ) async {
        guard let requestID = message.id else { return }
        guard let cameraID = await connection.sessionContext else {
            hdsHandlerLog.error("HDS open rejected: no camera session context")
            await reject(connection: connection, requestID: requestID, reason: .notAllowed)
            return
        }
        hdsHandlerLog.notice("HDS open request camera=\(cameraID, privacy: .public) id=\(requestID, privacy: .public)")
        let request = HDSOpenRequest(message: message)
        if let open = request, open.type == HDSOpenRequest.cameraSnapshotType {
            await sendSnapshot(connection: connection, requestID: requestID, open: open, cameraID: cameraID, provider: snapshotProvider)
            return
        }
        guard let open = request,
              open.target == HDSOpenRequest.controllerTarget || open.target == "home hub",
              open.type == HDSOpenRequest.cameraRecordingType else {
            await reject(connection: connection, requestID: requestID, reason: .unexpectedFailure)
            return
        }
        guard activeByCamera[cameraID] == nil, !pendingOpens.contains(cameraID) else {
            hdsHandlerLog.notice("HDS open rejected busy camera=\(cameraID, privacy: .public)")
            await reject(connection: connection, requestID: requestID, reason: .busy)
            return
        }
        pendingOpens.insert(cameraID)
        defer { pendingOpens.remove(cameraID) }

        let clock = ContinuousClock()
        let started = clock.now
        guard let pipeline = await pipelineProvider(cameraID) else {
            hdsHandlerLog.error("HDS open rejected: no HKSV pipeline camera=\(cameraID, privacy: .public)")
            await reject(connection: connection, requestID: requestID, reason: .notAllowed)
            return
        }
        let found = clock.now
        do {
            try await connection.send(HDSDataSend.openResponse(requestID: requestID))
        } catch {
            return
        }
        let responded = clock.now
        let attachment = await pipeline.attachRecording()
        let attached = clock.now
        if attached - started > .seconds(1) {
            hdsHandlerLog.notice("HDS open slow camera=\(cameraID, privacy: .public) lookup=\(String(describing: found - started), privacy: .public) send=\(String(describing: responded - found), privacy: .public) attach=\(String(describing: attached - responded), privacy: .public)")
        }
        hdsHandlerLog.notice("HDS open accepted camera=\(cameraID, privacy: .public) stream=\(open.streamID, privacy: .public) init=\(attachment.initializationSegment?.count ?? 0, privacy: .public) prebuffer=\(attachment.bufferedSegments.count, privacy: .public)")
        activeByCamera[cameraID] = ActiveStream(
            cameraID: cameraID,
            streamID: open.streamID,
            connection: connection,
            pipeline: pipeline,
            attachmentID: attachment.id,
            task: nil
        )
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runStream(
                cameraID: cameraID,
                connection: connection,
                streamID: open.streamID,
                pipeline: pipeline,
                attachment: attachment
            )
        }
        if activeByCamera[cameraID]?.attachmentID == attachment.id {
            activeByCamera[cameraID]?.task = task
        } else {
            task.cancel()
        }
    }

    private func sendSnapshot(
        connection: HAPDataStreamConnection,
        requestID: UInt64,
        open: HDSOpenRequest,
        cameraID: String,
        provider: (@Sendable (String, Int, Int) async -> Data?)?
    ) async {
        let width = open.metadata?["imageWidth"]?.intValue.map(Int.init) ?? 1280
        let height = open.metadata?["imageHeight"]?.intValue.map(Int.init) ?? 720
        guard let jpeg = await provider?(cameraID, width, height) else {
            hdsHandlerLog.error("HDS snapshot unavailable camera=\(cameraID, privacy: .public)")
            await reject(connection: connection, requestID: requestID, reason: .unexpectedFailure)
            return
        }
        do {
            try await connection.send(HDSDataSend.openResponse(requestID: requestID))
            for event in HDSDataSend.snapshotEvents(streamID: open.streamID, jpeg: jpeg) {
                try await connection.send(event)
            }
            hdsHandlerLog.notice("HDS snapshot sent camera=\(cameraID, privacy: .public) requested=\(width, privacy: .public)x\(height, privacy: .public) bytes=\(jpeg.count, privacy: .public)")
        } catch {
            hdsHandlerLog.error("HDS snapshot send failed camera=\(cameraID, privacy: .public) error=\(String(describing: error), privacy: .public)")
        }
    }

    /// Handles a controller `dataSend.close` event.
    public func handleCloseEvent(connection: HAPDataStreamConnection, message: HDSMessage) async {
        guard let parsed = HDSDataSend.parseCloseEvent(message) else { return }
        hdsHandlerLog.notice("HDS hub close event stream=\(parsed.streamID, privacy: .public) reason=\(parsed.reason?.rawValue ?? 255, privacy: .public)")
        await handleHubEnd(connection: connection, streamID: parsed.streamID)
    }

    /// Handles a controller `dataSend.ack` event. Hubs send it when they have received
    /// `endOfStream`; like HAP-NodeJS and HAP-python, it ends the stream.
    public func handleAckEvent(connection: HAPDataStreamConnection, message: HDSMessage) async {
        guard let parsed = HDSDataSend.parseAckEvent(message) else { return }
        hdsHandlerLog.notice("HDS hub ack stream=\(parsed.streamID, privacy: .public)")
        await handleHubEnd(connection: connection, streamID: parsed.streamID)
    }

    /// Ends any stream running on a closed HDS connection.
    public func connectionClosed(connectionID: UUID) async {
        let cameraIDs = activeByCamera.filter { $0.value.connection.id == connectionID }.map(\.key)
        if !cameraIDs.isEmpty {
            hdsHandlerLog.notice("HDS connection closed active=\(cameraIDs.joined(separator: ","), privacy: .public)")
        }
        for cameraID in cameraIDs {
            await stopStream(cameraID: cameraID, reason: .normal, notifyHub: false)
        }
    }

    /// Closes the camera's active recording stream (if any), telling the hub why.
    public func closeStream(cameraID: String, reason: HDSCloseReason) async {
        await stopStream(cameraID: cameraID, reason: reason, notifyHub: true)
    }

    /// Closes every active recording stream.
    public func closeAll() async {
        for cameraID in Array(activeByCamera.keys) {
            await stopStream(cameraID: cameraID, reason: .cancelled, notifyHub: true)
        }
    }

    // MARK: - Streaming

    private func handleHubEnd(connection: HAPDataStreamConnection, streamID: UInt64) async {
        guard let cameraID = await connection.sessionContext,
              let active = activeByCamera[cameraID],
              active.connection.id == connection.id,
              active.streamID == streamID else { return }
        await stopStream(cameraID: cameraID, reason: .normal, notifyHub: false)
    }

    private func reject(
        connection: HAPDataStreamConnection,
        requestID: UInt64,
        reason: HDSCloseReason
    ) async {
        try? await connection.send(HDSDataSend.openProtocolErrorResponse(requestID: requestID, reason: reason))
    }

    private func runStream(
        cameraID: String,
        connection: HAPDataStreamConnection,
        streamID: UInt64,
        pipeline: any HKSVRecordingSource,
        attachment: HKSVRecordingStreamAttachment
    ) async {
        var sequenceNumber: UInt64 = 1
        var sentInitialization = false
        var sentFragments = 0
        var sentBytes = 0
        var closeReasonToSend: HDSCloseReason? = .cancelled
        // Each recording stream starts its own presentation timeline at zero. The pipeline's
        // muxer runs continuously for the prebuffer, so its fragments carry decode times
        // relative to pipeline start; the hub expects the media timeline of a new recording
        // to begin at zero (as fresh ffmpeg/HAP recording pipelines produce).
        var timelineOrigin = attachment.bufferedSegments.first.flatMap {
            HKSVMediaSegment.earliestPresentationTime(in: $0)
        }
        var mfhdSequence: UInt32 = 1
        do {
            if let initSegment = attachment.initializationSegment {
                try await sendFragment(
                    connection: connection,
                    streamID: streamID,
                    data: initSegment,
                    dataType: .mediaInitialization,
                    sequenceNumber: sequenceNumber
                )
                sentInitialization = true
                sequenceNumber += 1
                sentBytes += initSegment.count
            }
            for segment in attachment.bufferedSegments {
                if Task.isCancelled { break }
                guard sentInitialization else { break }
                let payload = rebasedSegment(
                    segment,
                    timelineOrigin: &timelineOrigin,
                    mfhdSequence: &mfhdSequence
                )
                try await sendFragment(
                    connection: connection,
                    streamID: streamID,
                    data: payload,
                    dataType: .mediaFragment,
                    sequenceNumber: sequenceNumber
                )
                sentFragments += 1
                sentBytes += payload.count
                sequenceNumber += 1
            }
            hdsHandlerLog.notice("HDS sent prebuffer camera=\(cameraID, privacy: .public) fragments=\(sentFragments, privacy: .public) bytes=\(sentBytes, privacy: .public)")
            if !Task.isCancelled {
                streamLoop: for await event in attachment.events {
                    if Task.isCancelled { break }
                    switch event {
                    case .initialization(let data):
                        guard !sentInitialization else { continue }
                        try await sendFragment(
                            connection: connection,
                            streamID: streamID,
                            data: data,
                            dataType: .mediaInitialization,
                            sequenceNumber: sequenceNumber
                        )
                        sentInitialization = true
                        sequenceNumber += 1
                        sentBytes += data.count
                    case .segment(let segment):
                        guard sentInitialization else { continue }
                        let payload = rebasedSegment(
                            segment,
                            timelineOrigin: &timelineOrigin,
                            mfhdSequence: &mfhdSequence
                        )
                        try await sendFragment(
                            connection: connection,
                            streamID: streamID,
                            data: payload,
                            dataType: .mediaFragment,
                            sequenceNumber: sequenceNumber
                        )
                        sentFragments += 1
                        sentBytes += payload.count
                        sequenceNumber += 1
                    case .failed:
                        hdsHandlerLog.error("HDS pipeline failed camera=\(cameraID, privacy: .public)")
                        closeReasonToSend = .unexpectedFailure
                        break streamLoop
                    }
                }
            }
        } catch {
            hdsHandlerLog.error("HDS stream error camera=\(cameraID, privacy: .public) error=\(String(describing: error), privacy: .public)")
            closeReasonToSend = nil
        }
        hdsHandlerLog.notice("HDS stream finished camera=\(cameraID, privacy: .public) fragments=\(sentFragments, privacy: .public) bytes=\(sentBytes, privacy: .public) closeReason=\(closeReasonToSend?.rawValue ?? 255, privacy: .public)")
        await finishActiveStream(
            cameraID: cameraID,
            attachmentID: attachment.id,
            pipeline: pipeline,
            closeReason: closeReasonToSend,
            connection: connection,
            streamID: streamID
        )
    }

    private func rebasedSegment(
        _ segment: HKSVMediaSegment,
        timelineOrigin: inout CMTime?,
        mfhdSequence: inout UInt32
    ) -> Data {
        let origin: CMTime
        if let timelineOrigin {
            origin = timelineOrigin
        } else {
            origin = HKSVMediaSegment.earliestPresentationTime(in: segment) ?? .zero
            timelineOrigin = origin
        }
        var payload = segment.rebased(sequenceNumber: mfhdSequence, presentationOrigin: origin)
        if let prft = segment.producerReferenceTimeBox(presentationOrigin: origin) {
            payload = prft + payload
        }
        mfhdSequence &+= 1
        return payload
    }

    private func sendFragment(
        connection: HAPDataStreamConnection,
        streamID: UInt64,
        data: Data,
        dataType: HDSDataSendPacketType,
        sequenceNumber: UInt64
    ) async throws {
        let events = HDSDataSend.dataEvents(
            streamID: streamID,
            dataType: dataType,
            dataSequenceNumber: sequenceNumber,
            data: data,
            endOfStream: false
        )
        for event in events {
            if Task.isCancelled { throw CancellationError() }
            try await connection.send(event)
        }
    }

    private func finishActiveStream(
        cameraID: String,
        attachmentID: UUID,
        pipeline: any HKSVRecordingSource,
        closeReason: HDSCloseReason?,
        connection: HAPDataStreamConnection,
        streamID: UInt64
    ) async {
        guard let active = activeByCamera[cameraID], active.attachmentID == attachmentID else { return }
        activeByCamera[cameraID] = nil
        if let closeReason {
            try? await connection.send(HDSDataSend.closeEvent(streamID: streamID, reason: closeReason))
        }
        await pipeline.detachStream(id: attachmentID)
    }

    private func stopStream(cameraID: String, reason: HDSCloseReason, notifyHub: Bool) async {
        guard let active = activeByCamera.removeValue(forKey: cameraID) else { return }
        active.task?.cancel()
        if notifyHub {
            try? await active.connection.send(
                HDSDataSend.closeEvent(streamID: active.streamID, reason: reason)
            )
        }
        await active.pipeline.detachStream(id: active.attachmentID)
    }
}
