import CoreMedia
import CoreVideo
import Foundation
import os

private let hksvPipelineLog = Logger(subsystem: "com.swiftnvr.SwiftNVR", category: "HKSVRecording")

// MARK: - Events and attachments

/// Events produced by a running HKSV recording pipeline for one attached HDS recording stream.
public enum HKSVRecordingEvent: Sendable, Equatable {
    /// The fMP4 initialization segment (`ftyp` + `moov`) became available.
    case initialization(Data)
    /// One keyframe-aligned fragmented-MP4 media segment (`moof` + `mdat`).
    case segment(HKSVMediaSegment)
    /// The camera stream restarted or the pipeline failed; the hub stream must be closed and a
    /// new one opened by the hub for the next event.
    case failed(String)
}

/// Snapshot of the pipeline handed to one HDS `dataSend` recording stream.
public struct HKSVRecordingStreamAttachment: Sendable {
    public let id: UUID
    /// Initialization segment when one has already been produced.
    public let initializationSegment: Data?
    /// Prebuffer segments to send immediately after the initialization segment.
    public let bufferedSegments: [HKSVMediaSegment]
    /// Future initialization/segment/failure events.
    public let events: AsyncStream<HKSVRecordingEvent>
}

// MARK: - Configuration

/// Encoded media settings for one camera's classic HKSV recording pipeline, derived from the
/// hub's `SelectedCameraRecordingConfiguration`.
public struct HKSVRecordingPipelineConfiguration: Sendable, Equatable {
    public var videoWidth: Int
    public var videoHeight: Int
    public var framesPerSecond: Double
    public var videoBitRate: Int
    public var keyFrameInterval: TimeInterval
    public var videoProfile: H264Profile
    public var scalingMode: HKSVFrameScalingMode
    public var audioEnabled: Bool
    public var audioCodec: HKSVAudioCodecType
    public var audioSampleRate: Int
    public var audioChannels: Int
    public var audioBitRate: Int
    public var prebufferDuration: TimeInterval
    public var fragmentDuration: TimeInterval
    public var retainedDuration: TimeInterval

    public init?(
        selected: HKSVSelectedRecordingConfiguration,
        audioEnabled: Bool = true
    ) {
        guard selected.video.codecType == .h264 else { return nil }
        let width = Int(selected.videoWidth)
        let height = Int(selected.videoHeight)
        guard width >= 16, height >= 16, width <= 4096, height <= 4096,
              width % 2 == 0, height % 2 == 0 else { return nil }
        let fps = Double(selected.videoFrameRate)
        guard fps.isFinite, fps >= 1, fps <= 120 else { return nil }
        // The hub's selected bitrate is a request, not a cap: it defaults to 2000 kbps
        // when the accessory does not advertise one, which starves 1080p/1440p@30 and
        // visibly smears motion. Encode at a quality floor scaled by pixels × frame
        // rate (same approach as the live transcoder), honouring higher hub requests.
        let qualityFloor = Int((Double(width * height) * fps * 0.05).rounded())
        let bitrate = min(max(selected.videoBitrateBps, qualityFloor, 500_000), 12_000_000)
        let fragment = min(max(Double(selected.keyFrameIntervalMs) / 1000.0, 1.0), 10.0)
        let prebuffer = min(max(Double(selected.prebufferLengthMs) / 1000.0, 0.0), 15.0)
        let sampleRate = selected.audioSampleRateHz
        let channels = min(max(selected.audioChannels, 1), 2)
        // Stay within the hub-selected AAC-LC bitrate as well as its sample rate/channel layout.
        let audioBitRate = min(max(selected.audioMaxBitrateBps, 8_000), 192_000)
        if audioEnabled, selected.audio.codecType == .aacELD, sampleRate != 16_000, sampleRate != 24_000 {
            return nil
        }
        let profile: H264Profile
        switch selected.video.profiles.first ?? 2 {
        case 0: profile = .baseline
        case 1: profile = .main
        default: profile = .high
        }
        self.videoWidth = width
        self.videoHeight = height
        self.framesPerSecond = fps
        self.videoBitRate = bitrate
        self.keyFrameInterval = fragment
        self.videoProfile = profile
        self.scalingMode = .letterbox
        self.audioEnabled = audioEnabled
        self.audioCodec = selected.audio.codecType
        self.audioSampleRate = sampleRate
        self.audioChannels = channels
        self.audioBitRate = audioBitRate
        self.prebufferDuration = prebuffer
        self.fragmentDuration = fragment
        self.retainedDuration = min(max(prebuffer + 2 * fragment, 12.0), 40.0)
    }

