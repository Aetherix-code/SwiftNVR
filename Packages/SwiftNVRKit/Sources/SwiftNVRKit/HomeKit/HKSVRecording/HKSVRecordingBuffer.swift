import CoreMedia
import Foundation

// MARK: - Wall-clock anchor

/// Maps the camera's monotonic presentation timeline (`CMTime`, starting at zero when a stream
/// starts) onto wall-clock `Date`s so buffered HKSV samples can be selected by wall-clock clip
/// windows (Buffer Upload Command NTP timestamps or `Date` ranges).
///
/// The mapping is a pure offset. When a camera pipeline reconnects, its presentation timeline
/// restarts at zero while wall-clock time keeps moving, so the owner installs a new anchor
/// (`HKSVRecordingPipeline.updateWallClockAnchor(_:)` or `start(anchor:)`). Samples already in
/// the recording buffer keep the wall-clock date that was computed with the anchor that was
/// active when they were ingested.
public struct HKSVWallClockAnchor: Sendable, Equatable {
    /// Wall-clock time corresponding to `mediaTime`.
    public let wallClock: Date
    /// Presentation timestamp on the camera timeline that corresponds to `wallClock`.
    public let mediaTime: CMTime

    public init(wallClock: Date, mediaTime: CMTime = .zero) {
        self.wallClock = wallClock
        self.mediaTime = mediaTime
    }

    /// Convenience initializer anchoring `mediaTime` on the camera timeline to `wallClock`.
    public init(wallClock: Date, mediaTimeSeconds: Double, timescale: CMTimeScale = 90_000) {
        self.init(
            wallClock: wallClock,
            mediaTime: CMTime(seconds: mediaTimeSeconds, preferredTimescale: timescale)
        )
    }

    /// Wall-clock date for a presentation timestamp on the camera timeline.
    public func date(forMediaTime mediaTime: CMTime) -> Date {
        let delta = CMTimeGetSeconds(CMTimeSubtract(mediaTime, self.mediaTime))
        return wallClock.addingTimeInterval(delta.isFinite ? delta : 0)
    }

    /// Presentation timestamp on the camera timeline for a wall-clock date.
    public func mediaTime(forWallClock date: Date) -> CMTime {
        let delta = date.timeIntervalSince(wallClock)
        guard delta.isFinite else { return mediaTime }
        return CMTimeAdd(
            mediaTime,
            CMTime(seconds: delta, preferredTimescale: 90_000)
        )
    }
}

// MARK: - Clip windows

/// A wall-clock window to extract from the recording buffer.
public struct HKSVRecordingWindow: Sendable, Equatable {
    public var start: Date
    public var end: Date

    public init(start: Date, end: Date) {
        self.start = start
        self.end = end
    }

    public init(start: Date, duration: TimeInterval) {
        self.start = start
        self.end = start.addingTimeInterval(duration)
    }

    /// Builds a window from 64-bit NTP timestamps (as carried by `HKSVBufferUploadCommand`).
    public init?(ntpStart: UInt64, ntpStop: UInt64) {
        self.start = HKSVFMP4.date(fromNTPTimestamp: ntpStart)
        self.end = HKSVFMP4.date(fromNTPTimestamp: ntpStop)
    }

    public var duration: TimeInterval { end.timeIntervalSince(start) }

    public var isValid: Bool { end > start && duration.isFinite }
}

// MARK: - Buffered samples

/// One encoded HEVC access unit retained by the recording buffer.
///
/// `data` is AVCC/HVCC 4-byte length-prefixed NAL units exactly as emitted by `HEVCEncoder`
/// (keyframes carry in-band VPS/SPS/PPS; the fMP4 muxer strips them for `hvc1`).
public struct HKSVBufferedVideoFrame: Sendable, Equatable {
    public let data: Data
    /// Presentation timestamp on the camera's monotonic timeline.
    public let mediaTime: CMTime
    /// Wall-clock date computed with the anchor active at ingestion.
    public let wallClock: Date
    /// Sample duration.
    public let duration: CMTime
    /// True for random-access (keyframe / IRAP) samples.
    public let isSyncSample: Bool
    /// Parameter sets active when the frame was produced (VPS/SPS/PPS), when known.
    public let parameterSets: HEVCParameterSets?

