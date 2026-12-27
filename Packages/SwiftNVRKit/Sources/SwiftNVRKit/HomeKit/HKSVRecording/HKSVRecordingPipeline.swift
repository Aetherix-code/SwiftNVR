import CoreMedia
import CoreVideo
import Foundation

// MARK: - Configuration

/// Configuration for one camera's HKSV v2 recording pipeline.
///
/// Defaults encode 1280x720 HEVC Main at 30 fps / 2 Mbps with a 2 second keyframe interval and
/// 24 kHz mono Opus (20 ms, 24 kbps), keep a 10 second ring buffer (~4 s of prebuffer plus the
/// recorded window) and build 4 second CMAF media segments.
public struct HKSVRecordingConfiguration: Sendable, Equatable {
    /// Encoded video width (default 1280). Must be even.
    public var videoWidth: Int
    /// Encoded video height (default 720). Must be even.
    public var videoHeight: Int
    /// Expected camera frame rate passed to the HEVC encoder (default 30).
    public var framesPerSecond: Double
    /// HEVC average bitrate in bits per second (default 2,000,000).
    public var videoBitRate: Int
    /// Maximum keyframe interval in seconds (default 2.0).
    public var keyFrameIntervalDuration: TimeInterval
    /// Aspect-ratio handling when the camera aspect differs from the output size.
    public var scalingMode: HKSVFrameScalingMode
    /// Opus capture/input sample rate: 16 kHz or 24 kHz (default 24 kHz).
    public var audioSampleRate: Int
    /// Opus channel count: 1 or 2 (default 1).
    public var audioChannels: Int
    /// Opus bitrate in bits per second (default 24,000).
    public var audioBitRate: Int
    /// Seconds of encoded media retained in the ring buffer (default 10 s).
    public var retainDuration: TimeInterval
    /// Hard memory ceiling for buffered encoded bytes. Nil derives it from the video/audio
    /// bitrates and `retainDuration` (1.5x headroom, at least 4 MiB).
    public var maximumBufferBytes: Int?
    /// Maximum number of buffered HEVC frames (default 900 = 30 s at 30 fps).
    public var maximumVideoFrameCount: Int
    /// Maximum number of buffered Opus packets (default 1,800 = 36 s).
    public var maximumAudioPacketCount: Int
    /// CMAF video track directory name (default `high`).
    public var videoTrackName: String
    /// CMAF audio track directory name (default `audio1`).
    public var audioTrackName: String
    /// Target CMAF media segment duration in seconds (default 4).
    public var segmentDuration: TimeInterval
    /// First media segment sequence number (default 1001).
    public var mediaSequence: UInt64
    /// Seal initialization segments as well as media segments (default true).
    public var sealInitializationSegments: Bool
    /// Explicit video `CODECS` string; nil derives `hvc1.*` from the encoded SPS.
    public var videoCodecs: String?
    /// Validate every generated clip with AVFoundation before returning it (default true).
    public var validateClipsWithAVFoundation: Bool

    public init(
        videoWidth: Int = 1280,
        videoHeight: Int = 720,
        framesPerSecond: Double = 30,
        videoBitRate: Int = 2_000_000,
        keyFrameIntervalDuration: TimeInterval = 2.0,
        scalingMode: HKSVFrameScalingMode = .letterbox,
        audioSampleRate: Int = 24_000,
        audioChannels: Int = 1,
        audioBitRate: Int = 24_000,
        retainDuration: TimeInterval = 10.0,
        maximumBufferBytes: Int? = nil,
        maximumVideoFrameCount: Int = 900,
        maximumAudioPacketCount: Int = 1_800,
        videoTrackName: String = "high",
        audioTrackName: String = "audio1",
        segmentDuration: TimeInterval = 4.0,
        mediaSequence: UInt64 = 1001,
        sealInitializationSegments: Bool = true,
        videoCodecs: String? = nil,
        validateClipsWithAVFoundation: Bool = true
    ) {
        self.videoWidth = videoWidth
        self.videoHeight = videoHeight
        self.framesPerSecond = framesPerSecond
        self.videoBitRate = videoBitRate
        self.keyFrameIntervalDuration = keyFrameIntervalDuration
        self.scalingMode = scalingMode
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
        self.audioBitRate = audioBitRate
        self.retainDuration = retainDuration
        self.maximumBufferBytes = maximumBufferBytes
        self.maximumVideoFrameCount = maximumVideoFrameCount
        self.maximumAudioPacketCount = maximumAudioPacketCount
        self.videoTrackName = videoTrackName
        self.audioTrackName = audioTrackName
        self.segmentDuration = segmentDuration
        self.mediaSequence = mediaSequence
        self.sealInitializationSegments = sealInitializationSegments
        self.videoCodecs = videoCodecs
        self.validateClipsWithAVFoundation = validateClipsWithAVFoundation
    }

