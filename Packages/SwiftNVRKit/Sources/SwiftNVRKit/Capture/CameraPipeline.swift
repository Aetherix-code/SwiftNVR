import Accelerate
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import IOSurface
import VideoToolbox
import os

// MARK: - Public types

/// A preview frame prepared for the UI (BGRA → CGImage).
public struct VideoFrame: @unchecked Sendable {
    public let image: CGImage
    /// IOSurface backing `image` (when the frame was produced by the GPU pixel-transfer
    /// preview path). Assigning this directly to `CALayer.contents` lets CoreAnimation display
    /// it without re-rendering the CGImage on the main thread.
    public let surface: IOSurface?
    public let timestamp: Date

    public init(image: CGImage, surface: IOSurface? = nil, timestamp: Date = Date()) {
        self.image = image
        self.surface = surface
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
    public let tags: [String]

    public init(
        id: Int,
        objectClass: ObjectClass,
        confidence: Double,
        boundingBox: CGRect,
        text: String? = nil,
        framesSeen: Int = 1,
        tags: [String] = []
    ) {
        self.id = id
        self.objectClass = objectClass
        self.confidence = confidence
        self.boundingBox = boundingBox
        self.text = text
        self.framesSeen = framesSeen
        self.tags = tags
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
    /// Decoded PCM audio for one AAC access unit, when the camera has an audio track.
    public let audio: AudioChunk?

    public init(
        status: PipelineStatus,
        frame: VideoFrame? = nil,
        activeTracks: [TrackedDetection] = [],
        trackerEvents: [TrackerEvent] = [],
        frameIndex: Int = 0,
        detectionLatencyMs: Double? = nil,
        audio: AudioChunk? = nil
    ) {
        self.status = status
        self.frame = frame
        self.activeTracks = activeTracks
        self.trackerEvents = trackerEvents
        self.frameIndex = frameIndex
        self.detectionLatencyMs = detectionLatencyMs
        self.audio = audio
    }
}

// MARK: - Streaming taps

/// One compressed access unit handed to the pipeline's video tap (for live streaming, e.g.
/// HomeKit `CameraRTPStreamManagement`).
///
/// - `nalUnits` are the same NAL units without length prefixes that `StreamRecorder` receives.
///   For H.264: SPS/PPS (type 7/8), optional access unit delimiters (type 9) and the slice NAL
///   units (IDR type 5 / non-IDR type 1). For HEVC: VPS/SPS/PPS (types 32/33/34), optional
///   access unit delimiters (type 35) and the slice NAL units (IDR types 19/20 and other VCL
///   types 0...23). The first access unit produced after the pipeline starts is seeded with
///   the parameter sets from the RTSP SDP when the stream itself does not repeat them
///   in-band, so consumers that need in-band parameter sets can rely on the first access unit
///   carrying them. Later in-band parameter-set NAL units are passed through unchanged.
/// - `timestamp` is the same monotonic presentation timestamp (90 kHz timescale, starting at zero)
///   used for stream-copy recording, so audio/video can be aligned to one clock.
/// - `isKeyframe` is true for access units containing an IDR slice (H.264 type 5; HEVC
///   types 19/20). Access units that only carry parameter sets (or other non-slice NAL units)
///   have `isKeyframe == false`.
public struct EncodedVideoFrame: Sendable {
    public enum Codec: Sendable, Equatable, Hashable {
        case h264
        case hevc
    }

    public let codec: Codec
    public let nalUnits: [Data]
    public let timestamp: CMTime
    public let isKeyframe: Bool

    public init(nalUnits: [Data], timestamp: CMTime, isKeyframe: Bool, codec: Codec = .h264) {
        self.nalUnits = nalUnits
        self.timestamp = timestamp
        self.isKeyframe = isKeyframe
        self.codec = codec
    }

    /// NAL unit type of a raw NAL unit for the given codec, or `nil` for empty input.
    public static func nalType(of nal: Data, codec: Codec) -> Int? {
        guard let first = nal.first else { return nil }
        switch codec {
        case .h264: return Int(first & 0x1F)
        case .hevc: return Int((first >> 1) & 0x3F)
        }
    }

    /// True when `nal` is a parameter-set NAL unit for the given codec
    /// (H.264 SPS 7 / PPS 8; HEVC VPS 32 / SPS 33 / PPS 34).
    public static func isParameterSet(_ nal: Data, codec: Codec) -> Bool {
        guard let type = nalType(of: nal, codec: codec) else { return false }
        switch codec {
        case .h264: return type == 7 || type == 8
        case .hevc: return type == 32 || type == 33 || type == 34
        }
    }

    /// True when `nal` is a coded-picture (VCL / slice) NAL unit for the given codec.
    public static func isCodedPicture(_ nal: Data, codec: Codec) -> Bool {
        guard let type = nalType(of: nal, codec: codec) else { return false }
        switch codec {
        case .h264: return (1...5).contains(type)
        case .hevc: return (0...23).contains(type)
        }
    }

    /// True when `nal` is an IDR (keyframe) NAL unit for the given codec
    /// (H.264 type 5; HEVC types 19/20).
    public static func isKeyframeNal(_ nal: Data, codec: Codec) -> Bool {
        guard let type = nalType(of: nal, codec: codec) else { return false }
        switch codec {
        case .h264: return type == 5
        case .hevc: return type == 19 || type == 20
        }
    }

    /// True when the access unit contains a parameter-set NAL unit (H.264 SPS/PPS,
    /// HEVC VPS/SPS/PPS).
    public var containsParameterSets: Bool {
        nalUnits.contains { Self.isParameterSet($0, codec: codec) }
    }

    /// True when the access unit contains a coded-picture NAL unit.
    public var hasPicture: Bool {
        nalUnits.contains { Self.isCodedPicture($0, codec: codec) }
    }

    /// True when the access unit is non-empty and every NAL unit in it is a parameter set.
    public var isParameterSetOnly: Bool {
        !nalUnits.isEmpty && nalUnits.allSatisfy { Self.isParameterSet($0, codec: codec) }
    }
}

/// One decoded video frame handed to the pipeline's decoded-frame tap.
///
/// `pixelBuffer` is the decoded frame (NV12 / 420v for the H.264 reader loop). The struct keeps the
/// pixel buffer alive for the duration of the tap callback, even if the callback hands it off to
/// another queue synchronously; consumers that keep it longer must retain it themselves (the
/// pipeline recycles decoder output buffers once the reader loop moves on).
/// `timestamp` is the same monotonic presentation timestamp (90 kHz timescale, starting at zero)
/// used by `EncodedVideoFrame.timestamp` and `AudioTapChunk.timestamp`.
public struct DecodedVideoFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let timestamp: CMTime

    public init(pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        self.pixelBuffer = pixelBuffer
        self.timestamp = timestamp
    }
}

/// One decoded PCM audio chunk handed to the pipeline's audio tap (for live streaming audio
/// encoding, e.g. Opus / AAC-ELD for HomeKit). Fires for every decoded AAC/G.711 chunk regardless
/// of whether a UI is consuming `PipelineUpdate.audio` from `updates()`.
///
/// `chunk` is non-interleaved Float32 PCM from the AAC or G.711 decoder (G.711 is upsampled to
/// 16 kHz). `timestamp` is on the same monotonic presentation timeline as
/// `EncodedVideoFrame.timestamp`; for audio it uses the audio RTP clock as its timescale
/// (e.g. 8000/16000 for AAC/G.711 clock rates), so convert with `CMTimeGetSeconds` or
/// `CMTimeConvertScale` when comparing with video timestamps.
public struct AudioTapChunk: Sendable {
    public let chunk: AudioChunk
    public let timestamp: CMTime

    public init(chunk: AudioChunk, timestamp: CMTime) {
        self.chunk = chunk
        self.timestamp = timestamp
    }
}

/// One raw encoded audio packet handed to the pipeline's encoded-audio tap, before any
/// PCM decoding. Fires for every Opus RTP packet (the RTP payload as-is) and for every
/// AAC access unit produced by the MPEG4-GENERIC depacketizer (raw access unit, no ADTS
/// framing), whenever the tap is set — independently of the recorder, the decoded
/// `AudioTapChunk` tap and live audio preview. G.711 (PCMA/PCMU) has no encoded form here
/// and never fires this tap; its PCM fallback remains the `AudioTapChunk` path.
///
/// `timestamp` is on the same monotonic presentation timeline as `EncodedVideoFrame.timestamp`
/// and `AudioTapChunk.timestamp` (anchored on the last video presentation time before the
/// first audio packet), so encoded audio can be muxed against the video ring directly.
///
/// `sampleRate`, `channels` and `audioSpecificConfig` are SDP metadata (from `info.audio`)
/// attached by the pipeline so a consumer can build a CMAF audio track without a separate
/// lookup; they default to `nil` for frames constructed synthetically.
public struct EncodedAudioFrame: Sendable, Equatable {
    public enum Codec: Sendable, Equatable, Hashable {
        case opus
        case aac
    }

    public let codec: Codec
    /// Raw codec packet: Opus RTP payload as-is, or a raw AAC access unit without ADTS.
    public let data: Data
    public let timestamp: CMTime
    /// SDP clock rate (Opus: 48000; AAC: the `rtpmap` rate), when known.
    public let sampleRate: Int?
    /// SDP channel count, when known.
    public let channels: Int?
    /// AAC AudioSpecificConfig from the SDP `config=` fmtp parameter; `nil` for Opus.
    public let audioSpecificConfig: Data?