    public init(
        data: Data,
        mediaTime: CMTime,
        wallClock: Date,
        duration: CMTime,
        isSyncSample: Bool,
        parameterSets: HEVCParameterSets? = nil
    ) {
        self.data = data
        self.mediaTime = mediaTime
        self.wallClock = wallClock
        self.duration = duration
        self.isSyncSample = isSyncSample
        self.parameterSets = parameterSets
    }

    public var byteCount: Int { data.count }

    public var endDate: Date {
        let seconds = CMTimeGetSeconds(duration)
        return wallClock.addingTimeInterval(seconds.isFinite && seconds > 0 ? seconds : 0)
    }
}

/// One encoded Opus packet (20 ms) retained by the recording buffer.
public struct HKSVBufferedAudioPacket: Sendable, Equatable {
    /// Raw Opus packet (TOC byte + frames), no container framing.
    public let data: Data
    /// Presentation timestamp on the camera's monotonic timeline (24 kHz ticks from the encoder).
    public let mediaTime: CMTime
    /// Wall-clock date computed with the anchor active at ingestion.
    public let wallClock: Date
    /// Packet duration (960/48000 s = 20 ms).
    public let duration: CMTime

    public init(data: Data, mediaTime: CMTime, wallClock: Date, duration: CMTime) {
        self.data = data
        self.mediaTime = mediaTime
        self.wallClock = wallClock
        self.duration = duration
    }

    public var byteCount: Int { data.count }

    public var endDate: Date {
        let seconds = CMTimeGetSeconds(duration)
        return wallClock.addingTimeInterval(seconds.isFinite && seconds > 0 ? seconds : 0)
    }
}

/// Samples selected from the buffer for one clip window.
public struct HKSVRecordingSelection: Sendable {
    /// Video frames starting at a sync sample, in presentation order.
    public let videoFrames: [HKSVBufferedVideoFrame]
    /// Audio packets overlapping the window, in presentation order.
    public let audioPackets: [HKSVBufferedAudioPacket]
    /// Earliest wall-clock date of the selected samples (clip origin), if any.
    public let startDate: Date?
    /// Exclusive end date of the selected samples, if any.
    public let endDate: Date?

    public init(
        videoFrames: [HKSVBufferedVideoFrame],
        audioPackets: [HKSVBufferedAudioPacket],
        startDate: Date?,
        endDate: Date?
    ) {
        self.videoFrames = videoFrames
        self.audioPackets = audioPackets
        self.startDate = startDate
        self.endDate = endDate
    }

    public var isEmpty: Bool { videoFrames.isEmpty && audioPackets.isEmpty }
}

// MARK: - Buffer configuration and statistics

/// Bounds for the per-camera HKSV recording ring buffer.
public struct HKSVRecordingBufferConfiguration: Sendable, Equatable {
    /// Maximum age of retained samples relative to the newest buffered sample (default 10 s, so
    /// a clip can request up to ~4 s of prebuffer plus its recording).
    public var retainedDuration: TimeInterval
    /// Hard memory ceiling for encoded sample bytes in the buffer (default 12 MiB).
    public var maximumByteCount: Int
    /// Maximum number of retained video frames (default 900).
    public var maximumVideoFrameCount: Int
    /// Maximum number of retained Opus packets (default 1_800).
    public var maximumAudioPacketCount: Int

    public init(
        retainedDuration: TimeInterval = 10,
        maximumByteCount: Int = 12 * 1024 * 1024,
        maximumVideoFrameCount: Int = 900,
        maximumAudioPacketCount: Int = 1_800
    ) {
        self.retainedDuration = max(0.1, retainedDuration)
        self.maximumByteCount = max(1, maximumByteCount)
        self.maximumVideoFrameCount = max(1, maximumVideoFrameCount)
        self.maximumAudioPacketCount = max(1, maximumAudioPacketCount)
    }
}