    // MARK: Derived configurations

    public var scalerConfiguration: HKSVFrameScalerConfiguration {
        HKSVFrameScalerConfiguration(width: videoWidth, height: videoHeight, mode: scalingMode)
    }

    public var hevcConfiguration: HEVCEncoderConfiguration {
        HEVCEncoderConfiguration(
            width: videoWidth,
            height: videoHeight,
            framesPerSecond: framesPerSecond,
            averageBitRate: videoBitRate,
            keyFrameInterval: nil,
            keyFrameIntervalDuration: keyFrameIntervalDuration,
            profileLevel: .mainAutoLevel,
            preferHardwareAcceleration: true,
            requireHardwareAcceleration: false,
            prependParameterSetsToKeyFrames: true,
            prioritizeEncodingSpeedOverQuality: true
        )
    }

    public var audioEncoderConfiguration: HAPAudioEncoderConfiguration {
        HAPAudioEncoderConfiguration(
            codec: .opus,
            sampleRate: audioSampleRate,
            channels: audioChannels,
            bitrate: audioBitRate
        )
    }

    public var resolvedMaximumBufferBytes: Int {
        if let maximumBufferBytes { return max(1, maximumBufferBytes) }
        let videoBytes = Double(max(0, videoBitRate)) * max(0, retainDuration) * 1.5 / 8
        let audioBytes = Double(max(0, audioBitRate)) * max(0, retainDuration) * 1.5 / 8
        return max(4 * 1024 * 1024, Int((videoBytes + audioBytes).rounded(.up)) + 256 * 1024)
    }

    public var bufferConfiguration: HKSVRecordingBufferConfiguration {
        HKSVRecordingBufferConfiguration(
            retainedDuration: retainDuration,
            maximumByteCount: resolvedMaximumBufferBytes,
            maximumVideoFrameCount: maximumVideoFrameCount,
            maximumAudioPacketCount: maximumAudioPacketCount
        )
    }

    public var clipConfiguration: HKSVClipBuildConfiguration {
        HKSVClipBuildConfiguration(
            videoTrackName: videoTrackName,
            audioTrackName: audioTrackName,
            audioChannels: audioChannels,
            audioInputSampleRate: audioSampleRate,
            audioBitRate: audioBitRate,
            segmentDuration: segmentDuration,
            mediaSequence: mediaSequence,
            sealInitializationSegments: sealInitializationSegments,
            videoCodecs: videoCodecs,
            validateWithAVFoundation: validateClipsWithAVFoundation
        )
    }

    public var validationError: String? {
        if let error = scalerConfiguration.validationError { return error }
        guard framesPerSecond.isFinite, framesPerSecond > 0, framesPerSecond <= 240 else {
            return "framesPerSecond must be greater than 0 and at most 240"
        }
        guard videoBitRate > 0, videoBitRate <= 200_000_000 else {
            return "videoBitRate must be between 1 and 200,000,000 bits per second"
        }
        guard keyFrameIntervalDuration.isFinite, keyFrameIntervalDuration > 0 else {
            return "keyFrameIntervalDuration must be greater than 0 seconds"
        }
        guard audioEncoderConfiguration.isValid else {
            return "audioSampleRate must be 16000 or 24000 and audioChannels must be 1 or 2"
        }
        guard audioBitRate > 0 else {
            return "audioBitRate must be greater than 0"
        }
        guard retainDuration.isFinite, retainDuration >= 0.5, retainDuration <= 300 else {
            return "retainDuration must be between 0.5 and 300 seconds"
        }
        if let maximumBufferBytes, maximumBufferBytes < 1 {
            return "maximumBufferBytes must be greater than 0"
        }
        guard maximumVideoFrameCount >= 1, maximumAudioPacketCount >= 1 else {
            return "buffer count limits must be at least 1"
        }
        if let error = clipConfiguration.validationError { return error }
        return nil
    }
}

// MARK: - State and errors

public enum HKSVRecordingPipelineState: Sendable, Equatable {
    case running
    case stopped
}

public enum HKSVRecordingPipelineError: Error, LocalizedError, Sendable, Equatable {
    case invalidConfiguration(String)
    case videoEncoderUnavailable(String)
    case audioEncoderUnavailable
    case notRunning
    case frameScalingFailed(String)
    case encodingFailed(String)
    case missingWindowStart
    case missingWindowStop

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            "Invalid HKSV recording configuration: \(message)."
        case .videoEncoderUnavailable(let message):
            "HEVC encoder unavailable: \(message)."
        case .audioEncoderUnavailable:
            "Opus encoder unavailable on this system."
        case .notRunning:
            "The HKSV recording pipeline is not running."
        case .frameScalingFailed(let message):
            "HKSV frame scaling failed: \(message)."
        case .encodingFailed(let message):
            "HKSV encoding failed: \(message)."
        case .missingWindowStart:
            "The Buffer Upload Command does not carry or reference a clip start timestamp."
        case .missingWindowStop:
            "The Buffer Upload Command does not carry a clip stop timestamp."
        }
    }
}