    public init(
        codec: Codec,
        data: Data,
        timestamp: CMTime,
        sampleRate: Int? = nil,
        channels: Int? = nil,
        audioSpecificConfig: Data? = nil
    ) {
        self.codec = codec
        self.data = data
        self.timestamp = timestamp
        self.sampleRate = sampleRate
        self.channels = channels
        self.audioSpecificConfig = audioSpecificConfig
    }

    public var isAAC: Bool { codec == .aac }
    public var isOpus: Bool { codec == .opus }
}

// MARK: - Tracker

/// Lightweight IoU tracker. Confirms a track after `minFramesToConfirm` matching frames and ends it
/// after `maxMissedFrames` consecutive frames without a match.
///
/// Vehicles are special: a parked car is still a salient, classifiable object in every
/// frame, so without a movement check it would hold a vehicle event open forever. A vehicle
/// track therefore only confirms once its box has moved significantly, and ends after
/// `staticVehicleFrames` consecutive frames without significant movement. Once a vehicle
/// has gone static, its anchor box is suppressed so the same parked vehicle does not
/// immediately start (and end) a new track on the next frame.
public struct ObjectTracker: Sendable {
    public var iouThreshold: Double
    public var maxMissedFrames: Int
    public var minFramesToConfirm: Int
    /// Consecutive frames without significant movement before a vehicle track ends.
    public var staticVehicleFrames: Int

    private struct Track {
        var id: Int
        var objectClass: ObjectClass
        var box: CGRect
        var confidence: Double
        var text: String?
        var tags: [String]
        var framesSeen: Int
        var missed: Int
        var confirmed: Bool
        /// Last box at which a vehicle was considered to have moved (vehicle tracks only).
        var anchorBox: CGRect
        /// Frames since the anchor moved (vehicle tracks only).
        var stillFrames: Int
        /// Whether a vehicle track has moved significantly at least once (vehicle tracks only).
        var hasMoved: Bool
    }

    private var tracks: [Track] = []
    /// Anchor boxes of vehicles that have gone static; detections near one are dropped
    /// until they move significantly away from it.
    private var suppressedVehicleAnchors: [CGRect] = []
    private var nextID = 1

    public init(
        iouThreshold: Double = 0.3,
        maxMissedFrames: Int = 5,
        minFramesToConfirm: Int = 2,
        staticVehicleFrames: Int = 15
    ) {
        self.iouThreshold = iouThreshold
        self.maxMissedFrames = maxMissedFrames
        self.minFramesToConfirm = minFramesToConfirm
        self.staticVehicleFrames = staticVehicleFrames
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
                // Motion boxes can jump/resize as movement changes: keep updating the existing
                // Motion track instead of starting overlapping Motion events.
                let threshold = detection.objectClass == .motion ? 0.0 : iouThreshold
                if value >= threshold {
                    pairs.append((trackIndex, detectionIndex, value))
                }
            }
        }
        pairs.sort { $0.iou > $1.iou }

        var matchedTracks = Set<Int>()
        var matchedDetections = Set<Int>()
        var endedStaticTracks = Set<Int>()
        var updated = tracks

        for pair in pairs {
            guard !matchedTracks.contains(pair.track), !matchedDetections.contains(pair.detection) else { continue }
            matchedTracks.insert(pair.track)
            matchedDetections.insert(pair.detection)

            let detection = detections[pair.detection]
            updated[pair.track].box = detection.boundingBox
            updated[pair.track].confidence = detection.confidence
            updated[pair.track].text = detection.text
            updated[pair.track].tags = detection.tags
            updated[pair.track].framesSeen += 1
            updated[pair.track].missed = 0

            // Vehicles must actually move: a parked car keeps matching the same
            // box forever, so count still frames against the movement anchor.
            if updated[pair.track].objectClass == .vehicle {
                if Self.vehicleMoved(from: updated[pair.track].anchorBox, to: detection.boundingBox) {
                    updated[pair.track].anchorBox = detection.boundingBox
                    updated[pair.track].stillFrames = 0
                    updated[pair.track].hasMoved = true
                } else {
                    updated[pair.track].stillFrames += 1
                }
            }

            // A vehicle confirms only after it has moved; other classes confirm
            // on frame count alone.
            let confirmable = updated[pair.track].objectClass != .vehicle || updated[pair.track].hasMoved
            if !updated[pair.track].confirmed && confirmable && updated[pair.track].framesSeen >= minFramesToConfirm {
                updated[pair.track].confirmed = true
                events.append(TrackerEvent(kind: .started, track: Self.snapshot(updated[pair.track]), timestamp: timestamp))
            } else if updated[pair.track].confirmed && !(updated[pair.track].objectClass == .vehicle
                && updated[pair.track].stillFrames > staticVehicleFrames) {
                events.append(TrackerEvent(kind: .updated, track: Self.snapshot(updated[pair.track]), timestamp: timestamp))
            }

            // A confirmed vehicle that has sat still long enough ends here, and
            // its anchor is suppressed so the parked car does not restart a
            // track on the next frame.
            if updated[pair.track].objectClass == .vehicle && updated[pair.track].stillFrames > staticVehicleFrames {
                endedStaticTracks.insert(pair.track)
                if updated[pair.track].confirmed {
                    events.append(TrackerEvent(kind: .ended, track: Self.snapshot(updated[pair.track]), timestamp: timestamp))
                }
                suppressedVehicleAnchors.append(updated[pair.track].anchorBox)
            }
        }

        var survivors: [Track] = []
        for (trackIndex, var track) in tracks.enumerated() {
            if endedStaticTracks.contains(trackIndex) {
                continue
            } else if matchedTracks.contains(trackIndex) {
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

        // Unmatched detections start new tracks. A vehicle detection still
        // sitting on a suppressed (parked) anchor is dropped; one that has
        // moved away from every anchor clears the suppression and starts fresh.
        for (detectionIndex, detection) in detections.enumerated() where !matchedDetections.contains(detectionIndex) {
            if detection.objectClass == .vehicle {
                var suppressed = false
                suppressedVehicleAnchors.removeAll { anchor in
                    if Self.vehicleMoved(from: anchor, to: detection.boundingBox) {
                        return true // Moved away: clear this suppression.
                    }
                    suppressed = true
                    return false
                }
                if suppressed { continue }
            }
            var track = Track(
                id: nextID,
                objectClass: detection.objectClass,
                box: detection.boundingBox,
                confidence: detection.confidence,
                text: detection.text,
                tags: detection.tags,
                framesSeen: 1,
                missed: 0,
                confirmed: false,
                anchorBox: detection.boundingBox,
                stillFrames: 0,
                hasMoved: false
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
        suppressedVehicleAnchors = []
        return events
    }

    private static func snapshot(_ track: Track) -> TrackedDetection {
        TrackedDetection(
            id: track.id,
            objectClass: track.objectClass,
            confidence: track.confidence,
            boundingBox: track.box,
            text: track.text,
            framesSeen: track.framesSeen,
            tags: track.tags
        )
    }

    /// Significant movement for a vehicle: the box center shifts by more than
    /// 2% of the frame or 12% of the box size, whichever is larger. Saliency
    /// boxes jitter by a few pixels frame to frame; a driving car moves far more.
    private static func vehicleMoved(from anchor: CGRect, to box: CGRect) -> Bool {
        abs(box.midX - anchor.midX) > max(0.02, anchor.width * 0.12)
            || abs(box.midY - anchor.midY) > max(0.02, anchor.height * 0.12)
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

/// Thread-safe holder for an optional streaming tap closure. `current()` is a single lock +
/// optional copy on the reader loop, so the overhead is negligible when no tap is installed.
private final class TapBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var tap: (@Sendable (Value) -> Void)?

    func set(_ newTap: (@Sendable (Value) -> Void)?) {
        lock.lock()
        tap = newTap
        lock.unlock()
    }

    func current() -> (@Sendable (Value) -> Void)? {
        lock.lock()
        defer { lock.unlock() }
        return tap
    }
}

/// Thread-safe boolean flag (used to feed detection activity into the recorder).
private final class ActivityFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(value: Bool = false) {
        self.value = value
    }

    func set(_ newValue: Bool) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    var current: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Thread-safe UI preview settings: minimum interval between frames (0 = every frame) and the
/// maximum output dimension used when converting a decoded frame into a CGImage.
private final class PreviewSettingsBox: @unchecked Sendable {
    struct Settings {
        var interval: TimeInterval
        var maxDimension: Int
    }

    private let lock = NSLock()
    private var interval: TimeInterval = 0
    private var maxDimension: Int = CameraPipeline.defaultPreviewMaxDimension
    private var previewRequested = false

    func requestPreview() {
        lock.lock()
        previewRequested = true
        lock.unlock()
    }

    func takePreviewRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let requested = previewRequested
        previewRequested = false
        return requested
    }

    func setInterval(_ newValue: TimeInterval) {
        lock.lock()
        interval = max(0, newValue)
        lock.unlock()
    }

    func setMaxDimension(_ newValue: Int) {
        lock.lock()
        maxDimension = min(3_840, max(320, newValue))
        lock.unlock()
    }

    var current: Settings {
        lock.lock()
        defer { lock.unlock() }
        return Settings(interval: interval, maxDimension: maxDimension)
    }
}

/// Thread-safe timestamp of the last RTP packet received by a pipeline.
private final class ActivityClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()

    func touch() {
        lock.lock()
        last = Date()
        lock.unlock()
    }

    func secondsSinceTouch() -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(last)
    }
}

/// Thread-safe holder for the active `RTSPClient`, so external callers (e.g. the HomeKit
/// bridge) can send RTCP feedback such as key-frame requests to the camera.
private final class ClientBox: @unchecked Sendable {
    private let lock = NSLock()
    private var client: RTSPClient?