/// Snapshot of the recording buffer's contents, used for diagnostics and tests.
public struct HKSVRecordingBufferStatistics: Sendable, Equatable {
    public let videoFrameCount: Int
    public let audioPacketCount: Int
    public let videoByteCount: Int
    public let audioByteCount: Int
    public let totalByteCount: Int
    public let bufferedDuration: TimeInterval
    public let videoBufferedDuration: TimeInterval
    public let audioBufferedDuration: TimeInterval
    public let hasParameterSets: Bool
    public let oldestSampleDate: Date?
    public let newestSampleDate: Date?
    public let droppedVideoFrameCount: Int
    public let droppedAudioPacketCount: Int
}

// MARK: - Buffer

/// Bounded ring buffer of encoded HEVC frames and Opus packets for one camera.
///
/// The buffer is a value type with mutating `append`/`trim` methods; `HKSVRecordingPipeline`
/// owns one inside its actor. Video frames are always trimmed by whole GOPs (a keyframe plus its
/// following delta frames) so the oldest retained frame is always a sync sample and every clip can
/// start on a decodable keyframe. Sample bytes are bounded three ways: age (`retainedDuration`),
/// count (`maximumVideoFrameCount` / `maximumAudioPacketCount`) and a hard memory ceiling
/// (`maximumByteCount`).
public struct HKSVRecordingBuffer: Sendable {
    public let configuration: HKSVRecordingBufferConfiguration
    public private(set) var videoFrames: [HKSVBufferedVideoFrame] = []
    public private(set) var audioPackets: [HKSVBufferedAudioPacket] = []
    /// Active HEVC parameter sets (VPS/SPS/PPS) from the encoder, if any frame was encoded.
    public private(set) var parameterSets: HEVCParameterSets?
    public private(set) var droppedVideoFrameCount = 0
    public private(set) var droppedAudioPacketCount = 0

    private var videoByteCount = 0
    private var audioByteCount = 0

    public init(configuration: HKSVRecordingBufferConfiguration = HKSVRecordingBufferConfiguration()) {
        self.configuration = configuration
    }

    // MARK: Ingestion

    /// Appends an encoded frame and trims the buffer. Frames whose wall-clock date is older than
    /// the newest buffered frame are ignored (out-of-order delivery).
    public mutating func append(video frame: HKSVBufferedVideoFrame) {
        if let last = videoFrames.last, frame.wallClock < last.wallClock {
            droppedVideoFrameCount += 1
            return
        }
        videoFrames.append(frame)
        videoByteCount += frame.byteCount
        if let sets = frame.parameterSets {
            parameterSets = sets
        }
        trim()
    }

    /// Appends an encoded Opus packet and trims the buffer. Packets whose wall-clock date is
    /// older than the newest buffered packet are ignored.
    public mutating func append(audio packet: HKSVBufferedAudioPacket) {
        if let last = audioPackets.last, packet.wallClock < last.wallClock {
            droppedAudioPacketCount += 1
            return
        }
        audioPackets.append(packet)
        audioByteCount += packet.byteCount
        trim()
    }

    /// Stores parameter sets without a frame (for example when they arrive ahead of the first
    /// encoded keyframe).
    public mutating func updateParameterSets(_ sets: HEVCParameterSets?) {
        if let sets { parameterSets = sets }
    }

    /// Removes every buffered sample (parameter sets are kept so the current encoder
    /// configuration remains known for the next clip).
    public mutating func removeAllSamples() {
        videoFrames.removeAll(keepingCapacity: false)
        audioPackets.removeAll(keepingCapacity: false)
        videoByteCount = 0
        audioByteCount = 0
    }

    /// Clears samples, parameter sets and counters.
    public mutating func reset() {
        removeAllSamples()
        parameterSets = nil
        droppedVideoFrameCount = 0
        droppedAudioPacketCount = 0
    }

    // MARK: Bounds

