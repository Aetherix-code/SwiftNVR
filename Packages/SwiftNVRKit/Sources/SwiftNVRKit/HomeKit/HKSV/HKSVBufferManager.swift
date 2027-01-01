import CoreMedia
import Foundation

/// Buffer-event type used by `HKSVBufferManager`.
public typealias HKSV1799BufferEvent = HKSV1799CameraBufferEvent

/// Rolling fragmented-MP4 buffer plus buffer-event queue for one 17.99 camera.
///
/// The camera's own H.264 or HEVC access units and audio packets are muxed, without
/// transcoding, into keyframe-aligned fragments of about four seconds. The same
/// fragments feed the hub's `ipcamera.recording` stream and the clip uploads. Each
/// carries the NTP time it began (its `prft` box), which is also how the hub's upload
/// commands name them.
public actor HKSVBufferManager: HKSVRecordingSource {
    public static let defaultCapacity: TimeInterval = 60
    public static let maximumEventCount = 256
    /// A fragment is cut at the first keyframe at or after this age.
    static let targetFragmentDuration: TimeInterval = 3.5
    private static let ntpEpochOffset: TimeInterval = 2_208_988_800

    public nonisolated let videoTrack: MP4TrackConfiguration
    public nonisolated let audioTrack: MP4TrackConfiguration?
    public nonisolated let capacity: TimeInterval

    private var muxer: FragmentedMP4Muxer?
    private var pendingVideo: EncodedVideoFrame?
    private var fragmentStartPTS: CMTime?
    private var anchor: (pts: CMTime, unix: TimeInterval)?
    private var lastAudioPTS: CMTime?
    private var audioEnd: CMTime?
    private var lastEncodedAudio = false
    private var fragments: [HKSVMediaSegment] = []
    private var listeners: [UUID: AsyncStream<HKSVRecordingEvent>.Continuation] = [:]
    private let now: @Sendable () -> Date

    private var events: [HKSV1799BufferEvent] = []
    private var nextSequenceNumber: UInt64 = 1
    private var lastSequenceNumber: UInt64 = 0

    public init(
        videoTrack: MP4TrackConfiguration,
        audioTrack: MP4TrackConfiguration? = nil,
        capacity: TimeInterval = HKSVBufferManager.defaultCapacity,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
        self.capacity = max(0, capacity)
        self.now = now
        self.muxer = Self.makeMuxer(videoTrack: videoTrack, audioTrack: audioTrack)
    }

    private static func makeMuxer(videoTrack: MP4TrackConfiguration, audioTrack: MP4TrackConfiguration?) -> FragmentedMP4Muxer? {
        var tracks = [videoTrack]
        if let audioTrack { tracks.append(audioTrack) }
        // Fragments are cut here on keyframes; the muxer's own limits only bound a
        // stream whose keyframes stop coming.
        return try? FragmentedMP4Muxer(tracks: tracks, configuration: FragmentedMP4Configuration(
            segmentDuration: 10,
            maximumSegmentDuration: 14,
            includeSegmentTypeBox: false
        ))
    }

    // MARK: - Ring accessors

    public var initializationSegment: Data? { muxer?.initializationSegment }
    public var bufferedFragments: [HKSVMediaSegment] { fragments }
    public var eventCount: Int { events.count }

    /// Last issued event sequence number, truncated to the `UInt32`
    /// characteristic width (0 before any event).
    public var currentSequenceNumber: UInt32 {
        UInt32(truncatingIfNeeded: lastSequenceNumber)
    }

    // MARK: - Ingestion

    public func appendVideo(_ frame: EncodedVideoFrame) {
        guard frame.timestamp.isValid, frame.timestamp.isNumeric, frame.hasPicture else { return }
        guard let previous = pendingVideo else {
            if frame.isKeyframe {
                pendingVideo = frame
                fragmentStartPTS = frame.timestamp
                if anchor == nil { anchor = (frame.timestamp, now().timeIntervalSince1970) }
            }
            return
        }
        let delta = CMTimeGetSeconds(CMTimeSubtract(frame.timestamp, previous.timestamp))
        if delta < -1 {
            restart()
            appendVideo(frame)
            return
        }
        guard delta > 0 else { return }
        pendingVideo = frame
        emit(try? muxer?.appendVideo(.video(
            nalUnits: previous.nalUnits,
            presentationTimeStamp: previous.timestamp,
            duration: CMTimeSubtract(frame.timestamp, previous.timestamp),
            isSyncSample: previous.isKeyframe
        )))
        if frame.isKeyframe, let start = fragmentStartPTS,
           CMTimeGetSeconds(CMTimeSubtract(frame.timestamp, start)) >= Self.targetFragmentDuration {
            emit(try? muxer?.flush())
            fragmentStartPTS = frame.timestamp
        }
    }

    /// Appends one PCM-path encoder packet.
    public func appendAudio(data: Data, pts: CMTime, duration: CMTime) {
        guard !lastEncodedAudio else { return }
        mux(audio: data, pts: pts, duration: duration)
    }

    /// Appends one pass-through Opus packet or AAC access unit (without ADTS).
    public func appendEncodedAudio(_ frame: EncodedAudioFrame) {
        lastEncodedAudio = true
        let duration: CMTime
        if frame.codec == .opus {
            duration = Self.opusFrameDuration(frame.data) ?? CMTime(value: 960, timescale: 48_000)
        } else {
            duration = CMTime(value: 1024, timescale: CMTimeScale(max(1, frame.sampleRate ?? 48_000)))
        }
        mux(audio: frame.data, pts: frame.timestamp, duration: duration)
    }

    private func mux(audio data: Data, pts: CMTime, duration: CMTime) {
        guard audioTrack != nil, fragmentStartPTS != nil, pts.isValid, pts.isNumeric, !data.isEmpty else { return }
        if let last = lastAudioPTS, CMTimeCompare(pts, last) <= 0 { return }
        lastAudioPTS = pts
        // Camera timestamps jitter around the packets' real length. Keep the track
        // continuous, resynchronising only on a real gap, so fragments meet exactly.
        var pts = pts
        if let audioEnd, abs(CMTimeGetSeconds(pts - audioEnd)) < 0.15 { pts = audioEnd }
        audioEnd = pts + duration
        emit(try? muxer?.appendAudio(MP4Sample(data: data, presentationTimeStamp: pts, duration: duration, isSyncSample: true)))
    }

    private func emit(_ segment: HKSVMediaSegment??) {
        guard var segment = segment ?? nil, segment.containsVideo, let anchor,
              let video = segment.trackFragments.first(where: \.isVideo) else { return }
        var unix = anchor.unix + CMTimeGetSeconds(CMTimeSubtract(video.firstPresentationTimeStamp, anchor.pts))
        // Follow the wall clock if the camera's clock has drifted, but never under a
        // reader: it counts forward from its first fragment.
        let expected = now().timeIntervalSince1970 - CMTimeGetSeconds(segment.presentationEndTime - segment.presentationStartTime)
        if listeners.isEmpty, CMTimeGetSeconds(video.firstPresentationTimeStamp - anchor.pts) > 60, abs(unix - expected) > 2 {
            self.anchor = (video.firstPresentationTimeStamp, expected)
            unix = expected
        }
        segment.wallClock = Self.ntpTimestamp(unix: unix)
        fragments.append(segment)
        while fragments.count > 2,
              CMTimeGetSeconds(segment.presentationEndTime - fragments[0].presentationEndTime) > capacity {
            fragments.removeFirst()
        }
        for listener in listeners.values { listener.yield(.segment(segment)) }
    }

    /// The camera's timeline started over: end every reader and begin a new one.
    private func restart() {
        finishStreams()
        muxer = Self.makeMuxer(videoTrack: videoTrack, audioTrack: audioTrack)
        pendingVideo = nil
        fragmentStartPTS = nil
        anchor = nil
        lastAudioPTS = nil
        audioEnd = nil
        fragments.removeAll()
    }

    public func finishStreams() {
        for listener in listeners.values {
            listener.yield(.failed("recording buffer restarted"))
            listener.finish()
        }
        listeners.removeAll()
    }

    static func ntpTimestamp(unix: TimeInterval) -> UInt64 {
        let seconds = unix + ntpEpochOffset
        let whole = seconds.rounded(.down)
        return UInt64(whole) << 32 | UInt64((seconds - whole) * 4_294_967_296)
    }

    static func unixTime(ntp: UInt64) -> TimeInterval {
        TimeInterval(ntp >> 32) + TimeInterval(ntp & 0xFFFF_FFFF) / 4_294_967_296 - ntpEpochOffset
    }

    // MARK: - Recording streams

    public func attachRecording() -> HKSVRecordingStreamAttachment {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: HKSVRecordingEvent.self, bufferingPolicy: .unbounded)
        listeners[id] = continuation
        return HKSVRecordingStreamAttachment(
            id: id,
            initializationSegment: initializationSegment,
            bufferedSegments: Array(fragments.suffix(2)),
            events: stream
        )
    }

    public func detachStream(id: UUID) {
        listeners.removeValue(forKey: id)?.finish()
    }

    // MARK: - Buffer events

    public func recordMotion(active: Bool) {
        appendEvent(.motion, motion: HKSV1799BufferEventMotion(active: active))
    }

    public func recordSessionStart(sessionID: UInt64) {
        appendEvent(
            .cmafSessionStart,
            sessionStart: HKSV1799BufferEventSessionStart(sessionID: sessionID)
        )
    }

    public func recordSessionStop(sessionID: UInt64) {
        appendEvent(
            .cmafSessionStop,
            sessionStop: HKSV1799BufferEventSessionStop(sessionID: sessionID)
        )
    }

    public func recordCMAFError(sessionID: UInt64, code: UInt8) {
        appendEvent(
            .cmafError,
            error: HKSV1799BufferEventError(sessionID: sessionID, cmafError: .init(rawValue: code))
        )
    }

    /// Events with sequence number greater than `after`, in order, at
    /// most `limit` of them.
    public func query(after: UInt64, limit: UInt64) -> [HKSV1799BufferEvent] {
        var result: [HKSV1799BufferEvent] = []
        for event in events where event.sequenceNumber > after {
            if result.count >= limit { break }
            result.append(event)
        }
        return result
    }

    /// Removes all events with sequence number at or below `through`.
    public func acknowledge(through: UInt64) {
        events.removeAll { $0.sequenceNumber <= through }
    }

    private func appendEvent(
        _ type: HKSV1799BufferEventType,
        sessionStart: HKSV1799BufferEventSessionStart? = nil,
        sessionStop: HKSV1799BufferEventSessionStop? = nil,
        motion: HKSV1799BufferEventMotion? = nil,
        error: HKSV1799BufferEventError? = nil
    ) {
        let sequence = nextSequenceNumber
        nextSequenceNumber &+= 1
        lastSequenceNumber = sequence
        events.append(HKSV1799CameraBufferEvent(
            sequenceNumber: sequence,
            type: type,
            sessionStart: sessionStart,
            sessionStop: sessionStop,
            motion: motion,
            error: error
        ))
        if events.count > Self.maximumEventCount {
            events.removeFirst(events.count - Self.maximumEventCount)
        }
    }

    // MARK: - Helpers

    /// Duration of an Opus packet from its TOC byte (RFC 6716 §3.1), on the
    /// 48 kHz Opus clock. Returns `nil` for an empty packet or a VBR packet
    /// missing its frame-count byte.
    static func opusFrameDuration(_ data: Data) -> CMTime? {
        guard let toc = data.first else { return nil }
        let config = Int(toc >> 3)
        let singleFrameMillis: Double = if config < 12 {
            [10, 20, 40, 60][config % 4]
        } else if config < 16 {
            [10, 20][config % 2]
        } else {
            [2.5, 5, 10, 20][config % 4]
        }
        let frameCount: Int
        switch toc & 0x3 {
        case 0: frameCount = 1
        case 1, 2: frameCount = 2
        default: // The count is in the second byte.
            guard data.count >= 2 else { return nil }
            frameCount = Int(data[data.startIndex + 1] & 0x3F)
        }
        let ticks = Int64((singleFrameMillis * Double(frameCount) * 48).rounded())
        guard ticks > 0 else { return nil }
        return CMTime(value: ticks, timescale: 48_000)
    }
}