/// Result of building and uploading one clip.
public struct HKSVClipUploadResult: Sendable {
    public let sessionFolder: UInt64
    public let build: HKSVClipBuildResult
    public let clip: HAPCMAFClip

    public init(sessionFolder: UInt64, build: HKSVClipBuildResult) {
        self.sessionFolder = sessionFolder
        self.build = build
        self.clip = build.clip
    }
}

// MARK: - Ingress queue

/// Thread-safe, bounded hand-off from the synchronous camera taps to the recording actor.
private final class HKSVRecordingIngress: @unchecked Sendable {
    struct VideoItem {
        let pixelBuffer: CVPixelBuffer
        let timestamp: CMTime
    }

    struct AudioItem {
        let chunk: AudioChunk
        let timestamp: CMTime
    }

    struct Batch {
        let video: [VideoItem]
        let audio: [AudioItem]
    }

    private let lock = NSLock()
    private let maximumVideoItems: Int
    private let maximumAudioItems: Int
    private var videoQueue: [VideoItem] = []
    private var audioQueue: [AudioItem] = []
    private var scheduled = false
    private var accepting = true
    private var droppedVideoItems = 0
    private var droppedAudioItems = 0

    init(maximumVideoItems: Int = 90, maximumAudioItems: Int = 240) {
        self.maximumVideoItems = max(1, maximumVideoItems)
        self.maximumAudioItems = max(1, maximumAudioItems)
    }