    /// Enforces age, count and byte limits. Called automatically after every append.
    public mutating func trim() {
        guard let newest = newestSampleDate else { return }

        // 1. Age limit relative to the newest buffered sample. The 1 µs slack keeps samples that
        // sit exactly on the cutoff boundary despite floating-point rounding of wall-clock dates.
        let cutoff = newest.addingTimeInterval(-configuration.retainedDuration - 1e-6)
        if let firstKept = videoFrames.firstIndex(where: { $0.wallClock >= cutoff }) {
            if firstKept > 0 {
                dropVideo(prefix: firstKept)
            }
            // The oldest retained frame must be a sync sample (clips can only start there).
            if let firstSync = videoFrames.firstIndex(where: { $0.isSyncSample }) {
                if firstSync > 0 { dropVideo(prefix: firstSync) }
            } else if !videoFrames.isEmpty {
                dropVideo(prefix: videoFrames.count)
            }
        } else if !videoFrames.isEmpty {
            dropVideo(prefix: videoFrames.count)
        }
        while let first = audioPackets.first, first.wallClock < cutoff {
            dropOldestAudio()
        }

        // 2. Count limits. Video is dropped a whole GOP at a time.
        while videoFrames.count > configuration.maximumVideoFrameCount, !videoFrames.isEmpty {
            dropOldestVideoGroup()
        }
        while audioPackets.count > configuration.maximumAudioPacketCount, !audioPackets.isEmpty {
            dropOldestAudio()
        }

        // 3. Hard memory ceiling: drop whichever track holds the oldest data first.
        while totalByteCount > configuration.maximumByteCount {
            let oldestVideo = videoFrames.first?.wallClock ?? .distantFuture
            let oldestAudio = audioPackets.first?.wallClock ?? .distantFuture
            if videoFrames.isEmpty, audioPackets.isEmpty {
                break
            }
            if oldestAudio < oldestVideo {
                dropOldestAudio()
            } else if !videoFrames.isEmpty {
                dropOldestVideoGroup()
            } else {
                dropOldestAudio()
            }
        }
    }

    // MARK: Statistics

    public var totalByteCount: Int { videoByteCount + audioByteCount }

    public var bufferedDuration: TimeInterval {
        guard let start = oldestSampleDate, let end = newestSampleEndDate else { return 0 }
        return max(0, end.timeIntervalSince(start))
    }

    public var videoBufferedDuration: TimeInterval {
        guard let first = videoFrames.first, let last = videoFrames.last else { return 0 }
        return max(0, last.endDate.timeIntervalSince(first.wallClock))
    }

    public var audioBufferedDuration: TimeInterval {
        guard let first = audioPackets.first, let last = audioPackets.last else { return 0 }
        return max(0, last.endDate.timeIntervalSince(first.wallClock))
    }

    public var oldestSampleDate: Date? {
        [videoFrames.first?.wallClock, audioPackets.first?.wallClock].compactMap { $0 }.min()
    }

    public var newestSampleDate: Date? {
        [videoFrames.last?.wallClock, audioPackets.last?.wallClock].compactMap { $0 }.max()
    }

    public var newestSampleEndDate: Date? {
        [videoFrames.last?.endDate, audioPackets.last?.endDate].compactMap { $0 }.max()
    }

    public var statistics: HKSVRecordingBufferStatistics {
        HKSVRecordingBufferStatistics(
            videoFrameCount: videoFrames.count,
            audioPacketCount: audioPackets.count,
            videoByteCount: videoByteCount,
            audioByteCount: audioByteCount,
            totalByteCount: totalByteCount,
            bufferedDuration: bufferedDuration,
            videoBufferedDuration: videoBufferedDuration,
            audioBufferedDuration: audioBufferedDuration,
            hasParameterSets: parameterSets != nil,
            oldestSampleDate: oldestSampleDate,
            newestSampleDate: newestSampleDate,
            droppedVideoFrameCount: droppedVideoFrameCount,
            droppedAudioPacketCount: droppedAudioPacketCount
        )
    }

    // MARK: Selection