    public var h264Configuration: H264EncoderConfiguration {
        H264EncoderConfiguration(
            width: videoWidth,
            height: videoHeight,
            framesPerSecond: framesPerSecond,
            averageBitRate: videoBitRate,
            keyFrameInterval: nil,
            keyFrameIntervalDuration: fragmentDuration,
            profile: videoProfile,
            preferHardwareAcceleration: true,
            requireHardwareAcceleration: false,
            prependParameterSetsToKeyFrames: true,
            // Speed over quality: recording quality is governed by the bitrate floor, and
            // faster per-frame encodes shorten the queue behind the shared hardware encoder
            // when 12 cameras (plus live sessions) contend for it.
            prioritizeEncodingSpeedOverQuality: true
        )
    }

    public var audioEncoderConfiguration: HAPAudioEncoderConfiguration? {
        guard audioEnabled else { return nil }
        switch audioCodec {
        case .aacLC:
            return HAPAudioEncoderConfiguration(
                codec: .aacLC,
                sampleRate: audioSampleRate,
                channels: audioChannels,
                bitrate: audioBitRate
            )
        case .aacELD:
            return HAPAudioEncoderConfiguration(
                codec: .aacELD,
                sampleRate: audioSampleRate,
                channels: audioChannels,
                bitrate: audioBitRate
            )
        }
    }

    public var validationError: String? {
        if let error = h264Configuration.validationError { return error }
        if audioEnabled {
            guard let audio = audioEncoderConfiguration, audio.isValid else {
                return "unsupported AAC recording configuration (sample rate \(audioSampleRate), channels \(audioChannels))"
            }
        }
        guard prebufferDuration.isFinite, prebufferDuration >= 0, prebufferDuration <= 15 else {
            return "prebufferDuration must be between 0 and 15 seconds"
        }
        guard fragmentDuration.isFinite, fragmentDuration >= 1, fragmentDuration <= 10 else {
            return "fragmentDuration must be between 1 and 10 seconds"
        }
        if let error = HKSVFrameScalerConfiguration(width: videoWidth, height: videoHeight, mode: scalingMode).validationError {
            return error
        }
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

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let message):
            "Invalid HKSV recording configuration: \(message)."
        case .videoEncoderUnavailable(let message):
            "H.264 encoder unavailable: \(message)."
        case .audioEncoderUnavailable:
            "AAC audio encoder unavailable on this system."
        case .notRunning:
            "The HKSV recording pipeline is not running."
        }
    }
}

// MARK: - Ingress queue

/// Thread-safe, bounded hand-off from the synchronous camera taps to the recording actor.
final class HKSVRecordingIngress: @unchecked Sendable {
    struct VideoItem {
        let pixelBuffer: CVPixelBuffer
        let timestamp: CMTime
    }

    struct AudioItem {
        let chunk: AudioChunk
        let timestamp: CMTime
    }

    struct EncodedAudioItem {
        let frame: EncodedAudioFrame
    }

    struct Batch {
        let video: [VideoItem]
        let audio: [AudioItem]
        let encodedAudio: [EncodedAudioItem]
    }

    private let lock = NSLock()
    private let maximumVideoItems: Int
    private let maximumAudioItems: Int
    private var videoQueue: [VideoItem] = []
    private var audioQueue: [AudioItem] = []
    private var encodedAudioQueue: [EncodedAudioItem] = []
    private var scheduled = false
    private var accepting = true
    private var droppedVideo = 0

    var droppedVideoItems: Int {
        lock.lock()
        defer { lock.unlock() }
        return droppedVideo
    }

    init(maximumVideoItems: Int = 30, maximumAudioItems: Int = 150) {
        self.maximumVideoItems = max(1, maximumVideoItems)
        self.maximumAudioItems = max(1, maximumAudioItems)
    }

    func enqueueVideo(_ item: VideoItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        if videoQueue.count >= maximumVideoItems {
            videoQueue.removeFirst()
            droppedVideo += 1
        }
        videoQueue.append(item)
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func enqueueAudio(_ item: AudioItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        if audioQueue.count >= maximumAudioItems {
            audioQueue.removeFirst()
        }
        audioQueue.append(item)
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    func enqueueEncodedAudio(_ item: EncodedAudioItem) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard accepting else { return false }
        if encodedAudioQueue.count >= maximumAudioItems {
            encodedAudioQueue.removeFirst()
        }
        encodedAudioQueue.append(item)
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
        let encodedAudioCount = min(maxAudio, encodedAudioQueue.count)
        let video = videoCount > 0 ? Array(videoQueue.prefix(videoCount)) : []
        let audio = audioCount > 0 ? Array(audioQueue.prefix(audioCount)) : []
        let encodedAudio = encodedAudioCount > 0 ? Array(encodedAudioQueue.prefix(encodedAudioCount)) : []
        if videoCount > 0 { videoQueue.removeFirst(videoCount) }
        if audioCount > 0 { audioQueue.removeFirst(audioCount) }
        if encodedAudioCount > 0 { encodedAudioQueue.removeFirst(encodedAudioCount) }
        return Batch(video: video, audio: audio, encodedAudio: encodedAudio)
    }

    func finishDrain() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        // Stays scheduled when the caller is to continue, so there is only ever one drain.
        scheduled = accepting && (!videoQueue.isEmpty || !audioQueue.isEmpty || !encodedAudioQueue.isEmpty)
        return scheduled
    }