    func set(_ newClient: RTSPClient?) {
        lock.lock()
        client = newClient
        lock.unlock()
    }

    func current() -> RTSPClient? {
        lock.lock()
        defer { lock.unlock() }
        return client
    }
}

/// Thread-safe holder for the video codec of the connected stream, published once `DESCRIBE`
/// has been parsed. Used to avoid H.264 pass-through of an HEVC source.
private final class VideoCodecBox: @unchecked Sendable {
    private let lock = NSLock()
    private var codec: EncodedVideoFrame.Codec?

    func set(_ newCodec: EncodedVideoFrame.Codec) {
        lock.lock()
        codec = newCodec
        lock.unlock()
    }

    func current() -> EncodedVideoFrame.Codec? {
        lock.lock()
        defer { lock.unlock() }
        return codec
    }
}

/// Thread-safe holder for the most recently captured audio pass-through codec info,
/// published by the reader loop once `DESCRIBE` has been parsed.
private final class AudioCodecInfoBox: @unchecked Sendable {
    private let lock = NSLock()
    private var info: CameraAudioCodecInfo?

    func set(_ newInfo: CameraAudioCodecInfo?) {
        lock.lock()
        info = newInfo
        lock.unlock()
    }

    func current() -> CameraAudioCodecInfo? {
        lock.lock()
        defer { lock.unlock() }
        return info
    }
}

/// Latest decoded frame handed from the reader loop to the detection task.
private final class DetectionMailbox: @unchecked Sendable {
    struct Item {
        let pixelBuffer: CVPixelBuffer
        let presentationTime: CMTime
        let frameIndex: Int
    }

    private let lock = NSLock()
    private var latest: Item?

    func put(_ item: Item) {
        lock.lock()
        latest = item
        lock.unlock()
    }

    func take() -> Item? {
        lock.lock()
        defer { lock.unlock() }
        let item = latest
        latest = nil
        return item
    }
}

/// Tracker state shared between the detection task and the reader loop.
private final class TrackerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tracker = ObjectTracker()

    func update(detections: [Detection], at date: Date) -> (active: [TrackedDetection], events: [TrackerEvent]) {
        lock.lock()
        defer { lock.unlock() }
        return tracker.update(detections: detections, timestamp: date)
    }

    var active: [TrackedDetection] {
        lock.lock()
        defer { lock.unlock() }
        return tracker.activeTracks
    }

    func finish(at date: Date) -> [TrackerEvent] {
        lock.lock()
        defer { lock.unlock() }
        return tracker.finish(timestamp: date)
    }
}

/// Pipeline status shared between the reader loop and the detection task.
/// Preview and status state of one stream, touched only on its decode queue.
private final class DecodedOutputState: @unchecked Sendable {
    var width: Int
    var height: Int
    var lastPreviewDate = Date.distantPast

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

private final class StatusBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PipelineStatus

    init(_ value: PipelineStatus) {
        self.value = value
    }

    func set(_ value: PipelineStatus) {
        lock.lock()
        self.value = value
        lock.unlock()
    }