    /// Selects the samples for a wall-clock clip window.
    ///
    /// - Video starts at the latest keyframe at or before `window.start` (or at the first
    ///   keyframe inside the window when the buffer does not reach back far enough) and includes
    ///   every following frame whose presentation time is before `window.end`.
    /// - Audio includes every Opus packet that overlaps `[window.start, window.end)`, including
    ///   the packet straddling the start boundary.
    public func selection(for window: HKSVRecordingWindow) -> HKSVRecordingSelection {
        guard window.isValid else {
            return HKSVRecordingSelection(videoFrames: [], audioPackets: [], startDate: nil, endDate: nil)
        }
        let frames = selectedVideoFrames(for: window)
        let packets = selectedAudioPackets(for: window)
        let start = [frames.first?.wallClock, packets.first?.wallClock].compactMap { $0 }.min()
        let end = [frames.last?.endDate, packets.last?.endDate].compactMap { $0 }.max()
        return HKSVRecordingSelection(
            videoFrames: frames,
            audioPackets: packets,
            startDate: start,
            endDate: end
        )
    }

    /// Video frames for a window: starts at a sync sample at or before `start`.
    public func selectedVideoFrames(for window: HKSVRecordingWindow) -> [HKSVBufferedVideoFrame] {
        guard window.isValid, !videoFrames.isEmpty else { return [] }
        // A window that starts after the newest buffered video sample has ended (or ends at or
        // before the oldest sample has started) has no video: never reuse a stale keyframe from
        // the buffer for a far-future window.
        if let last = videoFrames.last, window.start >= last.endDate.addingTimeInterval(-1e-5) {
            return []
        }
        if let first = videoFrames.first, window.end <= first.wallClock.addingTimeInterval(1e-5) {
            return []
        }

        // Last keyframe at or before the requested start.
        var anchorIndex: Int?
        for index in videoFrames.indices.reversed() where videoFrames[index].wallClock <= window.start {
            if videoFrames[index].isSyncSample {
                anchorIndex = index
                break
            }
        }
        // Fallback: first keyframe inside the window.
        if anchorIndex == nil {
            anchorIndex = videoFrames.firstIndex { $0.isSyncSample && $0.wallClock < window.end }
        }
        guard let anchorIndex else { return [] }

        var result: [HKSVBufferedVideoFrame] = []
        for index in anchorIndex..<videoFrames.count {
            let frame = videoFrames[index]
            if frame.wallClock >= window.end { break }
            result.append(frame)
        }
        return result
    }

    /// Audio packets overlapping a window. A 10 µs tolerance keeps boundary decisions stable
    /// against floating-point rounding of wall-clock dates (packets are 20 ms long).
    public func selectedAudioPackets(for window: HKSVRecordingWindow) -> [HKSVBufferedAudioPacket] {
        guard window.isValid else { return [] }
        let windowStart = window.start.addingTimeInterval(1e-5)
        let windowEnd = window.end.addingTimeInterval(-1e-5)
        return audioPackets.filter { packet in
            packet.wallClock < windowEnd && packet.endDate > windowStart
        }
    }

    // MARK: Private trimming helpers

    private mutating func dropVideo(prefix count: Int) {
        guard count > 0 else { return }
        let clamped = min(count, videoFrames.count)
        for frame in videoFrames.prefix(clamped) {
            videoByteCount -= frame.byteCount
        }
        videoFrames.removeFirst(clamped)
        droppedVideoFrameCount += clamped
        if videoByteCount < 0 { videoByteCount = 0 }
    }

    /// Drops the oldest GOP: the oldest keyframe and every frame up to (not including) the next
    /// keyframe. When only one GOP is buffered the whole GOP is dropped.
    private mutating func dropOldestVideoGroup() {
        guard !videoFrames.isEmpty else { return }
        var dropCount = videoFrames.count
        if let nextSync = videoFrames.dropFirst().firstIndex(where: { $0.isSyncSample }), nextSync > 0 {
            dropCount = nextSync
        }
        dropVideo(prefix: dropCount)
    }

    private mutating func dropOldestAudio() {
        guard !audioPackets.isEmpty else { return }
        let packet = audioPackets.removeFirst()
        audioByteCount -= packet.byteCount
        if audioByteCount < 0 { audioByteCount = 0 }
        droppedAudioPacketCount += 1
    }
}
