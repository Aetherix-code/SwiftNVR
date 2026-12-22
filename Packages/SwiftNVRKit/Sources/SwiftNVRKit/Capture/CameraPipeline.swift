import CoreGraphics
import CoreImage
import CoreVideo
import Foundation

// MARK: - Public types

/// A preview frame prepared for the UI (BGRA → CGImage).
public struct VideoFrame: @unchecked Sendable {
    public let image: CGImage
    public let timestamp: Date

    public init(image: CGImage, timestamp: Date = Date()) {
        self.image = image
        self.timestamp = timestamp
    }
}

public enum PipelineStatus: Sendable, Equatable {
    case idle
    case connecting
    case streaming(width: Int, height: Int)
    case failed(String)

    public var isStreaming: Bool {
        if case .streaming = self { return true }
        return false
    }

    public var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// An object followed across frames by the tracker.
public struct TrackedDetection: Sendable, Hashable, Identifiable {
    public let id: Int
    public let objectClass: ObjectClass
    public let confidence: Double
    /// Top-left normalized bounding box.
    public let boundingBox: CGRect
    public let text: String?
    public let framesSeen: Int

    public init(id: Int, objectClass: ObjectClass, confidence: Double, boundingBox: CGRect, text: String? = nil, framesSeen: Int = 1) {
        self.id = id
        self.objectClass = objectClass
        self.confidence = confidence
        self.boundingBox = boundingBox
        self.text = text
        self.framesSeen = framesSeen
    }

    public var confidenceText: String { String(format: "%.2f", confidence) }

    public var label: String { "\(objectClass.identifier) \(confidenceText)" }

    public func asBoundingBox() -> BoundingBox {
        BoundingBox(
            x: Double(boundingBox.minX),
            y: Double(boundingBox.minY),
            width: Double(boundingBox.width),
            height: Double(boundingBox.height),
            label: label
        )
    }
}

public enum TrackerEventKind: Sendable {
    case started, updated, ended
}

public struct TrackerEvent: Sendable {
    public let kind: TrackerEventKind
    public let track: TrackedDetection
    public let timestamp: Date

    public init(kind: TrackerEventKind, track: TrackedDetection, timestamp: Date) {
        self.kind = kind
        self.track = track
        self.timestamp = timestamp
    }
}

/// One update produced by a camera pipeline: status, an optional preview frame, the currently
/// active tracks and any tracker events (started / ended) raised by this frame.
public struct PipelineUpdate: Sendable {
    public let status: PipelineStatus
    public let frame: VideoFrame?
    public let activeTracks: [TrackedDetection]
    public let trackerEvents: [TrackerEvent]
    public let frameIndex: Int
    /// Time spent in Apple Vision for the detection run on this frame, in milliseconds.
    public let detectionLatencyMs: Double?

    public init(
        status: PipelineStatus,
        frame: VideoFrame? = nil,
        activeTracks: [TrackedDetection] = [],
        trackerEvents: [TrackerEvent] = [],
        frameIndex: Int = 0,
        detectionLatencyMs: Double? = nil
    ) {
        self.status = status
        self.frame = frame
        self.activeTracks = activeTracks
        self.trackerEvents = trackerEvents
        self.frameIndex = frameIndex
        self.detectionLatencyMs = detectionLatencyMs
    }
}

// MARK: - Tracker

/// Lightweight IoU tracker. Confirms a track after `minFramesToConfirm` matching frames and ends it
/// after `maxMissedFrames` consecutive frames without a match.
public struct ObjectTracker: Sendable {
    public var iouThreshold: Double
    public var maxMissedFrames: Int
    public var minFramesToConfirm: Int

    private struct Track {
        var id: Int
        var objectClass: ObjectClass
        var box: CGRect
        var confidence: Double
        var text: String?
        var framesSeen: Int
        var missed: Int
        var confirmed: Bool
    }

    private var tracks: [Track] = []
    private var nextID = 1