    var current: PipelineStatus {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Presentation clock smoothing

/// Converts camera RTP timestamps into a smooth, monotonic 90 kHz presentation clock.
///
/// Many cameras assign RTP timestamps in bursts (several frames a few milliseconds apart followed
/// by a long gap) even though capture is at a steady rate. Passing those raw deltas to a live RTP
/// sender or fragmented-MP4 writer makes playback visibly stutter. This smoother advances a
/// paced clock by the camera's recent mean frame interval while phase-locking it to the raw
/// RTP clock (bounded correction per frame), so motion plays evenly and stays aligned to the
/// camera's long-term clock/audio without drifting.
struct VideoTimestampSmoother: Sendable {
    private static let clockRate = 90_000.0
    private static let windowSize = 61
    private static let phaseGain = 0.05
    private static let maxCorrectionFraction = 0.03
    private static let nominalSlewFraction = 0.05
    private static let maxLagTicks = 90_000.0

    private var lastRTPTimestamp: UInt32?
    private var rawElapsedTicks: Double = 0
    private var smoothedTicks: Double = 0
    private var nominalTicks: Double?
    private var recentDeltas: [Int64] = []

    mutating func next(timestamp: UInt32) -> CMTime {
        if let last = lastRTPTimestamp {
            let maxDelta = Int64(Self.clockRate) * 10
            // Signed, so a timestamp that steps backwards is subtracted again instead of
            // inflating the elapsed time.
            var delta = Int64(Int32(bitPattern: timestamp &- last))
            if delta < -maxDelta || delta > maxDelta {
                delta = Int64(nominalTicks ?? 3_000)
            }
            recentDeltas.append(delta)
            if recentDeltas.count > Self.windowSize {
                recentDeltas.removeFirst(recentDeltas.count - Self.windowSize)
            }
            rawElapsedTicks += Double(delta)
            // The mean, not the median: uneven frame intervals put the median well off the
            // real frame rate, and the bounded phase correction cannot make up the difference.
            let mean = Double(recentDeltas.reduce(0, +)) / Double(recentDeltas.count)
            let nominal: Double
            if let current = nominalTicks {
                let slew = current * Self.nominalSlewFraction
                let updated = max(current + min(max(mean - current, -slew), slew), 750)
                nominalTicks = updated
                nominal = updated
            } else {
                // Start from the first measured interval (bounded to 90...11 fps) and slew toward
                // the recent mean; uniform camera timestamps therefore stay exact from frame 1.
                let initial = min(max(mean, 1_000), 9_000)
                nominalTicks = initial
                nominal = initial
            }
            let phaseError = rawElapsedTicks - (smoothedTicks + nominal)
            let maxCorrection = nominal * Self.maxCorrectionFraction
            let correction = min(max(phaseError * Self.phaseGain, -maxCorrection), maxCorrection)
            let step = min(max(nominal + correction, nominal - maxCorrection), nominal + maxCorrection)
            smoothedTicks += step
            // Audio stays on the camera's clock, so never let video fall far behind it.
            if rawElapsedTicks - smoothedTicks > Self.maxLagTicks {
                smoothedTicks = rawElapsedTicks
            }
        }
        lastRTPTimestamp = timestamp
        return CMTime(value: Int64(smoothedTicks.rounded()), timescale: CMTimeScale(Self.clockRate))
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
    /// Optional stream-copy recorder that receives the compressed H.264 access units.
    public let recorder: StreamRecorder?
    private let externalObjectsActive = ActivityFlag()
    /// Whether the UI is showing this camera's live audio. Audio is decoded only when a
    /// recorder, a HomeKit audio tap, or live audio preview consumes it. Defaults to true for
    /// standalone pipelines; AppModel explicitly sets it per camera from the active view.
    private let audioPreviewActive = ActivityFlag(value: true)
    private let previewSettingsBox = PreviewSettingsBox()
    private let videoTapBox = TapBox<EncodedVideoFrame>()
    private let audioTapBox = TapBox<AudioTapChunk>()
    private let encodedAudioTapBox = TapBox<EncodedAudioFrame>()
    private let decodedAudioDemandLock = NSLock()
    private var decodedAudioDemand: (@Sendable () -> Bool)?
    private let decodedFrameTapBox = TapBox<DecodedVideoFrame>()
    private let clientBox = ClientBox()
    private let audioCodecInfoBox = AudioCodecInfoBox()
    private let videoCodecBox = VideoCodecBox()

    /// Video codec of the connected camera stream (`nil` before the first `DESCRIBE`).
    public var videoCodecInfo: EncodedVideoFrame.Codec? { videoCodecBox.current() }

    /// Audio pass-through codec captured from the SDP (Opus/AAC) once the stream has
    /// connected; `nil` before the first `DESCRIBE` or for G.711-only streams. Read it
    /// to build a CMAF audio track without decoding the audio.
    public var audioCodecInfo: CameraAudioCodecInfo? { audioCodecInfoBox.current() }
    /// When false the stream is decoded for live preview/recording but no Vision detection runs
    /// (used for the main stream when a separate low-resolution detection stream is configured).
    public let enableDetection: Bool
    /// When false no preview CGImages are generated (used by detection-only pipelines).
    public let generatePreview: Bool
    /// When false AAC packets are ignored (used by detection-only pipelines).
    public let includeAudio: Bool
    /// TLS trust policy applied to `rtsps://` URLs (ignored for plain `rtsp://`).
    private let tlsTrustPolicy: RTSPTLSTrustPolicy

    public init(
        name: String,
        url: RTSPURL,
        settings: AppSettings,
        regions: [CameraRegion] = [],
        recorder: StreamRecorder? = nil,
        enableDetection: Bool = true,
        generatePreview: Bool = true,
        includeAudio: Bool = true,
        tlsTrustPolicy: RTSPTLSTrustPolicy = .system
    ) {
        self.cameraName = name
        self.url = url
        self.settings = PipelineSettings(settings)
        self.regions = RegionBox(regions)
        self.recorder = recorder
        self.enableDetection = enableDetection
        self.generatePreview = generatePreview
        self.includeAudio = includeAudio
        self.tlsTrustPolicy = tlsTrustPolicy
    }

    public init(
        name: String,
        url: RTSPURL,
        settingsBox: PipelineSettings,
        regions: RegionBox = RegionBox([]),
        recorder: StreamRecorder? = nil,
        enableDetection: Bool = true,
        generatePreview: Bool = true,
        includeAudio: Bool = true,
        tlsTrustPolicy: RTSPTLSTrustPolicy = .system
    ) {
        self.cameraName = name
        self.url = url
        self.settings = settingsBox
        self.regions = regions
        self.recorder = recorder
        self.enableDetection = enableDetection
        self.generatePreview = generatePreview
        self.includeAudio = includeAudio
        self.tlsTrustPolicy = tlsTrustPolicy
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

    /// Default maximum preview dimension used when no consumer requests a specific size.
    public static let defaultPreviewMaxDimension = 2_048

    /// Minimum wall-clock interval between UI preview images (0 = every decoded frame).
    public func setPreviewInterval(_ interval: TimeInterval) {
        previewSettingsBox.setInterval(interval)
    }

    /// Requests one preview image on the next decoded frame even if the preview interval has
    /// not elapsed (used for on-demand HomeKit snapshots while the UI is off screen).
    public func requestPreview() {
        previewSettingsBox.requestPreview()
    }

    /// Enables or disables live audio preview decoding for this camera. Set by the UI when
    /// the camera page or fullscreen view opens/closes.
    public func setAudioPreviewActive(_ active: Bool) {
        audioPreviewActive.set(active)
    }

    /// Maximum pixel dimension of generated UI preview images (clamped to 320...3840).
    /// Active camera/fullscreen views request a larger preview than thumbnails; a 1024-pixel
    /// cap made 4K/1440p cameras look soft in the app even though full frames are decoded.
    public func setPreviewMaxDimension(_ dimension: Int) {
        previewSettingsBox.setMaxDimension(dimension)
    }

    /// Installs (or removes, with `nil`) a tap that receives every compressed H.264 access unit
    /// produced by the reader loop, independent of `recorder`, preview throttling and detection.
    ///
    /// The tap is called synchronously on the pipeline's reader task, so it must be fast and must
    /// not block (encode/copy into a bounded queue and return). The pipeline strongly retains the
    /// closure until it is replaced or set to `nil`; capture owners weakly to avoid a retain cycle.
    /// The tap stays installed across stream reconnects. Thread-safe: may be called at any time.
    public func setVideoTap(_ tap: (@Sendable (EncodedVideoFrame) -> Void)?) {
        videoTapBox.set(tap)
    }

    /// Installs (or removes, with `nil`) a tap that receives every decoded PCM audio chunk (AAC
    /// and G.711) with its presentation timestamp, independent of the `audio` field of
    /// `PipelineUpdate`s and its UI consumers. Intended for live audio encoders (e.g. Opus /
    /// AAC-ELD for HomeKit) that must run even when no camera page is open. Audio is only decoded
    /// when the pipeline was created with `includeAudio: true` and the camera has an audio track.
    ///
    /// The pipeline is driven by the task created in `updates()`; keep that stream alive (ideally
    /// draining it, so its buffer stays bounded) while the tap is in use. Like the video tap the
    /// callback is called synchronously on the reader task and the pipeline retains the closure
    /// until it is replaced or cleared; capture owners weakly.
    public func setAudioTap(_ tap: (@Sendable (AudioTapChunk) -> Void)?) {
        audioTapBox.set(tap)
    }

    /// Installs (or removes, with `nil`) a tap that receives every raw encoded audio packet
    /// (Opus RTP payloads and AAC access units, without ADTS) before any PCM decoding,
    /// independent of `recorder`, the decoded `setAudioTap` tap and live audio preview.
    /// Unlike the decoded audio tap it fires whenever it is set, so a CMAF pass-through
    /// consumer can run even when nothing decodes audio. G.711 (PCMA/PCMU) never fires it.
    ///
    /// Like the other taps the callback runs synchronously on the pipeline's reader task and
    /// must return quickly; the pipeline retains the closure until it is replaced or cleared.
    /// The tap stays installed across stream reconnects. Thread-safe: may be called at any time.
    public func setEncodedAudioTap(_ tap: (@Sendable (EncodedAudioFrame) -> Void)?) {
        encodedAudioTapBox.set(tap)
    }

    /// Installs a callback consulted on the audio path to decide whether decoded PCM is needed
    /// at all (live listeners, UI audio preview, a recorder that re-encodes audio). When it
    /// returns false and nothing else needs PCM, an AAC camera's audio goes only to the
    /// encoded-audio tap and the decode + AAC re-encode are skipped. `nil` restores the
    /// default: decode whenever a decoded-audio tap is installed.
    public func setDecodedAudioDemand(_ demand: (@Sendable () -> Bool)?) {
        decodedAudioDemandLock.lock()
        decodedAudioDemand = demand
        decodedAudioDemandLock.unlock()
    }

    private func currentDecodedAudioDemand() -> (@Sendable () -> Bool)? {
        decodedAudioDemandLock.lock()
        defer { decodedAudioDemandLock.unlock() }
        return decodedAudioDemand
    }

    /// Installs (or removes, with `nil`) a tap that receives every decoded video frame as a
    /// `CVPixelBuffer` together with its presentation timestamp. It fires for every frame the
    /// H.264 decoder produces, independent of preview throttling (`setPreviewInterval`),
    /// `generatePreview` and detection (`enableDetection`). The pixel buffer stays alive while the
    /// callback runs; copy or retain it (for example `CVPixelBufferRetain` / hand it to an encoder
    /// that retains its input) before returning if it is needed afterwards. Intended for HomeKit
    /// Secure Video recording encoders fed from the camera's main stream.
    ///
    /// Like the video and audio taps, the callback runs synchronously on the pipeline's reader
    /// task and must return quickly (encode into a bounded queue, never block). The pipeline
    /// retains the closure until it is replaced or cleared; capture owners weakly. The tap stays
    /// installed across stream reconnects. Thread-safe: may be called at any time.
    public func setDecodedFrameTap(_ tap: (@Sendable (CVPixelBuffer, CMTime) -> Void)?) {
        if let tap {
            decodedFrameTapBox.set { frame in
                tap(frame.pixelBuffer, frame.timestamp)
            }
        } else {
            decodedFrameTapBox.set(nil)
        }
    }

    /// Used when detection runs on a separate pipeline: tells this pipeline's event-mode
    /// recorder whether objects are currently active. The main reader loop applies it to each
    /// recorded access unit with that stream's own presentation clock (so pre/post-roll line up).
    public func setExternalObjectsActive(_ active: Bool) {
        externalObjectsActive.set(active)
    }

    /// Asks the camera for an immediate IDR key frame via RTCP PLI. Used when a HomeKit live
    /// view starts (or the controller requests a key frame) so the live view does not wait for
    /// the camera's next natural key frame. Best-effort; cameras without RTCP feedback support
    /// simply ignore it.
    public func requestCameraKeyFrame() {
        Task {
            await clientBox.current()?.requestVideoKeyFrame()
        }
    }

    private func emit(
        _ continuation: AsyncStream<PipelineUpdate>.Continuation,
        status: PipelineStatus,
        frame: VideoFrame? = nil,
        active: [TrackedDetection] = [],
        events: [TrackerEvent] = [],
        index: Int = 0,
        latency: Double? = nil,
        audio: AudioChunk? = nil
    ) {
        continuation.yield(PipelineUpdate(
            status: status,
            frame: frame,
            activeTracks: active,
            trackerEvents: events,
            frameIndex: index,
            detectionLatencyMs: latency,
            audio: audio
        ))
    }

    private func run(continuation: AsyncStream<PipelineUpdate>.Continuation) async {
        emit(continuation, status: .connecting)
        let client = RTSPClient(url: url, tlsTrustPolicy: tlsTrustPolicy)
        clientBox.set(client)
        defer { clientBox.set(nil) }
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
        recorder?.finish()
        client.stop()
        continuation.finish()
    }

    private func runLoop(client: RTSPClient, continuation: AsyncStream<PipelineUpdate>.Continuation) async throws {
        let info = try await client.start()
        audioCodecInfoBox.set(info.audioCodecInfo)
        let isHEVC = info.codec == .hevc
        let encodedCodec: EncodedVideoFrame.Codec = isHEVC ? .hevc : .h264
        videoCodecBox.set(encodedCodec)
        let seedParameterSets = isHEVC ? info.vps + info.sps + info.pps : info.sps + info.pps
        if let audio = info.audio, includeAudio, audio.codec != .opus {
            // Opus is captured for CMAF pass-through only; it is not decoded here.
            let audioRate = (audio.codec == .pcma || audio.codec == .pcmu)
                ? G711Decoder.upsampledRate
                : audio.clockRate
            recorder?.configureAudio(sampleRate: Double(audioRate), channels: audio.channels)
        }
        let width = info.width ?? 0
        let height = info.height ?? 0
        let statusBox = StatusBox(.streaming(width: width, height: height))
        emit(continuation, status: statusBox.current)

        // RTSP keep-alive (cameras commonly stop streaming after ~30 s without one) and a
        // watchdog that ends the pipeline if no video RTP packets arrive for a while, so the UI
        // never shows a stale "LIVE" state on a dead stream. The liveness clock is touched by a
        // lightweight receiver task on packet *arrival* (see below), not by the heavy decode
        // loop, so CPU starvation can no longer make a healthy stream look dead.
        let activity = ActivityClock()
        let keepAliveTask = Task { [weak client] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let client else { break }
                try? await client.sendKeepAlive()
            }
        }
        let watchdogTask = Task { [weak client] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                if activity.secondsSinceTouch() > 30 {
                    client?.stop()
                    break
                }
            }
        }

        // The receiver task only parses packets off the socket and hands them to the decode
        // loop through a bounded drop-oldest stream. It touches the liveness clock the moment a
        // video packet arrives, decoupled from decoding/preview/detection, and its buffer keeps
        // memory bounded if the decode loop ever falls behind.
        let (packetStream, packetContinuation) = AsyncStream<RTSPMediaPacket>.makeStream(bufferingPolicy: .bufferingNewest(512))
        let cameraHost = url.host
        let receiverTask = Task { [weak client] in
            let ingestLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "Ingest")
            var dropped = 0
            var received = 0
            var lastReport = Date()
            while !Task.isCancelled, let client {
                if Date().timeIntervalSince(lastReport) >= 10 {
                    ingestLog.notice("DROPCOUNT host=\(cameraHost, privacy: .public) received=\(received, privacy: .public) dropped=\(dropped, privacy: .public)")
                    dropped = 0
                    received = 0
                    lastReport = Date()
                }
                do {
                    guard let packet = try await client.nextMediaPacket() else { break }
                    if packet.channel == 0 { activity.touch() }
                    received += 1
                    if case .dropped = packetContinuation.yield(packet) { dropped += 1 }
                } catch {
                    break
                }
            }
            packetContinuation.finish()
        }

        let decoder: any VideoDecoderProtocol = isHEVC ? HEVCDecoder() : H264Decoder()
        if !seedParameterSets.isEmpty {
            _ = try? decoder.decode(accessUnit: seedParameterSets)
        }

        let mailbox = DetectionMailbox()
        let trackerBox = TrackerBox()
        let (wakeStream, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        // Detection runs in its own task so a slow class (e.g. text recognition on a 5 MP
        // stream) can never block the packet reader and cause TCP back-pressure. New frames
        // wake it immediately; it drops to the latest frame when it falls behind.
        let detectionTask: Task<Void, Never>? = enableDetection ? Task { [weak self] in
            var lastRun = Date.distantPast
            var motionDetector = MotionDetector()
            // Vision runs on a downscaled copy of the decoded frame: the models
            // internally downsample anyway, so full 4K/5 MP passes cost several
            // times more CPU for no detection gain. Reused across runs, keyed
            // by source size; the fitted size preserves aspect, so normalized
            // detection boxes map straight back onto the full frame.
            var detectionScaler: HKSVFrameScaler?
            var detectionScalerKey: String?
            // Motion detection runs at the full detection rate, but the expensive Vision
            // classifiers are gated: active tracks classify at full rate; static scenes only
            // get a 1 Hz probe; continuous motion with no recognised object (tree sway, noise)
            // classifies at most twice per second until an object is found.
            var lastVisionRun = Date.distantPast
            let detectionStartedAt = Date()
            let visionWarmupInterval: TimeInterval = 2.0
            let idleVisionProbeInterval: TimeInterval = 1.0
            let motionOnlyVisionInterval: TimeInterval = 0.4
            for await _ in wakeStream {
                if Task.isCancelled { break }
                guard let self else { break }
                let settings = self.settings.snapshot()
                let interval = 1.0 / Double(max(1, settings.detectionFPS))
                let now = Date()
                guard now.timeIntervalSince(lastRun) >= interval, let item = mailbox.take() else { continue }
                lastRun = now

                let detector = VisionDetector(settings: settings)
                let began = Date()
                let motionEnabled = settings.enabledObjects.contains(.motion)
                // The cheap grid motion detector always runs as a gate for the expensive
                // Vision classifiers, even on cameras where Motion events are turned off.
                let sensitivity = settings.motionSensitivity
                motionDetector.pixelThreshold = sensitivity.pixelThreshold
                motionDetector.minimumCells = sensitivity.minimumCells
                motionDetector.minimumTotalCells = sensitivity.minimumTotalCells
                let gateMotion = motionDetector.detect(
                    in: item.pixelBuffer,
                    minimumAreaPercent: motionEnabled ? settings.minObjectSize : 0
                )
                let motionDetections = motionEnabled ? gateMotion : []
                var rawDetections: [Detection] = motionDetections
                let hasActiveTracks = !trackerBox.active.isEmpty
                let timeSinceVision = now.timeIntervalSince(lastVisionRun)
                let shouldRunVision: Bool
                if hasActiveTracks || now.timeIntervalSince(detectionStartedAt) < visionWarmupInterval {
                    shouldRunVision = true
                } else if !gateMotion.isEmpty {
                    shouldRunVision = timeSinceVision >= motionOnlyVisionInterval
                } else {
                    shouldRunVision = timeSinceVision >= idleVisionProbeInterval
                }
                var visionDetections: [Detection] = []
                if shouldRunVision {
                    lastVisionRun = now
                    let visionFrame = Self.downscaledForDetection(
                        item.pixelBuffer,
                        maxDimension: settings.enabledObjects.contains(.text) ? 1920 : 1280,
                        scaler: &detectionScaler,
                        scalerKey: &detectionScalerKey
                    ) ?? item.pixelBuffer
                    visionDetections = (try? await detector.detect(in: visionFrame)) ?? []
                }
                // When a person/animal/vehicle explains the movement, don't also emit Motion.
                let objectDetections = visionDetections.filter { $0.objectClass != .text }
                let remainingMotion = motionDetections.filter { motion in
                    !objectDetections.contains { Self.overlaps(motion.boundingBox, $0.boundingBox) }
                }
                rawDetections = remainingMotion + visionDetections
                if rawDetections.isEmpty, !hasActiveTracks, shouldRunVision == false {
                    // Static scene with no tracks: tracker state is unchanged.
                    continue
                }
                let latency = Date().timeIntervalSince(began) * 1000
                if Task.isCancelled { break }

                // Zones and masks filter what counts as an object.
                let filtered = RegionFilter(regions: self.regions.snapshot()).apply(to: rawDetections)
                let output = trackerBox.update(detections: filtered, at: Date())
                self.recorder?.setObjectsActive(!output.active.isEmpty, at: item.presentationTime)
                self.emit(
                    continuation,
                    status: statusBox.current,
                    frame: nil,
                    active: output.active,
                    events: output.events,
                    index: item.frameIndex,
                    latency: latency
                )
            }
        } : nil

        defer {
            keepAliveTask.cancel()
            watchdogTask.cancel()
            receiverTask.cancel()
            wakeContinuation.finish()
            detectionTask?.cancel()
        }

        var h264Depacketizer = H264Depacketizer()
        var hevcDepacketizer = HEVCDepacketizer(maxDONDiff: info.maxDONDiff ?? 0)
        let previewFrameScaler = PreviewFrameScaler()
        let audioCodec = info.audio?.codec ?? .aac
        let isG711 = audioCodec == .pcma || audioCodec == .pcmu
        let isOpusAudio = audioCodec == .opus
        var audioDepacketizer: AACDepacketizer? = includeAudio && !isG711 && !isOpusAudio ? info.audio.map {
            AACDepacketizer(
                payloadType: $0.payloadType,
                sizeLength: $0.sizeLength,
                indexLength: $0.indexLength,
                indexDeltaLength: $0.indexDeltaLength
            )
        } : nil
        let audioDecoder: AACDecoder? = includeAudio && !isG711 && !isOpusAudio ? info.audio.flatMap {
            AACDecoder(sampleRate: $0.clockRate, channels: $0.channels, config: $0.config)
        } : nil
        var g711Depacketizer: G711Depacketizer? = includeAudio && isG711 ? info.audio.map {
            G711Depacketizer(payloadType: $0.payloadType, codec: $0.codec)
        } : nil
        let g711Decoder: G711Decoder? = includeAudio && isG711 ? info.audio.map {
            G711Decoder(codec: $0.codec, sampleRate: $0.clockRate, channels: $0.channels)
        } : nil
        var accessUnit: [Data] = []

        // Monotonic presentation clock derived from RTP timestamps (handles 32-bit wrap-around).
        var videoClock = VideoTimestampSmoother()
        // Audio clock mapped onto the same presentation timeline as video (for recordings).
        let audioClockRate = info.audio?.clockRate ?? 16000
        var lastVideoPresentationTime = CMTime.zero
        var audioBaseTime: CMTime?
        var lastAudioRTP: UInt32?
        var lastAudioDeltaTicks: Int64 = Int64(max(1, audioClockRate / 25))
        var audioElapsedTicks: Int64 = 0
        var seededParameterSets = false
        // Freshest SPS/PPS seen on the stream itself, used to re-seed the decoder after a
        // transient VideoToolbox failure instead of tearing the whole stream down.
        var latestParameterSets: [Data] = []

        // Everything that needs decoded pixels runs here, on the worker's queue.
        let output = DecodedOutputState(width: width, height: height)
        let worker = VideoDecodeWorker(decoder: decoder) { [weak self] pixelBuffer, presentationTime, frameIndex in
            guard let self else { return }
            // The SDP does not always carry frame dimensions; use the decoded frame size.
            let frameWidth = CVPixelBufferGetWidth(pixelBuffer)
            let frameHeight = CVPixelBufferGetHeight(pixelBuffer)
            if frameWidth > 0, frameHeight > 0, frameWidth != output.width || frameHeight != output.height {
                output.width = frameWidth
                output.height = frameHeight
                statusBox.set(.streaming(width: frameWidth, height: frameHeight))
            }

            // Decoded-frame tap (HKSV recording): every decoded frame on the recording timeline,
            // before preview throttling and independently of detection/preview generation.
            if let decodedTap = self.decodedFrameTapBox.current() {
                decodedTap(DecodedVideoFrame(pixelBuffer: pixelBuffer, timestamp: presentationTime))
            }

            if self.enableDetection {
                mailbox.put(DetectionMailbox.Item(pixelBuffer: pixelBuffer, presentationTime: presentationTime, frameIndex: frameIndex))
                wakeContinuation.yield()
            }

            // Emit preview frames according to the current consumer (every frame on the camera
            // page / fullscreen, ~3 fps on the Live wall, ~1 fps for background thumbnails).
            let previewSettings = self.previewSettingsBox.current
            let previewRequested = self.previewSettingsBox.takePreviewRequest()
            let previewNow = Date()
            if self.generatePreview,
               previewRequested || previewSettings.interval == 0 || previewNow.timeIntervalSince(output.lastPreviewDate) >= previewSettings.interval,
               let preview = Self.makePreview(from: pixelBuffer, maxDimension: previewSettings.maxDimension, scaler: previewFrameScaler) {
                output.lastPreviewDate = previewNow
                self.emit(
                    continuation,
                    status: statusBox.current,
                    frame: VideoFrame(image: preview.image, surface: preview.surface, timestamp: previewNow),
                    active: trackerBox.active,
                    events: [],
                    index: frameIndex,
                    latency: nil
                )
            }
        }

        // Covers the throwing exits; the normal exit also waits for the decode in progress.
        defer { worker.cancel() }
        var lastSkipReport = Date()

        for await media in packetStream {
            if Task.isCancelled { break }
            if Date().timeIntervalSince(lastSkipReport) >= 10 {
                lastSkipReport = Date()
                Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "Ingest").notice("SKIPCOUNT host=\(cameraHost, privacy: .public) skipped=\(worker.takeSkippedCount(), privacy: .public)")
            }

            if media.channel == 2 {
                let encodedAudioTap = encodedAudioTapBox.current()
                // Skip audio entirely when nothing consumes it: no recorder, no PCM demand
                // and no encoded-audio tap (the common case for cameras with recording off).
                // Depacketizing/decoding 12 idle audio tracks is pure waste.
                let wantsPCM: Bool
                if recorder != nil || audioPreviewActive.current {
                    wantsPCM = true
                } else if let demand = currentDecodedAudioDemand() {
                    wantsPCM = demand()
                } else {
                    wantsPCM = audioTapBox.current() != nil || encodedAudioTap != nil
                }
                guard wantsPCM || encodedAudioTap != nil else { continue }
                // Opus has no decoder here: forward the raw RTP payload to the encoded
                // tap (when set) and skip decoding entirely. Opus is captured for CMAF
                // pass-through only.
                if isOpusAudio {
                    if includeAudio, let audio = info.audio, let encodedTap = encodedAudioTap,
                       let rtp = RTPParser.parse(media.payload),
                       Int(rtp.payloadType) == audio.payloadType, !rtp.payload.isEmpty {
                        if audioBaseTime == nil { audioBaseTime = lastVideoPresentationTime }
                        if let last = lastAudioRTP {
                            let delta = Int64(rtp.timestamp &- last)
                            if delta > 0, delta <= Int64(audioClockRate) * 10 {
                                lastAudioDeltaTicks = delta
                            }
                            audioElapsedTicks += lastAudioDeltaTicks
                        }
                        lastAudioRTP = rtp.timestamp
                        let audioTimestamp = CMTimeAdd(
                            audioBaseTime ?? .zero,
                            CMTime(value: audioElapsedTicks, timescale: CMTimeScale(max(1, audioClockRate)))
                        )
                        encodedTap(EncodedAudioFrame(
                            codec: .opus,
                            data: Data(rtp.payload),
                            timestamp: audioTimestamp,
                            sampleRate: audio.clockRate,
                            channels: audio.channels
                        ))
                    }
                    continue
                }
                // G.711 (PCMA/PCMU) audio, used by TP-Link/Tapo: one RTP packet is already a
                // raw block of 8-bit samples. Decode to Float32 PCM for live playback/recording.
                if isG711, let g711Decoder, let packet = g711Depacketizer?.push(media.payload) {
                    if audioBaseTime == nil { audioBaseTime = lastVideoPresentationTime }
                    if let last = lastAudioRTP {
                        let delta = Int64(packet.timestamp &- last)
                        if delta > 0, delta <= Int64(audioClockRate) * 10 {
                            lastAudioDeltaTicks = delta
                        }
                        audioElapsedTicks += lastAudioDeltaTicks
                    }
                    lastAudioRTP = packet.timestamp
                    let base = audioBaseTime ?? .zero
                    if let chunk = g711Decoder.decode(packet.payload), !chunk.isEmpty {
                        let audioTimestamp = CMTimeAdd(
                            base,
                            CMTime(value: audioElapsedTicks, timescale: CMTimeScale(max(1, audioClockRate)))
                        )
                        if let recorder {
                            recorder.appendAudio(chunk, timestamp: audioTimestamp)
                        }
                        audioTapBox.current()?(AudioTapChunk(chunk: chunk, timestamp: audioTimestamp))
                        // Only hop audio to the UI stream while a live audio consumer is
                        // active; otherwise every audio frame of every camera crossed to the
                        // MainActor just to be dropped.
                        if audioPreviewActive.current {
                            emit(continuation, status: statusBox.current, index: worker.frameIndex, audio: chunk)
                        }
                    }
                    continue
                }

                // AAC audio track. Fire the encoded tap for each access unit first (raw,
                // no ADTS, before PCM decoding), then decode each access unit to PCM,
                // forward it to the app for live playback and to the recorder with a
                // timestamp aligned to the video timeline.
                if let result = audioDepacketizer?.push(media.payload) {
                    if audioBaseTime == nil { audioBaseTime = lastVideoPresentationTime }
                    if let last = lastAudioRTP {
                        let delta = Int64(result.timestamp &- last)
                        if delta > 0, delta <= Int64(audioClockRate) * 10 {
                            lastAudioDeltaTicks = delta
                        }
                        audioElapsedTicks += lastAudioDeltaTicks
                    }
                    lastAudioRTP = result.timestamp
                    let base = audioBaseTime ?? .zero
                    if let encodedTap = encodedAudioTapBox.current() {
                        // AAC-LC access units are 1024 samples, the frame length the
                        // AACDecoder below is configured with.
                        for (index, frame) in result.frames.enumerated() where !frame.isEmpty {
                            encodedTap(EncodedAudioFrame(
                                codec: .aac,
                                data: Data(frame),
                                timestamp: CMTimeAdd(
                                    base,
                                    CMTime(value: audioElapsedTicks + Int64(index) * 1024, timescale: CMTimeScale(max(1, audioClockRate)))
                                ),
                                sampleRate: info.audio?.clockRate,
                                channels: info.audio?.channels,
                                audioSpecificConfig: info.audio?.config
                            ))
                        }
                    }
                    if let audioDecoder, wantsPCM {
                        var frameOffsetTicks: Int64 = 0
                        for frame in result.frames {
                            if let chunk = audioDecoder.decode(frame), !chunk.isEmpty {
                                let tickOffset = audioElapsedTicks + frameOffsetTicks
                                let audioTimestamp = CMTimeAdd(
                                    base,
                                    CMTime(value: tickOffset, timescale: CMTimeScale(max(1, audioClockRate)))
                                )
                                if let recorder {
                                    recorder.appendAudio(chunk, timestamp: audioTimestamp)
                                }
                                audioTapBox.current()?(AudioTapChunk(chunk: chunk, timestamp: audioTimestamp))
                                if audioPreviewActive.current {
                                    emit(continuation, status: statusBox.current, index: worker.frameIndex, audio: chunk)
                                }
                                frameOffsetTicks += Int64(Double(chunk.frameCount) * Double(audioClockRate) / max(chunk.sampleRate, 1))
                            }
                        }
                    }
                }
                continue
            }

            guard media.channel == 0 else { continue }
            let result: (nalUnits: [Data], endOfAccessUnit: Bool, timestamp: UInt32)?
            if isHEVC {
                if let hevcResult = hevcDepacketizer.push(media.payload) {
                    result = (hevcResult.nalUnits, hevcResult.endOfAccessUnit, hevcResult.timestamp)
                } else {
                    result = nil
                }
            } else if let h264Result = h264Depacketizer.push(media.payload) {
                result = (h264Result.nalUnits, h264Result.endOfAccessUnit, h264Result.timestamp)
            } else {
                result = nil
            }
            guard let result else { continue }
            accessUnit.append(contentsOf: result.nalUnits)
            guard result.endOfAccessUnit else { continue }

            // Some cameras (e.g. TP-Link/Tapo) send SEI/metadata NAL units in their own RTP
            // access unit, separate from the coded picture. Feeding those metadata-only units to
            // the decoder/recorder as video samples fails VideoToolbox decoding and corrupts MP4
            // files (samples with no picture). Drop them without advancing the video clock.
            // Standalone parameter-set access units are still passed through so decoders/
            // recorders can pick up parameter-set changes.
            let hasPicture = accessUnit.contains { EncodedVideoFrame.isCodedPicture($0, codec: encodedCodec) }
            let hasParameterSets = accessUnit.contains { EncodedVideoFrame.isParameterSet($0, codec: encodedCodec) }
            if hasParameterSets {
                latestParameterSets = accessUnit.filter { EncodedVideoFrame.isParameterSet($0, codec: encodedCodec) }
            }
            if !hasPicture && !hasParameterSets {
                accessUnit.removeAll(keepingCapacity: true)
                continue
            }

            let presentationTime = videoClock.next(timestamp: result.timestamp)
            lastVideoPresentationTime = presentationTime

            // Stream-copy recording and the live-streaming tap get the same compressed access unit
            // (with parameter sets seeded from the SDP on the first unit when the stream
            // doesn't carry them: SPS/PPS for H.264, VPS/SPS/PPS for HEVC).
            var streamUnit = accessUnit
            if !seededParameterSets {
                streamUnit = seedParameterSets + accessUnit
                seededParameterSets = true
            }
            if let recorder, !isHEVC {
                // The stream-copy recorder is H.264-only; HEVC stays encoded for the
                // CMAF pass-through path and is not fed to it.
                recorder.append(accessUnit: streamUnit, timestamp: presentationTime)
                if !enableDetection {
                    recorder.setObjectsActive(externalObjectsActive.current, at: presentationTime)
                }
            }
            if let videoTap = videoTapBox.current() {
                let isKeyframe = streamUnit.contains { EncodedVideoFrame.isKeyframeNal($0, codec: encodedCodec) }
                // A tap can be installed at any time, so every keyframe must stand alone:
                // some cameras send parameter sets only in the SDP.
                var tapUnit = streamUnit
                if isKeyframe, !tapUnit.contains(where: { EncodedVideoFrame.isParameterSet($0, codec: encodedCodec) }) {
                    tapUnit = (latestParameterSets.isEmpty ? seedParameterSets : latestParameterSets) + tapUnit
                }
                videoTap(EncodedVideoFrame(nalUnits: tapUnit, timestamp: presentationTime, isKeyframe: isKeyframe, codec: encodedCodec))
            }

            // Backlog admission treats a parameter-set AU as a resync point (H.264 SPS,
            // HEVC VPS) so decoding can restart cleanly after a drop.
            let isKeyframe = accessUnit.contains { nal in
                EncodedVideoFrame.isKeyframeNal(nal, codec: encodedCodec)
                    || EncodedVideoFrame.nalType(of: nal, codec: encodedCodec) == (isHEVC ? 32 : 7)
            }
            worker.submit(
                accessUnit: accessUnit,
                presentationTime: presentationTime,
                parameterSets: latestParameterSets.isEmpty ? seedParameterSets : latestParameterSets,
                hasPicture: hasPicture,
                isKeyframe: isKeyframe
            )
            accessUnit.removeAll(keepingCapacity: true)
            if let error = worker.decodeFailure {
                throw error
            }
        }

        await worker.stop()
        wakeContinuation.finish()
        await detectionTask?.value
        let finalEvents = trackerBox.finish(at: Date())
        recorder?.finish()
        emit(continuation, status: .idle, active: [], events: finalEvents, index: worker.frameIndex)
    }

    /// Downscales a decoded frame to `maxDimension` on its longest edge for Vision
    /// detection, reusing a cached scaler per source size. Returns nil when the
    /// frame already fits or scaling fails, so callers fall back to the original.
    private static func downscaledForDetection(
        _ pixelBuffer: CVPixelBuffer,
        maxDimension: Int,
        scaler: inout HKSVFrameScaler?,
        scalerKey: inout String?
    ) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, max(width, height) > maxDimension else { return nil }
        let scale = Double(maxDimension) / Double(max(width, height))
        let fitWidth = max(2, (Int((Double(width) * scale).rounded(.down)) / 2) * 2)
        let fitHeight = max(2, (Int((Double(height) * scale).rounded(.down)) / 2) * 2)
        let key = "\(width)x\(height)->\(fitWidth)x\(fitHeight)"
        if scalerKey != key {
            guard let created = try? HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(
                width: fitWidth,
                height: fitHeight,
                mode: .letterbox
            )) else { return nil }
            scaler = created
            scalerKey = key
        }
        guard let scaler else { return nil }
        return try? scaler.scale(pixelBuffer)
    }

    private static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return false }
        let intersectionArea = intersection.width * intersection.height
        let smallerArea = min(a.width * a.height, b.width * b.height)
        guard smallerArea > 0 else { return false }
        return intersectionArea / smallerArea > 0.25
    }

    // Use sRGB rather than the display's (wide-gamut) color space: CoreAnimation then copies
    // the BGRA preview bitmap straight into the layer instead of running a full-frame color
    // conversion on the main thread for every thumbnail/tile update.
    private static let previewColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    /// Builds a UI preview. NV12 sources go through a single GPU pixel-transfer pass that both
    /// scales and converts to BGRA in an IOSurface-backed pixel buffer; the returned IOSurface
    /// can be assigned straight to `CALayer.contents` (avoiding CoreAnimation's main-thread
    /// color conversion/copy of CGImages). Falls back to the vImage CGImage path on failure.
    private static func makePreview(
        from pixelBuffer: CVPixelBuffer,
        maxDimension: Int,
        scaler: PreviewFrameScaler?
    ) -> (image: CGImage, surface: IOSurface?)? {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        if format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            if width > 0, height > 0, let scaler {
                let scale = min(1.0, Double(maxDimension) / Double(max(width, height)))
                let outputWidth = max(2, (Int((Double(width) * scale).rounded()) / 2) * 2)
                let outputHeight = max(2, (Int((Double(height) * scale).rounded()) / 2) * 2)
                if let buffer = scaler.convertedBuffer(
                    from: pixelBuffer,
                    format: format,
                    width: outputWidth,
                    height: outputHeight
                ), let preview = makePreview(fromBGRA: buffer) {
                    return preview
                }
            }
        }
        guard let image = makeCGImage(from: pixelBuffer, maxDimension: maxDimension, scaler: scaler) else {
            return nil
        }
        return (image, nil)
    }

    /// Wraps an IOSurface-backed 32BGRA pixel buffer as a CGImage that retains the buffer.
    private static func makePreview(fromBGRA buffer: CVPixelBuffer) -> (image: CGImage, surface: IOSurface?)? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            return nil
        }
        let retained = Unmanaged.passRetained(buffer)
        guard let provider = CGDataProvider(
            dataInfo: retained.toOpaque(),
            data: base,
            size: bytesPerRow * height,
            releaseData: { info, _, _ in
                guard let info else { return }
                Unmanaged<CVPixelBuffer>.fromOpaque(info).release()
            }
        ) else {
            retained.release()
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            return nil
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        guard let image = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: previewColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else { return nil }
        let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        return (image, surface)
    }

    /// Converts a decoded pixel buffer (BGRA, 420v or 420f) into a downscaled BGRA CGImage
    /// using vImage. `maxDimension` bounds the output size; active live views request a larger
    /// preview so 4K/1440p cameras stay sharp on Retina displays.
    private static func makeCGImage(from pixelBuffer: CVPixelBuffer, maxDimension: Int, scaler: PreviewFrameScaler?) -> CGImage? {
        switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
        case kCVPixelFormatType_32BGRA:
            return makeCGImageFromBGRA(pixelBuffer, maxDimension: maxDimension)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
            return makeCGImageFromBiPlanar420(pixelBuffer, videoRange: true, maxDimension: maxDimension, scaler: scaler)
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            return makeCGImageFromBiPlanar420(pixelBuffer, videoRange: false, maxDimension: maxDimension, scaler: scaler)
        default:
            return nil
        }
    }

    private static func makeCGImageFromBGRA(_ pixelBuffer: CVPixelBuffer, maxDimension: Int) -> CGImage? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        var source = vImage_Buffer(
            data: base,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: bytesPerRow
        )

        let scale = min(1.0, Double(maxDimension) / Double(max(width, height)))
        let outputWidth = max(1, Int((Double(width) * scale).rounded()))
        let outputHeight = max(1, Int((Double(height) * scale).rounded()))
        let tightRow = outputWidth * 4
        let dataSize = tightRow * outputHeight
        var data = makeUninitializedData(count: dataSize)
        var destinationError = kvImageNoError

        data.withUnsafeMutableBytes { destination in
            guard let destinationBase = destination.baseAddress else { return }
            if scale >= 1.0 {
                if bytesPerRow == tightRow {
                    memcpy(destinationBase, base, dataSize)
                } else {
                    for row in 0..<height {
                        memcpy(
                            destinationBase.advanced(by: row * tightRow),
                            base.advanced(by: row * bytesPerRow),
                            tightRow
                        )
                    }
                }
            } else {
                var destinationBuffer = vImage_Buffer(
                    data: destinationBase,
                    height: vImagePixelCount(outputHeight),
                    width: vImagePixelCount(outputWidth),
                    rowBytes: tightRow
                )
                destinationError = vImageScale_ARGB8888(
                    &source,
                    &destinationBuffer,
                    nil,
                    vImage_Flags(kvImageHighQualityResampling)
                )
            }
        }
        guard destinationError == kvImageNoError else { return nil }
        return makePreviewCGImage(data: data, width: outputWidth, height: outputHeight, bytesPerRow: tightRow)
    }

    private static func makeCGImageFromBiPlanar420(
        _ pixelBuffer: CVPixelBuffer,
        videoRange: Bool,
        maxDimension: Int,
        scaler: PreviewFrameScaler?
    ) -> CGImage? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0 else { return nil }
        let scale = min(1.0, Double(maxDimension) / Double(max(width, height)))
        // Keep preview dimensions even so the 4:2:0 chroma planes stay aligned.
        let outputWidth = max(2, (Int((Double(width) * scale).rounded()) / 2) * 2)
        let outputHeight = max(2, (Int((Double(height) * scale).rounded()) / 2) * 2)

        // Scale NV12 on the GPU/IOSurface accelerator first; only the (much smaller) color
        // conversion remains on the CPU. Falls back to vImage scaling below if unavailable.
        var working = pixelBuffer
        if (outputWidth != width || outputHeight != height),
           let scaler,
           let scaled = scaler.scaledBuffer(
               from: pixelBuffer,
               format: CVPixelBufferGetPixelFormatType(pixelBuffer),
               width: outputWidth,
               height: outputHeight
           ) {
            working = scaled
        }
        let workWidth = CVPixelBufferGetWidth(working)
        let workHeight = CVPixelBufferGetHeight(working)
        guard workWidth > 0, workHeight > 0 else { return nil }

        CVPixelBufferLockBaseAddress(working, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(working, .readOnly) }
        guard let sourceY = CVPixelBufferGetBaseAddressOfPlane(working, 0),
              let sourceCbCr = CVPixelBufferGetBaseAddressOfPlane(working, 1),
              var info = PreviewColorConverter.shared.info(videoRange: videoRange) else { return nil }

        if workWidth == outputWidth, workHeight == outputHeight {
            let chromaWidth = outputWidth / 2
            let chromaHeight = outputHeight / 2
            let tightRow = outputWidth * 4
            var bgra = makeUninitializedData(count: tightRow * outputHeight)
            let convError: vImage_Error = bgra.withUnsafeMutableBytes { dRaw in
                guard let dBase = dRaw.baseAddress else { return kvImageUnknownFlagsBit }
                var srcY = vImage_Buffer(
                    data: sourceY,
                    height: vImagePixelCount(outputHeight),
                    width: vImagePixelCount(outputWidth),
                    rowBytes: CVPixelBufferGetBytesPerRowOfPlane(working, 0)
                )
                var srcC = vImage_Buffer(
                    data: sourceCbCr,
                    height: vImagePixelCount(chromaHeight),
                    width: vImagePixelCount(chromaWidth),
                    rowBytes: CVPixelBufferGetBytesPerRowOfPlane(working, 1)
                )
                var dst = vImage_Buffer(
                    data: dBase,
                    height: vImagePixelCount(outputHeight),
                    width: vImagePixelCount(outputWidth),
                    rowBytes: tightRow
                )
                let permute: [UInt8] = [3, 2, 1, 0] // ARGB -> BGRA (little-endian premultiplied-first CGImage)
                return vImageConvert_420Yp8_CbCr8ToARGB8888(&srcY, &srcC, &dst, &info, permute, 255, vImage_Flags(kvImageNoFlags))
            }
            guard convError == kvImageNoError else { return nil }
            return makePreviewCGImage(data: bgra, width: outputWidth, height: outputHeight, bytesPerRow: tightRow)
        }

        // Fallback: vImage scaling + conversion when hardware scaling is unavailable.
        let chromaWidth = outputWidth / 2
        let chromaHeight = outputHeight / 2
        var yData = makeUninitializedData(count: outputWidth * outputHeight)
        var cbCrData = makeUninitializedData(count: chromaWidth * 2 * chromaHeight)
        let scaled = yData.withUnsafeMutableBytes { yRaw -> Bool in
            cbCrData.withUnsafeMutableBytes { cRaw -> Bool in
                guard let yBase = yRaw.baseAddress, let cBase = cRaw.baseAddress else { return false }
                var srcY = vImage_Buffer(
                    data: sourceY,
                    height: vImagePixelCount(workHeight),
                    width: vImagePixelCount(workWidth),
                    rowBytes: CVPixelBufferGetBytesPerRowOfPlane(working, 0)
                )
                var dstY = vImage_Buffer(
                    data: yBase,
                    height: vImagePixelCount(outputHeight),
                    width: vImagePixelCount(outputWidth),
                    rowBytes: outputWidth
                )
                let yError = vImageScale_Planar8(&srcY, &dstY, nil, vImage_Flags(kvImageHighQualityResampling))
                guard yError == kvImageNoError else { return false }

                var srcC = vImage_Buffer(
                    data: sourceCbCr,
                    height: vImagePixelCount((workHeight + 1) / 2),
                    width: vImagePixelCount((workWidth + 1) / 2),
                    rowBytes: CVPixelBufferGetBytesPerRowOfPlane(working, 1)
                )
                var dstC = vImage_Buffer(
                    data: cBase,
                    height: vImagePixelCount(chromaHeight),
                    width: vImagePixelCount(chromaWidth),
                    rowBytes: chromaWidth * 2
                )
                let cError = vImageScale_CbCr8(&srcC, &dstC, nil, vImage_Flags(kvImageHighQualityResampling))
                return cError == kvImageNoError
            }
        }
        guard scaled else { return nil }

        let tightRow = outputWidth * 4
        var bgra = makeUninitializedData(count: tightRow * outputHeight)
        let convError: vImage_Error = yData.withUnsafeBytes { yRaw in
            cbCrData.withUnsafeBytes { cRaw in
                bgra.withUnsafeMutableBytes { dRaw in
                    guard let yBase = yRaw.baseAddress, let cBase = cRaw.baseAddress, let dBase = dRaw.baseAddress else {
                        return kvImageUnknownFlagsBit
                    }
                    var srcY = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: yBase), height: vImagePixelCount(outputHeight), width: vImagePixelCount(outputWidth), rowBytes: outputWidth)
                    var srcC = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: cBase), height: vImagePixelCount(chromaHeight), width: vImagePixelCount(chromaWidth), rowBytes: chromaWidth * 2)
                    var dst = vImage_Buffer(data: dBase, height: vImagePixelCount(outputHeight), width: vImagePixelCount(outputWidth), rowBytes: tightRow)
                    let permute: [UInt8] = [3, 2, 1, 0] // ARGB -> BGRA (little-endian premultiplied-first CGImage)
                    return vImageConvert_420Yp8_CbCr8ToARGB8888(&srcY, &srcC, &dst, &info, permute, 255, vImage_Flags(kvImageNoFlags))
                }
            }
        }
        guard convError == kvImageNoError else { return nil }
        return makePreviewCGImage(data: bgra, width: outputWidth, height: outputHeight, bytesPerRow: tightRow)
    }

    /// Allocates `Data` without zero-filling it first; the caller overwrites every byte. Saves a
    /// full-frame memset on every preview conversion.
    private static func makeUninitializedData(count: Int) -> Data {
        guard count > 0 else { return Data() }
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: count, alignment: MemoryLayout<UInt64>.alignment)
        return Data(bytesNoCopy: pointer, count: count, deallocator: .custom { ptr, _ in ptr.deallocate() })
    }

    private static func makePreviewCGImage(data: Data, width: Int, height: Int, bytesPerRow: Int) -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: previewColorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

}