    func clearPending() {
        lock.lock()
        videoQueue.removeAll(keepingCapacity: false)
        audioQueue.removeAll(keepingCapacity: false)
        encodedAudioQueue.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

// MARK: - Pipeline

/// Per-camera classic HomeKit Secure Video recording pipeline.
///
/// Data flow: `CameraPipeline` decoded-frame tap → vImage scaling to the hub-selected size →
/// `H264Encoder` (VideoToolbox, no B-frames, keyframe every fragment interval) and audio tap →
/// `HAPAudioEncoder` (AAC-LC) → `FragmentedMP4Muxer` (`avc1` + `mp4a` tracks) → keyframe-aligned
/// `moof`+`mdat` fragments kept in a bounded ring buffer and delivered to attached HDS
/// `dataSend` recording streams together with the initialization segment.
public actor HKSVRecordingPipeline: HKSVRecordingSource {
    public nonisolated let configuration: HKSVRecordingPipelineConfiguration
    /// True when VideoToolbox created a hardware H.264 encoder for this pipeline. A false value
    /// means it silently fell back to software encoding (much more CPU under 12-camera load).
    public nonisolated let isHardwareAccelerated: Bool
    public private(set) var state: HKSVRecordingPipelineState = .running
    public private(set) var lastErrorDescription: String?
    public private(set) var encodedVideoFrameCount = 0
    public private(set) var encodedAudioPacketCount = 0
    public private(set) var initializationSegment: Data?
    public private(set) var segments: [HKSVMediaSegment] = []
    public private(set) var streamOrigin: CMTime?

    /// A serial queue of its own: it runs jobs in arrival order, whereas the default executor
    /// prefers priority and can put off a hub's stream request for as long as frames keep coming.
    /// It also keeps the blocking encoder calls off the shared cooperative pool.
    private let queue = DispatchSerialQueue(label: "com.swiftnvr.hksv-recorder", qos: .userInitiated)
    public nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
    private let ingress = HKSVRecordingIngress()
    /// Camera frames discarded because encoding could not keep up.
    public nonisolated var droppedVideoFrameCount: Int { ingress.droppedVideoItems }
    private var scaler: HKSVFrameScaler
    private var videoEncoder: H264Encoder
    private var audioEncoder: HAPAudioEncoder?
    private var muxer: FragmentedMP4Muxer?
    private var lastVideoPTS: CMTime?
    /// One encoded video frame held back until the next frame's timestamp arrives so each sample
    /// carries the source's real frame duration instead of the nominal configured frame rate.
    private var pendingVideoFrame: EncodedH264Frame?
    private var lastVideoFrameInterval: CMTime?
    private var lastAudioPTS: CMTime?
    private var fragmentStartPTS: CMTime?
    private var fragmentHasVideo = false
    private var lastKeyFramePTS: CMTime?
    private var cadenceEstimator = FrameCadenceEstimator()
    private var appliedExpectedFrameRate: Double
    private var framesSinceCadenceCheck = 0
    /// Enforces the hub-selected recording frame rate as an upper bound (e.g. a 50 fps camera
    /// recording at 30 fps).
    private var frameRateGate = FrameRateGate()
    private var lastLoggedError: String?
    private var audioPassthroughActive = false
    private var audioPassthroughLogged = false
    private var listeners: [UUID: AsyncStream<HKSVRecordingEvent>.Continuation] = [:]
    private let maxBufferedSegments: Int
    private let maxBufferedBytes: Int

    // MARK: Init

    public init(configuration: HKSVRecordingPipelineConfiguration) throws {
        if let error = configuration.validationError {
            throw HKSVRecordingPipelineError.invalidConfiguration(error)
        }
        let scaler: HKSVFrameScaler
        do {
            scaler = try HKSVFrameScaler(configuration: HKSVFrameScalerConfiguration(
                width: configuration.videoWidth,
                height: configuration.videoHeight,
                mode: configuration.scalingMode
            ))
        } catch {
            throw HKSVRecordingPipelineError.invalidConfiguration(error.localizedDescription)
        }
        let videoEncoder: H264Encoder
        do {
            videoEncoder = try H264Encoder(configuration: configuration.h264Configuration)
        } catch {
            throw HKSVRecordingPipelineError.videoEncoderUnavailable(error.localizedDescription)
        }
        var audioEncoder: HAPAudioEncoder?
        if let audioConfiguration = configuration.audioEncoderConfiguration {
            guard let created = HAPAudioEncoder(configuration: audioConfiguration) else {
                throw HKSVRecordingPipelineError.audioEncoderUnavailable
            }
            audioEncoder = created
        }
        self.configuration = configuration
        self.scaler = scaler
        self.videoEncoder = videoEncoder
        self.isHardwareAccelerated = videoEncoder.isHardwareAccelerated
        self.audioEncoder = audioEncoder
        self.appliedExpectedFrameRate = configuration.framesPerSecond
        self.maxBufferedSegments = max(2, Int((configuration.retainedDuration / max(configuration.fragmentDuration, 0.1)).rounded(.up)) + 1)
        self.maxBufferedBytes = 64 * 1024 * 1024
        if !videoEncoder.isHardwareAccelerated {
            hksvPipelineLog.error("HKSV encoder is SOFTWARE (no hardware H.264 session) \(configuration.videoWidth, privacy: .public)x\(configuration.videoHeight, privacy: .public)@\(configuration.framesPerSecond, privacy: .public)")
        }
    }

    // MARK: Camera tap integration

    /// Nonisolated callback suitable for `CameraPipeline.setDecodedFrameTap(_:)`.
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
    /// immediately). Dropped when the pipeline is stopped.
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

    /// Nonisolated callback suitable for `CameraPipeline.setEncodedAudioTap(_:)`: raw AAC
    /// access units from a camera whose audio already matches the recording profile are
    /// muxed without decoding to PCM and re-encoding.
    public nonisolated func cameraEncodedAudioTap() -> @Sendable (EncodedAudioFrame) -> Void {
        { [weak self] frame in self?.feed(encodedAudio: frame) }
    }

    /// Enqueues a raw encoded camera audio frame (safe to call from the camera reader task).
    public nonisolated func feed(encodedAudio frame: EncodedAudioFrame) {
        let item = HKSVRecordingIngress.EncodedAudioItem(frame: frame)
        if ingress.enqueueEncodedAudio(item) {
            Task { await self.drainPending() }
        }
    }

    /// Feeds a raw encoded audio frame inline for tests and direct callers.
    public func ingest(encodedAudio frame: EncodedAudioFrame) throws {
        guard state == .running else { throw HKSVRecordingPipelineError.notRunning }
        processAllPendingLocked()
        processEncodedAudioLocked(frame)
    }

    /// True when camera AAC can be written directly into a classic HKSV recording: the hub
    /// selected AAC-LC at the camera's sample rate and channel layout, and the stream's
    /// AudioSpecificConfig (if advertised) describes standard AAC-LC at that rate.
    public static func supportsAACPassThrough(
        audio: CameraAudioCodecInfo,
        configuration: HKSVRecordingPipelineConfiguration
    ) -> Bool {
        guard configuration.audioEnabled, configuration.audioCodec == .aacLC,
              audio.codec == .aac,
              audio.clockRate == configuration.audioSampleRate,
              audio.channels == configuration.audioChannels,
              let expected = HAPAudioEncoder.aacLCAudioSpecificConfig(
                  sampleRate: configuration.audioSampleRate,
                  channels: configuration.audioChannels
              ) else { return false }
        if let supplied = audio.audioSpecificConfig, !supplied.isEmpty {
            return Data(supplied.prefix(expected.count)) == expected
        }
        return true
    }

    /// Feeds a decoded frame and encodes it inline (awaiting completion), after draining queued
    /// camera-tap items so ordering is preserved.
    public func ingest(pixelBuffer: CVPixelBuffer, timestamp: CMTime) throws {
        guard state == .running else { throw HKSVRecordingPipelineError.notRunning }
        processAllPendingLocked()
        processVideoLocked(pixelBuffer, timestamp: timestamp)
    }

    /// Feeds a decoded PCM chunk and encodes it inline (awaiting completion).
    public func ingest(audio chunk: AudioChunk, timestamp: CMTime) throws {
        guard state == .running else { throw HKSVRecordingPipelineError.notRunning }
        processAllPendingLocked()
        processAudioLocked(chunk, timestamp: timestamp)
    }

    /// Queues an `AudioTapChunk` exactly as delivered by `CameraPipeline.setAudioTap`.
    public nonisolated func feed(audioTapChunk: AudioTapChunk) {
        feed(audio: audioTapChunk.chunk, timestamp: audioTapChunk.timestamp)
    }

    // MARK: Lifecycle

    /// Stops ingestion, flushes the encoders and closes all attached recording streams. The
    /// pipeline is not reusable afterwards; create a new one from the current configuration.
    public func stop() {
        guard state == .running else { return }
        ingress.setAccepting(false)
        processAllPendingLocked()
        flushEncodersLocked()
        state = .stopped
        ingress.clearPending()
        let active = Array(listeners.values)
        listeners.removeAll()
        for continuation in active { continuation.finish() }
    }

    // MARK: Stream attachment

    /// Attaches one HDS recording stream. The returned attachment carries the initialization
    /// segment and prebuffer segments already produced, plus an event stream for everything
    /// produced from now on.
    public func attachStream(prebufferDuration: TimeInterval? = nil) -> HKSVRecordingStreamAttachment {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: HKSVRecordingEvent.self,
            bufferingPolicy: .unbounded
        )
        if state == .running {
            listeners[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeListener(id) }
            }
        } else {
            continuation.finish()
        }
        let prebuffer = max(0, prebufferDuration ?? configuration.prebufferDuration)
        let segmentCount = max(2, Int((prebuffer / max(configuration.fragmentDuration, 0.1)).rounded(.up)) + 1)
        let buffered = initializationSegment == nil ? [] : Array(segments.suffix(segmentCount))
        return HKSVRecordingStreamAttachment(
            id: id,
            initializationSegment: initializationSegment,
            bufferedSegments: buffered,
            events: stream
        )
    }