    public init(iouThreshold: Double = 0.3, maxMissedFrames: Int = 5, minFramesToConfirm: Int = 2) {
        self.iouThreshold = iouThreshold
        self.maxMissedFrames = maxMissedFrames
        self.minFramesToConfirm = minFramesToConfirm
    }

    /// Tracks that are currently confirmed.
    public var activeTracks: [TrackedDetection] {
        tracks.filter(\.confirmed).map(Self.snapshot)
    }

    public mutating func update(
        detections: [Detection],
        timestamp: Date = Date()
    ) -> (active: [TrackedDetection], events: [TrackerEvent]) {
        var events: [TrackerEvent] = []

        // Greedy matching by IoU within the same object class.
        var pairs: [(track: Int, detection: Int, iou: Double)] = []
        for (trackIndex, track) in tracks.enumerated() {
            for (detectionIndex, detection) in detections.enumerated() where detection.objectClass == track.objectClass {
                let value = Self.iou(track.box, detection.boundingBox)
                if value >= iouThreshold {
                    pairs.append((trackIndex, detectionIndex, value))
                }
            }
        }
        pairs.sort { $0.iou > $1.iou }

        var matchedTracks = Set<Int>()
        var matchedDetections = Set<Int>()
        var updated = tracks

        for pair in pairs {
            guard !matchedTracks.contains(pair.track), !matchedDetections.contains(pair.detection) else { continue }
            matchedTracks.insert(pair.track)
            matchedDetections.insert(pair.detection)

            let detection = detections[pair.detection]
            updated[pair.track].box = detection.boundingBox
            updated[pair.track].confidence = detection.confidence
            updated[pair.track].text = detection.text
            updated[pair.track].framesSeen += 1
            updated[pair.track].missed = 0

            if !updated[pair.track].confirmed && updated[pair.track].framesSeen >= minFramesToConfirm {
                updated[pair.track].confirmed = true
                events.append(TrackerEvent(kind: .started, track: Self.snapshot(updated[pair.track]), timestamp: timestamp))
            } else if updated[pair.track].confirmed {
                events.append(TrackerEvent(kind: .updated, track: Self.snapshot(updated[pair.track]), timestamp: timestamp))
            }
        }

        var survivors: [Track] = []
        for (trackIndex, var track) in tracks.enumerated() {
            if matchedTracks.contains(trackIndex) {
                survivors.append(updated[trackIndex])
            } else {
                track.missed += 1
                if track.missed > maxMissedFrames {
                    if track.confirmed {
                        events.append(TrackerEvent(kind: .ended, track: Self.snapshot(track), timestamp: timestamp))
                    }
                } else {
                    survivors.append(track)
                }
            }
        }

        // Unmatched detections start new tracks.
        for (detectionIndex, detection) in detections.enumerated() where !matchedDetections.contains(detectionIndex) {
            var track = Track(
                id: nextID,
                objectClass: detection.objectClass,
                box: detection.boundingBox,
                confidence: detection.confidence,
                text: detection.text,
                framesSeen: 1,
                missed: 0,
                confirmed: false
            )
            nextID += 1
            if minFramesToConfirm <= 1 {
                track.confirmed = true
                events.append(TrackerEvent(kind: .started, track: Self.snapshot(track), timestamp: timestamp))
            }
            survivors.append(track)
        }

        tracks = survivors
        return (activeTracks, events)
    }

    /// Ends every confirmed track (e.g. when the stream stops).
    public mutating func finish(timestamp: Date = Date()) -> [TrackerEvent] {
        let events = tracks.filter(\.confirmed).map {
            TrackerEvent(kind: .ended, track: Self.snapshot($0), timestamp: timestamp)
        }
        tracks = []
        return events
    }

    private static func snapshot(_ track: Track) -> TrackedDetection {
        TrackedDetection(
            id: track.id,
            objectClass: track.objectClass,
            confidence: track.confidence,
            boundingBox: track.box,
            text: track.text,
            framesSeen: track.framesSeen
        )
    }