/// Hardware-accelerated NV12 preview downscaler backed by VTPixelTransferSession and pooled
/// IOSurface pixel buffers. One instance lives on each pipeline's reader task.
private final class PreviewFrameScaler: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [OSType: VTPixelTransferSession] = [:]
    private var pools: [String: CVPixelBufferPool] = [:]

    /// Scales an NV12 buffer into another NV12 buffer (used by the CPU fallback path).
    func scaledBuffer(from source: CVPixelBuffer, format: OSType, width: Int, height: Int) -> CVPixelBuffer? {
        transfer(from: source, sourceFormat: format, outputFormat: format, width: width, height: height)
    }

    /// Scales + converts an NV12 buffer into an IOSurface-backed 32BGRA buffer on the GPU.
    func convertedBuffer(from source: CVPixelBuffer, format: OSType, width: Int, height: Int) -> CVPixelBuffer? {
        transfer(
            from: source,
            sourceFormat: format,
            outputFormat: kCVPixelFormatType_32BGRA,
            width: width,
            height: height
        )
    }

    private func transfer(
        from source: CVPixelBuffer,
        sourceFormat: OSType,
        outputFormat: OSType,
        width: Int,
        height: Int
    ) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        let session: VTPixelTransferSession
        if let existing = sessions[sourceFormat] {
            session = existing
        } else {
            var created: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &created) == noErr,
                  let created else { return nil }
            sessions[sourceFormat] = created
            session = created
        }
        let key = "\(sourceFormat)->\(outputFormat)-\(width)x\(height)"
        let pool: CVPixelBufferPool
        if let existing = pools[key] {
            pool = existing
        } else {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: outputFormat,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &created) == kCVReturnSuccess,
                  let created else { return nil }
            pools[key] = created
            pool = created
        }
        var destination: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &destination) == kCVReturnSuccess,
              let destination else { return nil }
        guard VTPixelTransferSessionTransferImage(session, from: source, to: destination) == noErr else { return nil }
        return destination
    }
}