    public func attachRecording() -> HKSVRecordingStreamAttachment {
        attachStream(prebufferDuration: configuration.prebufferDuration)
    }

    /// Detaches one previously attached HDS recording stream.
    public func detachStream(id: UUID) {
        removeListener(id)
    }

    private func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)?.finish()
    }

    // MARK: Draining

    private func drainPending() {
        // One batch per turn: when encoding can't keep up the queue never empties, and looping
        // on it would keep the hub's stream requests waiting on this actor for minutes.
        processBatchLocked(ingress.takeBatch(maxVideo: 32, maxAudio: 128))
        if ingress.finishDrain() {
            Task { await self.drainPending() }
        }
    }

    private func processAllPendingLocked() {
        while true {
            let batch = ingress.takeBatch(maxVideo: 32, maxAudio: 128)
            if batch.video.isEmpty && batch.audio.isEmpty { break }
            processBatchLocked(batch)
        }
    }

    private struct OrderedItem {
        let seconds: Double
        let index: Int
        let video: HKSVRecordingIngress.VideoItem?
        let audio: HKSVRecordingIngress.AudioItem?
        let encodedAudio: EncodedAudioFrame?
    }

    private func processBatchLocked(_ batch: HKSVRecordingIngress.Batch) {
        // Fast paths: batches frequently contain only one media type, where timestamp order is
        // already preserved and the allocation + sort can be skipped.
        if batch.audio.isEmpty, batch.encodedAudio.isEmpty {
            for item in batch.video {
                processVideoLocked(item.pixelBuffer, timestamp: item.timestamp)
            }
            return
        }
        if batch.video.isEmpty, batch.encodedAudio.isEmpty {
            for item in batch.audio {
                processAudioLocked(item.chunk, timestamp: item.timestamp)
            }
            return
        }
        if batch.video.isEmpty, batch.audio.isEmpty {
            for item in batch.encodedAudio {
                processEncodedAudioLocked(item.frame)
            }
            return
        }
        var items: [OrderedItem] = []
        items.reserveCapacity(batch.video.count + batch.audio.count + batch.encodedAudio.count)
        var index = 0
        for item in batch.video {
            let seconds = CMTimeGetSeconds(item.timestamp)
            items.append(OrderedItem(seconds: seconds.isFinite ? seconds : 0, index: index, video: item, audio: nil, encodedAudio: nil))
            index += 1
        }
        for item in batch.audio {
            let seconds = CMTimeGetSeconds(item.timestamp)
            items.append(OrderedItem(seconds: seconds.isFinite ? seconds : 0, index: index, video: nil, audio: item, encodedAudio: nil))
            index += 1
        }
        for item in batch.encodedAudio {
            let seconds = CMTimeGetSeconds(item.frame.timestamp)
            items.append(OrderedItem(seconds: seconds.isFinite ? seconds : 0, index: index, video: nil, audio: nil, encodedAudio: item.frame))
            index += 1
        }
        items.sort { lhs, rhs in
            if lhs.seconds != rhs.seconds { return lhs.seconds < rhs.seconds }
            // Video first at equal timestamps so a fragment always starts with its keyframe.
            if (lhs.video != nil) != (rhs.video != nil) { return lhs.video != nil }
            return lhs.index < rhs.index
        }
        for item in items {
            if let video = item.video {
                processVideoLocked(video.pixelBuffer, timestamp: video.timestamp)
            } else if let audio = item.audio {
                processAudioLocked(audio.chunk, timestamp: audio.timestamp)
            } else if let frame = item.encodedAudio {
                processEncodedAudioLocked(frame)
            }
        }
    }

    // MARK: Video

    private func processVideoLocked(_ pixelBuffer: CVPixelBuffer, timestamp: CMTime) {
        guard state == .running else { return }
        guard timestamp.isValid, timestamp.isNumeric else {
            recordError("invalid video presentation timestamp")
            return
        }
        let lastSeenPTS = pendingVideoFrame?.presentationTimestamp ?? lastVideoPTS
        if let last = lastSeenPTS, CMTimeCompare(timestamp, last) <= 0 {
            if CMTimeCompare(timestamp, last) < 0 {
                restartLocked(reason: "camera stream timing restarted")
            } else {
                return
            }
        }

        // Cap the recording frame rate at the hub-selected profile. Cameras that run faster
        // than the selected rate (for example 50 fps into a 30 fps recording) must have frames
        // dropped consistently rather than encoding every source frame.
        guard frameRateGate.shouldAccept(timestamp, framesPerSecond: configuration.h264Configuration.framesPerSecond) else {
            return
        }

        // Align VideoToolbox's expected rate with the camera's real cadence (for example a
        // 25 fps camera feeding a 30 fps selected recording profile).
        cadenceEstimator.add(timestamp: timestamp)
        framesSinceCadenceCheck += 1
        if framesSinceCadenceCheck >= 15 {
            framesSinceCadenceCheck = 0
            if let fps = cadenceEstimator.estimatedFramesPerSecond,
               abs(fps - appliedExpectedFrameRate) >= 0.75,
               videoEncoder.setExpectedFrameRate(fps) {
                appliedExpectedFrameRate = fps
            }
        }

        let prepared: CVPixelBuffer
        if CVPixelBufferGetWidth(pixelBuffer) == configuration.videoWidth,
           CVPixelBufferGetHeight(pixelBuffer) == configuration.videoHeight {
            prepared = pixelBuffer
        } else {
            do {
                prepared = try scaler.scale(pixelBuffer)
            } catch {
                recordError("frame scaling failed: \(error.localizedDescription)")
                return
            }
        }

        // VideoToolbox emits the periodic IDR at the configured keyframe interval; force only
        // the first frame so each fragment starts with a single keyframe.
        let forceKeyFrame = lastKeyFramePTS == nil
        do {
            let frames = try videoEncoder.encode(
                prepared,
                presentationTimestamp: timestamp,
                forceKeyFrame: forceKeyFrame
            )
            for frame in frames {
                appendVideoFrameLocked(frame)
            }
            lastErrorDescription = nil
        } catch {
            recordError("H.264 encoding failed: \(error.localizedDescription)")
        }
    }

    private func appendVideoFrameLocked(_ frame: EncodedH264Frame) {
        guard state == .running else { return }
        if frame.isSyncSample {
            lastKeyFramePTS = frame.presentationTimestamp
        }
        // Append the previously held sample now that its real duration is known. The hub uses
        // the sample timestamps to assemble recordings, so they must follow the camera's actual
        // frame cadence even when it differs from the configured recording frame rate.
        if let pending = pendingVideoFrame {
            let delta = CMTimeSubtract(frame.presentationTimestamp, pending.presentationTimestamp)
            let duration: CMTime
            if delta.isValid, delta.isNumeric, CMTimeCompare(delta, .zero) > 0 {
                lastVideoFrameInterval = delta
                duration = delta
            } else {
                duration = lastVideoFrameInterval ?? configuration.h264Configuration.frameDuration
            }
            appendVideoSampleLocked(pending, duration: duration)
        }

        // Flush the current fragment before starting a new keyframe-aligned one.
        if frame.isSyncSample, fragmentHasVideo, let start = fragmentStartPTS {
            let elapsed = CMTimeGetSeconds(CMTimeSubtract(frame.presentationTimestamp, start))
            if elapsed.isFinite, elapsed >= configuration.fragmentDuration - 0.05 {
                flushFragmentLocked()
            }
        }
        pendingVideoFrame = frame
    }

    private func appendVideoSampleLocked(_ frame: EncodedH264Frame, duration: CMTime) {
        guard state == .running else { return }
        if muxer == nil {
            guard frame.isSyncSample, let parameterSets = frame.parameterSets else { return }
            do {
                muxer = try makeMuxerLocked(parameterSets: parameterSets, origin: frame.presentationTimestamp)
            } catch {
                recordError("could not create fragmented MP4 muxer: \(error.localizedDescription)")
                return
            }
            streamOrigin = frame.presentationTimestamp
            initializationSegment = muxer?.initializationSegment
            audioEncoder?.reset()
            lastAudioPTS = nil
            if let initSegment = initializationSegment {
                for continuation in listeners.values {
                    continuation.yield(.initialization(initSegment))
                }
            }
        }
        guard let muxer else { return }
        let sample = MP4Sample(
            data: frame.data,
            presentationTimeStamp: frame.presentationTimestamp,
            duration: duration,
            isSyncSample: frame.isSyncSample
        )
        do {
            if let emitted = try muxer.appendVideo(sample) {
                emitSegmentLocked(emitted)
            }
            if !fragmentHasVideo {
                fragmentHasVideo = true
                fragmentStartPTS = frame.presentationTimestamp
            }
            lastVideoPTS = frame.presentationTimestamp
            encodedVideoFrameCount += 1
        } catch {
            recordError("fragmented MP4 muxing failed: \(error.localizedDescription)")
        }
    }

    private func makeMuxerLocked(
        parameterSets: H264ParameterSets,
        origin: CMTime
    ) throws -> FragmentedMP4Muxer {
        var tracks: [MP4TrackConfiguration] = [
            .h264(
                parameterSets: parameterSets,
                width: configuration.videoWidth,
                height: configuration.videoHeight,
                sampleEntry: .avc1,
                timescale: 90_000
            ),
        ]
        if configuration.audioEnabled, let audioEncoder {
            let audioConfiguration = AACAudioConfiguration(
                sampleRate: configuration.audioSampleRate,
                channels: configuration.audioChannels,
                averageBitRate: configuration.audioBitRate,
                maxBitRate: configuration.audioBitRate,
                audioSpecificConfig: audioEncoder.audioSpecificConfig
            )
            tracks.append(.aac(audioConfiguration, timescale: configuration.audioSampleRate))
        }
        let mp4Configuration = FragmentedMP4Configuration(
            segmentDuration: 3_600,
            maximumSegmentDuration: 7_200,
            presentationTimescale: 90_000,
            movieTimescale: 1_000,
            includeSegmentTypeBox: false,
            ftypMajorBrand: "iso5",
            ftypMinorVersion: 0,
            ftypCompatibleBrands: ["iso5", "iso6", "mp41", "avc1", "mp4a"],
            creationTime: 0,
            firstSequenceNumber: 1,
            presentationOrigin: origin
        )
        return try FragmentedMP4Muxer(tracks: tracks, configuration: mp4Configuration)
    }

    // MARK: Audio

    private func processAudioLocked(_ chunk: AudioChunk, timestamp: CMTime) {
        guard state == .running,
              !audioPassthroughActive,
              configuration.audioEnabled,
              muxer != nil,
              let audioEncoder,
              let origin = streamOrigin else { return }
        guard timestamp.isValid, timestamp.isNumeric else { return }
        // Audio before the first video keyframe has no place in the first fragment.
        guard CMTimeCompare(timestamp, origin) >= 0 else { return }
        do {
            let frames = try audioEncoder.encode(chunk, timestamp: timestamp)
            for frame in frames {
                appendAudioFrameLocked(frame, origin: origin)
            }
        } catch {
            recordError("AAC encoding failed: \(error.localizedDescription)")
        }
    }

    /// Muxes a raw AAC access unit from the camera when it matches the recording profile.
    private func processEncodedAudioLocked(_ frame: EncodedAudioFrame) {
        guard state == .running,
              configuration.audioEnabled,
              configuration.audioCodec == .aacLC,
              frame.codec == .aac,
              !frame.data.isEmpty,
              frame.sampleRate == configuration.audioSampleRate,
              frame.channels == configuration.audioChannels,
              let muxer,
              let origin = streamOrigin else { return }
        if let supplied = frame.audioSpecificConfig, !supplied.isEmpty,
           let expected = HAPAudioEncoder.aacLCAudioSpecificConfig(
               sampleRate: configuration.audioSampleRate,
               channels: configuration.audioChannels
           ),
           Data(supplied.prefix(expected.count)) != expected {
            return
        }
        let timestamp = frame.timestamp
        guard timestamp.isValid, timestamp.isNumeric else { return }
        guard CMTimeCompare(timestamp, origin) >= 0 else { return }
        if let last = lastAudioPTS, CMTimeCompare(timestamp, last) <= 0 { return }
        if !audioPassthroughActive {
            audioPassthroughActive = true
            if !audioPassthroughLogged {
                audioPassthroughLogged = true
                hksvPipelineLog.notice("HKSV audio pass-through \(self.configuration.audioSampleRate, privacy: .public)Hz \(self.configuration.audioChannels, privacy: .public)ch")
            }
        }
        // AAC-LC access units always carry 1024 samples per channel.
        let duration = CMTime(value: 1024, timescale: CMTimeScale(max(1, configuration.audioSampleRate)))
        let sample = MP4Sample(
            data: frame.data,
            presentationTimeStamp: timestamp,
            duration: duration,
            isSyncSample: true
        )
        do {
            if let emitted = try muxer.appendAudio(sample) {
                emitSegmentLocked(emitted)
            }
            lastAudioPTS = timestamp
            encodedAudioPacketCount += 1
        } catch {
            recordError("AAC muxing failed: \(error.localizedDescription)")
        }
    }

    private func appendAudioFrameLocked(_ frame: HAPAudioFrame, origin: CMTime) {
        guard state == .running, let muxer else { return }
        let sampleRate = configuration.audioSampleRate
        let pts = frame.timestamp ?? .invalid
        guard pts.isValid, pts.isNumeric else { return }
        guard CMTimeCompare(pts, origin) >= 0 else { return }
        if let last = lastAudioPTS, CMTimeCompare(pts, last) <= 0 { return }
        let duration = CMTime(value: Int64(frame.frameCount), timescale: CMTimeScale(max(1, sampleRate)))
        let sample = MP4Sample(
            data: frame.data,
            presentationTimeStamp: pts,
            duration: duration,
            isSyncSample: true
        )
        do {
            if let emitted = try muxer.appendAudio(sample) {
                emitSegmentLocked(emitted)
            }
            lastAudioPTS = pts
            encodedAudioPacketCount += 1
        } catch {
            recordError("AAC muxing failed: \(error.localizedDescription)")
        }
    }

    // MARK: Fragments

    private func flushFragmentLocked() {
        guard let muxer else { return }
        do {
            if let emitted = try muxer.flush() {
                emitSegmentLocked(emitted)
            }
        } catch {
            recordError("fragmented MP4 flush failed: \(error.localizedDescription)")
        }
        fragmentHasVideo = false
        fragmentStartPTS = nil
    }

    private func emitSegmentLocked(_ segment: HKSVMediaSegment) {
        segments.append(segment)
        while segments.count > maxBufferedSegments || segments.reduce(0, { $0 + $1.data.count }) > maxBufferedBytes {
            guard segments.count > 1 else { break }
            segments.removeFirst()
        }
        for continuation in listeners.values {
            continuation.yield(.segment(segment))
        }
    }

    private func flushEncodersLocked() {
        if let frames = try? videoEncoder.flush() {
            for frame in frames {
                appendVideoFrameLocked(frame)
            }
        }
        if let pending = pendingVideoFrame {
            pendingVideoFrame = nil
            appendVideoSampleLocked(
                pending,
                duration: lastVideoFrameInterval ?? configuration.h264Configuration.frameDuration
            )
        }
        if configuration.audioEnabled, let audioEncoder, let frames = try? audioEncoder.flush() {
            for frame in frames {
                appendAudioFrameLocked(frame, origin: streamOrigin ?? .zero)
            }
        }
        flushFragmentLocked()
    }

    // MARK: Recovery

    private func restartLocked(reason: String) {
        ingress.clearPending()
        let oldListeners = Array(listeners.values)
        listeners.removeAll()
        for continuation in oldListeners {
            continuation.yield(.failed(reason))
            continuation.finish()
        }
        do {
            videoEncoder.invalidate()
            videoEncoder = try H264Encoder(configuration: configuration.h264Configuration)
        } catch {
            recordError("could not restart H.264 encoder: \(error.localizedDescription)")
        }
        if let audioConfiguration = configuration.audioEncoderConfiguration {
            audioEncoder = HAPAudioEncoder(configuration: audioConfiguration)
        }
        muxer = nil
        initializationSegment = nil
        segments.removeAll()
        streamOrigin = nil
        lastVideoPTS = nil
        pendingVideoFrame = nil
        lastVideoFrameInterval = nil
        cadenceEstimator.reset()
        appliedExpectedFrameRate = configuration.framesPerSecond
        framesSinceCadenceCheck = 0
        frameRateGate.reset()
        lastAudioPTS = nil
        audioPassthroughActive = false
        fragmentStartPTS = nil
        fragmentHasVideo = false
        lastKeyFramePTS = nil
    }

    private func recordError(_ message: String) {
        lastErrorDescription = message
        // Once per distinct message: these can repeat on every frame.
        guard message != lastLoggedError else { return }
        lastLoggedError = message
        hksvPipelineLog.error("HKSV pipeline error: \(message, privacy: .public)")
    }
}