    private static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let intersection = a.intersection(b)
        guard !intersection.isNull, !intersection.isEmpty else { return 0 }
        let intersectionArea = Double(intersection.width * intersection.height)
        let unionArea = Double(a.width * a.height + b.width * b.height) - intersectionArea
        return unionArea > 0 ? intersectionArea / unionArea : 0
    }
}

// MARK: - Settings box

/// Thread-safe holder so settings changes apply to a running pipeline without restarting it.
public final class PipelineSettings: @unchecked Sendable {
    private let lock = NSLock()
    private var settings: AppSettings

    public init(_ settings: AppSettings) {
        self.settings = settings
    }

    public func update(_ settings: AppSettings) {
        lock.lock()
        self.settings = settings
        lock.unlock()
    }

    public func snapshot() -> AppSettings {
        lock.lock()
        defer { lock.unlock() }
        return settings
    }
}

// MARK: - Regions

/// Thread-safe holder for a camera's zones and masks, so edits apply to a running pipeline.
public final class RegionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var regions: [CameraRegion]

    public init(_ regions: [CameraRegion] = []) {
        self.regions = regions
    }

    public func update(_ regions: [CameraRegion]) {
        lock.lock()
        self.regions = regions
        lock.unlock()
    }

    public func snapshot() -> [CameraRegion] {
        lock.lock()
        defer { lock.unlock() }
        return regions
    }
}

/// Applies a camera's regions to detected objects: enabled masks drop detections whose center
/// falls inside them; when enabled zones exist, only detections inside a zone are kept.
public struct RegionFilter: Sendable {
    public var zones: [CameraRegion]
    public var masks: [CameraRegion]

    public init(regions: [CameraRegion]) {
        zones = regions.filter { $0.enabled && $0.kind == .zone }
        masks = regions.filter { $0.enabled && $0.kind == .mask }
    }

    public func apply(to detections: [Detection]) -> [Detection] {
        detections.filter { detection in
            let center = NormalizedPoint(x: detection.boundingBox.midX, y: detection.boundingBox.midY)
            if masks.contains(where: { $0.contains(center) }) { return false }
            if zones.isEmpty { return true }
            return zones.contains(where: { $0.contains(center) })
        }
    }

    /// Name of the enabled zone containing `point`, if any.
    public func zoneName(at point: NormalizedPoint) -> String? {
        zones.first(where: { $0.contains(point) })?.name
    }
}

// MARK: - Pipeline

/// End-to-end camera pipeline built only on Apple frameworks:
/// RTSP over Network.framework → H.264 depacketizer → VideoToolbox decoder →
/// Apple Vision detection → region filtering → IoU tracker.
public final class CameraPipeline: @unchecked Sendable {
    public let cameraName: String
    public let url: RTSPURL
    public let settings: PipelineSettings
    public let regions: RegionBox

    public init(name: String, url: RTSPURL, settings: AppSettings, regions: [CameraRegion] = []) {
        self.cameraName = name
        self.url = url
        self.settings = PipelineSettings(settings)
        self.regions = RegionBox(regions)
    }

    public init(name: String, url: RTSPURL, settingsBox: PipelineSettings, regions: RegionBox = RegionBox([])) {
        self.cameraName = name
        self.url = url
        self.settings = settingsBox
        self.regions = regions
    }