/// Caches the vImage Y'CbCr -> BGRA conversion descriptor used for UI preview frames so it is
/// not regenerated on every preview.
private final class PreviewColorConverter: @unchecked Sendable {
    static let shared = PreviewColorConverter()
    private static let videoRangeInfo = makeInfo(videoRange: true)
    private static let fullRangeInfo = makeInfo(videoRange: false)

    func info(videoRange: Bool) -> vImage_YpCbCrToARGB? {
        // Immutable one-time initialization; no lock on the per-preview hot path.
        videoRange ? Self.videoRangeInfo : Self.fullRangeInfo
    }

    private static func makeInfo(videoRange: Bool) -> vImage_YpCbCrToARGB? {
        var pixelRange = videoRange
            ? vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 1)
            : vImage_YpCbCrPixelRange(Yp_bias: 0, CbCr_bias: 128, YpRangeMax: 255, CbCrRangeMax: 255, YpMax: 255, YpMin: 0, CbCrMax: 255, CbCrMin: 0)
        // ITU-R BT.709 Y'CbCr -> RGB matrix (HD camera streams).
        var matrix = vImage_YpCbCrToARGBMatrix(
            Yp: 1.0,
            Cr_R: 1.5748,
            Cr_G: -0.1873,
            Cb_G: -0.4681,
            Cb_B: 1.8556
        )
        var info = vImage_YpCbCrToARGB()
        let status = vImageConvert_YpCbCrToARGB_GenerateConversion(
            &matrix,
            &pixelRange,
            &info,
            kvImage420Yp8_CbCr8,
            kvImageARGB8888,
            vImage_Flags(kvImageNoFlags)
        )
        guard status == kvImageNoError else { return nil }
        return info
    }
}