    /// Enqueues a decoded frame; returns true when the caller should schedule a drain task.
    func enqueueVideo(_ item: VideoItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        if videoQueue.count >= maximumVideoItems {
            videoQueue.removeFirst()
            droppedVideoItems += 1
        }
        videoQueue.append(item)
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    /// Enqueues a decoded PCM chunk; returns true when the caller should schedule a drain task.
    func enqueueAudio(_ item: AudioItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        if audioQueue.count >= maximumAudioItems {
            audioQueue.removeFirst()
            droppedAudioItems += 1
        }
        audioQueue.append(item)
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func setAccepting(_ value: Bool) {
        lock.lock()
        accepting = value
        lock.unlock()
    }

    func takeBatch(maxVideo: Int, maxAudio: Int) -> Batch {
        lock.lock()
        defer { lock.unlock() }
        let videoCount = min(maxVideo, videoQueue.count)
        let audioCount = min(maxAudio, audioQueue.count)
        let video = videoCount > 0 ? Array(videoQueue.prefix(videoCount)) : []
        let audio = audioCount > 0 ? Array(audioQueue.prefix(audioCount)) : []
        if videoCount > 0 { videoQueue.removeFirst(videoCount) }
        if audioCount > 0 { audioQueue.removeFirst(audioCount) }
        return Batch(video: video, audio: audio)
    }

    /// Marks the drain task finished; returns true when more work is queued and accepted.
    func finishDrain() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        scheduled = false
        return accepting && (!videoQueue.isEmpty || !audioQueue.isEmpty)
    }

    func clearPending() {
        lock.lock()
        let videoCount = videoQueue.count
        let audioCount = audioQueue.count
        videoQueue.removeAll(keepingCapacity: false)
        audioQueue.removeAll(keepingCapacity: false)
        droppedVideoItems += videoCount
        droppedAudioItems += audioCount
        lock.unlock()
    }

    /// Clears queued items and resets the scheduled flag before resuming ingestion.
    func prepareForStart() {
        lock.lock()
        droppedVideoItems += videoQueue.count
        droppedAudioItems += audioQueue.count
        videoQueue.removeAll(keepingCapacity: false)
        audioQueue.removeAll(keepingCapacity: false)
        scheduled = false
        lock.unlock()
    }

    var droppedCounts: (video: Int, audio: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (droppedVideoItems, droppedAudioItems)
    }
}

// MARK: - Pipeline

/// Per-camera HomeKit Secure Video v2 recording pipeline.
///
/// Data flow:
/// `CameraPipeline` decoded-frame tap → scaled to the configured output size with vImage →
/// `HEVCEncoder` (HEVC Main, 90 kHz, no B-frames, 2 s keyframe interval) and audio tap →
/// `HAPAudioEncoder` (Opus 24 kHz mono, 20 ms packets) → `HKSVRecordingBuffer` (bounded ring
/// buffer, wall-clock indexed) → `HKSVClipBuilder` (single-track fMP4 init + ~4 s CMAF segments
/// per track, multivariant playlist, AVFoundation validation) → `HAPCMAFClip` →
/// `HKSVClipUploader` (AES-GCM sealing + mTLS HTTP upload).
///
/// Threading: the actor owns the encoders, scaler and ring buffer. Camera taps call the
/// `nonisolated` `feed(...)` methods, which only enqueue into a bounded queue and schedule one
/// drain task, so the RTSP reader loop is never blocked by scaling or encoding. `ingest(...)`
/// encodes directly (used by tests and offline tools). All public state is read through actor
/// methods.
public actor HKSVRecordingPipeline {
    public nonisolated let configuration: HKSVRecordingConfiguration
    /// Current lifecycle state (`.running` after `init`, `.stopped` after `stop()`).
    public private(set) var state: HKSVRecordingPipelineState = .running
    /// Anchor mapping the camera timeline to wall-clock time for newly ingested samples.
    public private(set) var wallClockAnchor: HKSVWallClockAnchor
    /// Description of the most recent non-fatal ingestion error (encoding/scaling failure),
    /// cleared when the next frame is ingested successfully.
    public private(set) var lastErrorDescription: String?
    /// Number of encoded video frames / Opus packets produced since `init` or the last `reset()`.
    public private(set) var encodedVideoFrameCount = 0
    public private(set) var encodedAudioPacketCount = 0

    private let ingress = HKSVRecordingIngress()
    private let scaler: HKSVFrameScaler
    private let videoEncoder: HEVCEncoder
    private let audioEncoder: HAPAudioEncoder
    private var buffer: HKSVRecordingBuffer
    private var pendingVideoSubmissions: [(mediaTime: CMTime, wallClock: Date)] = []
    private var lastAudioInputEndMediaTime: CMTime?
    private var lastAudioFrameMediaTime: CMTime?
    private var uploadSessionStarts: [UInt64: Date] = [:]

    // MARK: Init

    public init(
        configuration: HKSVRecordingConfiguration = HKSVRecordingConfiguration(),
        anchor: HKSVWallClockAnchor? = nil
    ) throws {
        if let error = configuration.validationError {
            throw HKSVRecordingPipelineError.invalidConfiguration(error)
        }
        let scaler: HKSVFrameScaler
        do {
            scaler = try HKSVFrameScaler(configuration: configuration.scalerConfiguration)
        } catch {
            throw HKSVRecordingPipelineError.invalidConfiguration(error.localizedDescription)
        }
        let videoEncoder: HEVCEncoder
        do {
            videoEncoder = try HEVCEncoder(configuration: configuration.hevcConfiguration)
        } catch {
            throw HKSVRecordingPipelineError.videoEncoderUnavailable(error.localizedDescription)
        }
        guard let audioEncoder = HAPAudioEncoder(configuration: configuration.audioEncoderConfiguration) else {
            throw HKSVRecordingPipelineError.audioEncoderUnavailable
        }
        self.configuration = configuration
        self.scaler = scaler
        self.videoEncoder = videoEncoder
        self.audioEncoder = audioEncoder
        self.buffer = HKSVRecordingBuffer(configuration: configuration.bufferConfiguration)
        self.wallClockAnchor = anchor ?? HKSVWallClockAnchor(wallClock: Date(), mediaTime: .zero)
    }

    // MARK: Camera tap integration

    /// Nonisolated callback suitable for `CameraPipeline.setDecodedFrameTap(_:)`; captures the
    /// pipeline weakly and never blocks the caller.
    public nonisolated func cameraDecodedFrameTap() -> @Sendable (CVPixelBuffer, CMTime) -> Void {
        { [weak self] pixelBuffer, timestamp in
            self?.feed(pixelBuffer: pixelBuffer, timestamp: timestamp)
        }
    }

    /// Nonisolated callback suitable for `CameraPipeline.setAudioTap(_:)`.
    public nonisolated func cameraAudioTap() -> @Sendable (AudioTapChunk) -> Void {
        { [weak self] item in
            self?.feed(audio: item.chunk, timestamp: item.timestamp)
        }
    }

    /// Enqueues a decoded camera frame (safe to call from the camera reader task; returns
    /// immediately). Dropped when the pipeline is stopped. If the queue backs up, the oldest
    /// queued frames are discarded first.
    public nonisolated func feed(pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        let item = HKSVRecordingIngress.VideoItem(pixelBuffer: pixelBuffer, timestamp: timestamp)
        if ingress.enqueueVideo(item) {
            Task { await self.drainPending() }
        }
    }

    /// Enqueues a decoded PCM chunk (safe to call from the camera reader task; returns
    /// immediately). Dropped when the pipeline is stopped.
    public nonisolated func feed(audio chunk: AudioChunk, timestamp: CMTime) {
        let item = HKSVRecordingIngress.AudioItem(chunk: chunk, timestamp: timestamp)
        if ingress.enqueueAudio(item) {
            Task { await self.drainPending() }
        }
    }

    /// Feeds a decoded frame and encodes it inline (awaiting completion). Drains any queued
    /// camera-tap items first so ordering is preserved.
    public func ingest(pixelBuffer: CVPixelBuffer, timestamp: CMTime) throws {
        guard state == .running else { throw HKSVRecordingPipelineError.notRunning }
        processAllPendingLocked()
        encodeVideoLocked(pixelBuffer, timestamp: timestamp)
    }

    /// Feeds a decoded PCM chunk and encodes it inline (awaiting completion).
    public func ingest(audio chunk: AudioChunk, timestamp: CMTime) throws {
        guard state == .running else { throw HKSVRecordingPipelineError.notRunning }
        processAllPendingLocked()
        encodeAudioLocked(chunk, timestamp: timestamp)
    }

    /// Queues an `AudioTapChunk` exactly as delivered by `CameraPipeline.setAudioTap`.
    public nonisolated func feed(audioTapChunk: AudioTapChunk) {
        feed(audio: audioTapChunk.chunk, timestamp: audioTapChunk.timestamp)
    }

    // MARK: Lifecycle

    /// Updates the wall-clock anchor used for subsequently ingested samples. Pending frames are
    /// flushed under the previous anchor first, the Opus encoder timeline is reset and the next
    /// HEVC frame is forced to be a keyframe. Call when the camera stream restarts (its
    /// presentation timeline restarts at zero).
    public func updateWallClockAnchor(_ anchor: HKSVWallClockAnchor) {
        guard state == .running else {
            wallClockAnchor = anchor
            return
        }
        processAllPendingLocked()
        flushVideoEncoderLocked()
        wallClockAnchor = anchor
        resetAudioTimelineLocked()
        videoEncoder.forceKeyFrame()
    }

    /// Starts (or resumes) ingestion. When resuming from `.stopped`, queued items are discarded,
    /// the next video frame is forced to be a keyframe and the audio encoder starts on a fresh
    /// timeline. Samples already in the buffer remain available for clips.
    public func start(anchor: HKSVWallClockAnchor? = nil) throws {
        if let anchor {
            if state == .running {
                updateWallClockAnchor(anchor)
                return
            }
            wallClockAnchor = anchor
        }
        guard state != .running else { return }
        ingress.prepareForStart()
        videoEncoder.forceKeyFrame()
        resetAudioTimelineLocked()
        state = .running
        ingress.setAccepting(true)
    }

    /// Stops ingestion: rejects new tap input, drains queued items and flushes the encoders so
    /// the last frames/packets land in the buffer. The buffer stays readable for clip generation;
    /// call `start(anchor:)` to resume (for example after a stream reconnect).
    public func stop() {
        guard state == .running else { return }
        state = .stopped
        ingress.setAccepting(false)
        processAllPendingLocked()
        flushVideoEncoderLocked()
        flushAudioEncoderLocked()
    }

    /// Clears the recording buffer and encoder state (`reset` keeps the current lifecycle state).
    public func reset() {
        ingress.clearPending()
        if state == .running {
            processAllPendingLocked()
            flushVideoEncoderLocked()
            flushAudioEncoderLocked()
        } else {
            pendingVideoSubmissions.removeAll()
            resetAudioTimelineLocked()
        }
        buffer.reset()
        encodedVideoFrameCount = 0
        encodedAudioPacketCount = 0
        lastErrorDescription = nil
        videoEncoder.forceKeyFrame()
    }

    // MARK: Buffer inspection

    public var bufferStatistics: HKSVRecordingBufferStatistics {
        buffer.statistics
    }

    /// Seconds of media currently retained (newest sample end minus oldest sample start).
    public var bufferedDuration: TimeInterval {
        buffer.bufferedDuration
    }

    public var bufferedVideoFrameCount: Int { buffer.videoFrames.count }
    public var bufferedAudioPacketCount: Int { buffer.audioPackets.count }
    public var bufferedByteCount: Int { buffer.totalByteCount }
    public var hevcParameterSets: HEVCParameterSets? { buffer.parameterSets }
    public var droppedIngressCounts: (video: Int, audio: Int) { ingress.droppedCounts }

    /// Snapshot of the HEVC frames currently in the ring buffer (oldest first).
    public func bufferedVideoFrames() -> [HKSVBufferedVideoFrame] { buffer.videoFrames }

    /// Snapshot of the Opus packets currently in the ring buffer (oldest first).
    public func bufferedAudioPackets() -> [HKSVBufferedAudioPacket] { buffer.audioPackets }

    // MARK: Clip generation

    /// Extracts the buffer's samples for a wall-clock window without building the clip.
    public func selection(from start: Date, to end: Date) -> HKSVRecordingSelection {
        buffer.selection(for: HKSVRecordingWindow(start: start, end: end))
    }

    /// Builds a clip for a wall-clock window from `start` to `end` and returns the full build
    /// result (clip, clip origin, codec string, bandwidth, AVFoundation validation report).
    public func makeClipResult(
        from start: Date,
        to end: Date,
        contentKey: HAPCMAFContentKey,
        sessionFolder: UInt64,
        sensorUUID: UUID? = nil,
        validate: Bool? = nil
    ) async throws -> HKSVClipBuildResult {
        let window = HKSVRecordingWindow(start: start, end: end)
        guard window.isValid else { throw HKSVClipError.invalidWindow }
        let selection = buffer.selection(for: window)
        guard !selection.isEmpty else { throw HKSVClipError.emptyClip }
        return try await HKSVClipBuilder.buildClip(
            selection: selection,
            parameterSets: buffer.parameterSets,
            width: configuration.videoWidth,
            height: configuration.videoHeight,
            contentKey: contentKey,
            sessionFolder: sessionFolder,
            sensorUUID: sensorUUID,
            configuration: configuration.clipConfiguration,
            validate: validate ?? configuration.validateClipsWithAVFoundation
        )
    }

    /// Builds an upload-ready clip for the wall-clock window `[start, end)`.
    public func makeClip(
        from start: Date,
        to end: Date,
        contentKey: HAPCMAFContentKey,
        sessionFolder: UInt64,
        sensorUUID: UUID? = nil,
        validate: Bool? = nil
    ) async throws -> HAPCMAFClip {
        try await makeClipResult(
            from: start,
            to: end,
            contentKey: contentKey,
            sessionFolder: sessionFolder,
            sensorUUID: sensorUUID,
            validate: validate
        ).clip
    }

    /// Builds an upload-ready clip from 64-bit NTP timestamps (Buffer Upload Command Start/Stop).
    public func makeClip(
        ntpStart: UInt64,
        ntpStop: UInt64,
        contentKey: HAPCMAFContentKey,
        sessionFolder: UInt64,
        sensorUUID: UUID? = nil,
        validate: Bool? = nil
    ) async throws -> HAPCMAFClip {
        let start = HKSVFMP4.date(fromNTPTimestamp: ntpStart)
        let end = HKSVFMP4.date(fromNTPTimestamp: ntpStop)
        return try await makeClip(
            from: start,
            to: end,
            contentKey: contentKey,
            sessionFolder: sessionFolder,
            sensorUUID: sensorUUID,
            validate: validate
        )
    }

    // MARK: Buffer Upload Command

    /// Registers the start timestamp of a Buffer Upload session (the `Start` field of a
    /// `.start` or `.startAndStop` command). Returns the resolved clip start date.
    @discardableResult
    public func registerBufferUploadStart(sessionID: UInt64, ntpStart: UInt64) -> Date {
        let start = HKSVFMP4.date(fromNTPTimestamp: ntpStart)
        uploadSessionStarts[sessionID] = start
        return start
    }

    /// Registers the start of a Buffer Upload session from an explicit wall-clock date.
    @discardableResult
    public func registerBufferUploadStart(sessionID: UInt64, start: Date) -> Date {
        uploadSessionStarts[sessionID] = start
        return start
    }

    /// Resolves the clip window for a Buffer Upload Command.
    ///
    /// - `.start`: needs `Start`; uses `Stop` only when present (normally a `.start` command
    ///   only opens the session).
    /// - `.startAndStop`: uses `Start` and `Stop` (defaults to `now` when `Stop` is absent).
    /// - `.stop`: uses `Stop` (defaults to `now` for `.finalize`) and the start registered for
    ///   `sessionID`, or the command's own `Start` field when present.
    public func resolveWindow(for command: HKSVBufferUploadCommand, now: Date = Date()) throws -> HKSVRecordingWindow {
        let start: Date
        if let ntpStart = command.start {
            start = HKSVFMP4.date(fromNTPTimestamp: ntpStart)
        } else if let tracked = uploadSessionStarts[command.sessionID] {
            start = tracked
        } else {
            throw HKSVRecordingPipelineError.missingWindowStart
        }

        let stop: Date
        switch command.command {
        case .start:
            guard let ntpStop = command.stop else {
                throw HKSVRecordingPipelineError.missingWindowStop
            }
            stop = HKSVFMP4.date(fromNTPTimestamp: ntpStop)
        case .startAndStop:
            stop = command.stop.map { HKSVFMP4.date(fromNTPTimestamp: $0) } ?? now
        case .stop:
            if let ntpStop = command.stop {
                stop = HKSVFMP4.date(fromNTPTimestamp: ntpStop)
            } else if command.stopAction == .finalize {
                stop = now
            } else {
                throw HKSVRecordingPipelineError.missingWindowStop
            }
        }
        let window = HKSVRecordingWindow(start: start, end: stop)
        guard window.isValid else { throw HKSVClipError.invalidWindow }
        return window
    }

    /// Handles a `Buffer Upload Command` write from the Home hub.
    ///
    /// - `.start`: remembers the session's start timestamp and returns nil (no clip is uploaded
    ///   until a `.stop` / `.finalize` command arrives).
    /// - `.startAndStop`: builds the clip for `[Start, Stop]` (Stop defaults to `now`), uploads
    ///   it through `uploader` and returns the result.
    /// - `.stop`: builds the clip from the session's registered start (or the command's `Start`)
    ///   to `Stop`, uploads it, and ends the session for `.finalize` (a `.pause` keeps the start
    ///   so a later `.stop` can extend the clip).
    public func handleBufferUploadCommand(
        _ command: HKSVBufferUploadCommand,
        uploader: HKSVClipUploader,
        sensorUUID: UUID? = nil,
        now: Date = Date(),
        validate: Bool? = nil
    ) async throws -> HKSVClipUploadResult? {
        if command.command == .start, command.stop == nil {
            guard let ntpStart = command.start else {
                throw HKSVRecordingPipelineError.missingWindowStart
            }
            uploadSessionStarts[command.sessionID] = HKSVFMP4.date(fromNTPTimestamp: ntpStart)
            return nil
        }

        let window = try resolveWindow(for: command, now: now)
        let folder = uploader.nextSessionFolder()
        let build = try await makeClipResult(
            from: window.start,
            to: window.end,
            contentKey: uploader.contentKey,
            sessionFolder: folder,
            sensorUUID: sensorUUID,
            validate: validate
        )
        try await uploader.uploadClip(build.clip)

        switch command.command {
        case .startAndStop:
            uploadSessionStarts.removeValue(forKey: command.sessionID)
        case .stop:
            if command.stopAction == .finalize {
                uploadSessionStarts.removeValue(forKey: command.sessionID)
            }
        case .start:
            uploadSessionStarts[command.sessionID] = window.start
        }
        return HKSVClipUploadResult(sessionFolder: folder, build: build)
    }

    /// Builds a clip for `[start, end)`, uploads it through `uploader` (which allocates the next
    /// session folder) and returns the result.
    public func uploadClip(
        from start: Date,
        to end: Date,
        using uploader: HKSVClipUploader,
        sensorUUID: UUID? = nil,
        validate: Bool? = nil
    ) async throws -> HKSVClipUploadResult {
        let folder = uploader.nextSessionFolder()
        let build = try await makeClipResult(
            from: start,
            to: end,
            contentKey: uploader.contentKey,
            sessionFolder: folder,
            sensorUUID: sensorUUID,
            validate: validate
        )
        try await uploader.uploadClip(build.clip)
        return HKSVClipUploadResult(sessionFolder: folder, build: build)
    }

    // MARK: Drain task

    private func drainPending() async {
        guard state == .running else {
            // Release the scheduled flag so a later start()/feed() can schedule again.
            _ = ingress.finishDrain()
            return
        }
        while true {
            let batch = ingress.takeBatch(maxVideo: 8, maxAudio: 16)
            if batch.video.isEmpty && batch.audio.isEmpty { break }
            for item in batch.video {
                encodeVideoLocked(item.pixelBuffer, timestamp: item.timestamp)
            }
            for item in batch.audio {
                encodeAudioLocked(item.chunk, timestamp: item.timestamp)
            }
            if Task.isCancelled { break }
            await Task.yield()
        }
        // Items enqueued between the last takeBatch and finishDrain are picked up here.
        if ingress.finishDrain(), state == .running {
            Task { await self.drainPending() }
        }
    }

    /// Drains the ingress queue synchronously (used by stop/ingest/reset/anchor updates).
    private func processAllPendingLocked() {
        while true {
            let batch = ingress.takeBatch(maxVideo: 64, maxAudio: 128)
            if batch.video.isEmpty && batch.audio.isEmpty { break }
            for item in batch.video {
                encodeVideoLocked(item.pixelBuffer, timestamp: item.timestamp)
            }
            for item in batch.audio {
                encodeAudioLocked(item.chunk, timestamp: item.timestamp)
            }
        }
    }

    // MARK: Encoding

    private func encodeVideoLocked(_ pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        guard timestamp.isValid, timestamp.isNumeric else { return }
        let wallClock = wallClockAnchor.date(forMediaTime: timestamp)
        do {
            let scaled = try scaler.scale(pixelBuffer)
            pendingVideoSubmissions.append((mediaTime: timestamp, wallClock: wallClock))
            let frames: [EncodedHEVCFrame]
            do {
                frames = try videoEncoder.encode(scaled, presentationTimestamp: timestamp)
            } catch {
                if !pendingVideoSubmissions.isEmpty {
                    pendingVideoSubmissions.removeLast()
                }
                throw error
            }
            appendEncodedVideoFramesLocked(frames)
            lastErrorDescription = nil
        } catch {
            lastErrorDescription = String(describing: error)
        }
    }

    private func appendEncodedVideoFramesLocked(_ frames: [EncodedHEVCFrame]) {
        for frame in frames {
            guard let submission = takeSubmissionLocked(for: frame.presentationTimestamp) else {
                continue
            }
            let buffered = HKSVBufferedVideoFrame(
                data: frame.data,
                mediaTime: submission.mediaTime,
                wallClock: submission.wallClock,
                duration: frame.duration,
                isSyncSample: frame.isSyncSample,
                parameterSets: frame.parameterSets
            )
            buffer.append(video: buffered)
            encodedVideoFrameCount += 1
        }
    }

    /// Matches an encoder output frame to its submission (for the wall-clock date), discarding
    /// submissions the encoder dropped.
    private func takeSubmissionLocked(for mediaTime: CMTime) -> (mediaTime: CMTime, wallClock: Date)? {
        guard !pendingVideoSubmissions.isEmpty else { return nil }
        if let index = pendingVideoSubmissions.firstIndex(where: { $0.mediaTime == mediaTime }) {
            if index > 0 {
                pendingVideoSubmissions.removeFirst(index)
            }
            return pendingVideoSubmissions.removeFirst()
        }
        // Fall back to the oldest submission when timestamps cannot be compared exactly.
        return pendingVideoSubmissions.removeFirst()
    }

    private func flushVideoEncoderLocked() {
        do {
            let frames = try videoEncoder.flush()
            appendEncodedVideoFramesLocked(frames)
            pendingVideoSubmissions.removeAll()
        } catch {
            pendingVideoSubmissions.removeAll()
            lastErrorDescription = String(describing: error)
        }
    }

    private func encodeAudioLocked(_ chunk: AudioChunk, timestamp: CMTime) {
        guard timestamp.isValid, timestamp.isNumeric, !chunk.isEmpty else { return }
        let sampleRate = max(1, chunk.sampleRate.rounded())
        let chunkDuration = CMTime(value: CMTimeValue(chunk.frameCount), timescale: CMTimeScale(sampleRate))
        if let lastEnd = lastAudioInputEndMediaTime {
            let delta = CMTimeGetSeconds(CMTimeSubtract(timestamp, lastEnd))
            // A gap (> 250 ms) or a jump backwards means the camera timeline restarted or audio
            // was interrupted: restart the Opus encoder so its output re-anchors at this chunk.
            if !delta.isFinite || delta < -0.02 || delta > 0.25 {
                resetAudioTimelineLocked()
            }
        }
        lastAudioInputEndMediaTime = CMTimeAdd(timestamp, chunkDuration)
        do {
            let frames = try audioEncoder.encode(chunk, timestamp: timestamp)
            appendEncodedAudioFramesLocked(frames)
            lastErrorDescription = nil
        } catch {
            lastErrorDescription = String(describing: error)
        }
    }

    private func appendEncodedAudioFramesLocked(_ frames: [HAPAudioFrame]) {
        let packetDuration = CMTime(value: 960, timescale: 48_000)
        for frame in frames {
            let mediaTime: CMTime
            if let timestamp = frame.timestamp, timestamp.isValid, timestamp.isNumeric {
                mediaTime = timestamp
            } else if let last = lastAudioFrameMediaTime {
                mediaTime = CMTimeAdd(last, CMTime(value: CMTimeValue(frame.frameCount), timescale: CMTimeScale(max(1, frame.sampleRate))))
            } else {
                continue
            }
            lastAudioFrameMediaTime = mediaTime
            let packet = HKSVBufferedAudioPacket(
                data: frame.data,
                mediaTime: mediaTime,
                wallClock: wallClockAnchor.date(forMediaTime: mediaTime),
                duration: packetDuration
            )
            buffer.append(audio: packet)
            encodedAudioPacketCount += 1
        }
    }

    private func flushAudioEncoderLocked() {
        do {
            let frames = try audioEncoder.flush()
            appendEncodedAudioFramesLocked(frames)
        } catch {
            lastErrorDescription = String(describing: error)
        }
        lastAudioInputEndMediaTime = nil
        lastAudioFrameMediaTime = nil
    }

    /// Discards buffered PCM and restarts the Opus timestamp timeline on the next chunk.
    private func resetAudioTimelineLocked() {
        audioEncoder.reset()
        lastAudioInputEndMediaTime = nil
        lastAudioFrameMediaTime = nil
    }
}