    /// Starts the pipeline. Cancelling the consuming task (or the stream's termination) stops it.
    public func updates() -> AsyncStream<PipelineUpdate> {
        AsyncStream { continuation in
            let task = Task.detached(priority: .userInitiated) { [self] in
                await run(continuation: continuation)
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func emit(
        _ continuation: AsyncStream<PipelineUpdate>.Continuation,
        status: PipelineStatus,
        frame: VideoFrame? = nil,
        active: [TrackedDetection] = [],
        events: [TrackerEvent] = [],
        index: Int = 0,
        latency: Double? = nil
    ) {
        continuation.yield(PipelineUpdate(
            status: status,
            frame: frame,
            activeTracks: active,
            trackerEvents: events,
            frameIndex: index,
            detectionLatencyMs: latency
        ))
    }

    private func run(continuation: AsyncStream<PipelineUpdate>.Continuation) async {
        emit(continuation, status: .connecting)
        let client = RTSPClient(url: url)
        do {
            try await withTaskCancellationHandler {
                try await runLoop(client: client, continuation: continuation)
            } onCancel: {
                client.stop()
            }
        } catch {
            if Task.isCancelled {
                emit(continuation, status: .idle)
            } else if let captureError = error as? CaptureError, case .connectionClosed = captureError {
                emit(continuation, status: .idle)
            } else {
                emit(continuation, status: .failed(error.localizedDescription))
            }
        }
        client.stop()
        continuation.finish()
    }

    private func runLoop(client: RTSPClient, continuation: AsyncStream<PipelineUpdate>.Continuation) async throws {
        let info = try await client.start()
        var width = info.width ?? 0
        var height = info.height ?? 0
        var streaming = PipelineStatus.streaming(width: width, height: height)
        emit(continuation, status: streaming)

        let decoder = H264Decoder()
        if !info.sps.isEmpty || !info.pps.isEmpty {
            _ = try? decoder.decode(accessUnit: info.sps + info.pps)
        }

        var depacketizer = H264Depacketizer()
        var accessUnit: [Data] = []
        var tracker = ObjectTracker()
        let ciContext = CIContext(options: nil)

        var frameIndex = 0
        var lastPreviewAt = Date.distantPast
        var lastDetectionAt = Date.distantPast

        while let packet = try await client.nextPacket() {
            if Task.isCancelled { break }
            guard let result = depacketizer.push(packet) else { continue }
            accessUnit.append(contentsOf: result.nalUnits)
            guard result.endOfAccessUnit else { continue }

            let decoded = try decoder.decode(accessUnit: accessUnit)
            accessUnit.removeAll(keepingCapacity: true)
            guard let pixelBuffer = decoded.last else { continue }

            // The SDP does not always carry frame dimensions; use the decoded frame size.
            let frameWidth = CVPixelBufferGetWidth(pixelBuffer)
            let frameHeight = CVPixelBufferGetHeight(pixelBuffer)
            if frameWidth > 0, frameHeight > 0, frameWidth != width || frameHeight != height {
                width = frameWidth
                height = frameHeight
                streaming = .streaming(width: width, height: height)
            }

            frameIndex += 1
            let now = Date()
            let settings = settings.snapshot()

            // Preview frame for the UI, throttled to at most 8 fps.
            var preview: VideoFrame?
            if now.timeIntervalSince(lastPreviewAt) >= 1.0 / 8.0,
               let image = Self.makeCGImage(from: pixelBuffer, context: ciContext) {
                preview = VideoFrame(image: image, timestamp: now)
                lastPreviewAt = now
            }

            // Detection at the configured rate.
            var active = tracker.activeTracks
            var events: [TrackerEvent] = []
            var latency: Double?
            let interval = 1.0 / Double(max(1, settings.detectionFPS))
            if now.timeIntervalSince(lastDetectionAt) >= interval {
                lastDetectionAt = now
                let detector = VisionDetector(settings: settings)
                let began = Date()
                let rawDetections = try await detector.detect(in: pixelBuffer)
                latency = Date().timeIntervalSince(began) * 1000

                // Zones and masks filter what counts as an object.
                let filtered = RegionFilter(regions: regions.snapshot()).apply(to: rawDetections)
                let output = tracker.update(detections: filtered, timestamp: now)
                active = output.active
                events = output.events
            }

            emit(continuation, status: streaming, frame: preview, active: active, events: events, index: frameIndex, latency: latency)
        }

        let finalEvents = tracker.finish()
        emit(continuation, status: .idle, active: [], events: finalEvents, index: frameIndex)
    }

    private static func makeCGImage(from pixelBuffer: CVPixelBuffer, context: CIContext) -> CGImage? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let rect = CGRect(
            x: 0,
            y: 0,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer)
        )
        return context.createCGImage(image, from: rect)
    }
}
