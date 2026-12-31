import CoreMedia
import Foundation

/// Buffer-event type used by `HKSVBufferManager`. The parallel 17.99 TLV
/// task defines this as `HKSV1799CameraBufferEvent`; the alias keeps the
/// buffer API named after the task contract without duplicating the TLV
/// payloads.
public typealias HKSV1799BufferEvent = HKSV1799CameraBufferEvent

/// Video codec of a buffered access unit.
///
/// Assumption: `EncodedVideoFrame` does not yet carry a `codec` property
/// (the HEVC-ingest task adds `EncodedVideoFrame.Codec` with a default of
/// `.h264`). Until then `appendVideo(_:)` infers the codec from the NAL
/// unit types (HEVC 19/20/32/33/34 vs H.264 5/7/8, defaulting to H.264)
/// and callers that know the codec should use
/// `appendVideo(_:codec:)`. Both entry points store the same ring entry,
/// so the eventual `codec` property can be threaded through without
/// changing `buildClip`.
public enum HKSVBufferVideoCodec: Sendable, Equatable {
    case h264
    case hevc
}

/// One publishable CMAF clip: the init segment plus the media segments
/// (each `styp` + `moof` + `mdat`) that follow it, in order.
public struct CMAFClip: Sendable, Equatable {
    public let initSegment: Data
    public let mediaSegments: [Data]

    public init(initSegment: Data, mediaSegments: [Data]) {
        self.initSegment = initSegment
        self.mediaSegments = mediaSegments
    }
}

/// Upload callback injected into `HKSVBufferManager`. The buffer actor
/// itself never performs I/O: appends only mutate the ring and event
/// queue, and publishing happens only when the caller invokes
/// `publishClip(sessionID:start:end:)`, which builds a clip and hands it
/// to this closure. The closure is expected to call
/// `CMAFIngestClient.publish(sessionID:initSegment:segments:)`.
public typealias HKSVBufferPublishHandler = @Sendable (UInt64, CMAFClip) async throws -> Void

/// Encoded pre-buffer plus buffer-event queue for one 17.99 camera.
///
/// Video arrives as already-encoded access units (H.264 or HEVC) and
/// audio as raw Opus packets or AAC access units, in the same monotonic
/// presentation timeline used by `CameraPipeline` (`EncodedVideoFrame`
/// timestamps, 90 kHz video clock; audio timestamps on their own clock
/// but comparable via `CMTimeGetSeconds`). The ring retains
/// `capacity` seconds (12 by default), dropping the oldest samples on
/// overflow; parameter-set NAL units from the newest access unit that
/// carried them are cached separately so they stay available even after
/// that access unit scrolls out. Track configurations (which embed the
/// codec parameter sets in the init segment) are fixed at init and used
/// for every clip built from the ring.
///
/// Event queue: at most 256 events, sequence numbers start at 1 and
/// increase monotonically (never reused after acknowledgement or
/// overflow). `currentSequenceNumber` truncates the last issued sequence
/// to `UInt32`, matching the plain-uint32 characteristic.
public actor HKSVBufferManager {
    public static let defaultCapacity: TimeInterval = 12
    public static let maximumEventCount = 256

    public nonisolated let videoTrack: MP4TrackConfiguration
    public nonisolated let audioTrack: MP4TrackConfiguration?
    public nonisolated let capacity: TimeInterval

    private let publishHandler: HKSVBufferPublishHandler?

    private struct VideoEntry {
        let nalUnits: [Data]
        let pts: CMTime
        let isKeyframe: Bool
        let codec: HKSVBufferVideoCodec
    }

    private struct AudioEntry {
        let data: Data
        let pts: CMTime
        let duration: CMTime
    }

    /// One raw encoded audio packet from the pipeline's encoded-audio tap (Opus RTP
    /// payload or AAC access unit without ADTS), on the same timeline as video.
    /// `duration` is only known when it can be derived from the packet itself (Opus
    /// TOC); AAC durations are inferred from neighbouring samples at clip-build time.
    private struct EncodedAudioEntry {
        let data: Data
        let pts: CMTime
        let codec: EncodedAudioFrame.Codec
        let sampleRate: Int?
        let duration: CMTime?
    }

    private var video: [VideoEntry] = []
    private var audio: [AudioEntry] = []
    private var encodedAudio: [EncodedAudioEntry] = []
    private var lastVideoPTS: CMTime?
    private var lastAudioPTS: CMTime?
    private var lastEncodedAudioPTS: CMTime?
    private var _latestParameterSets: [Data] = []

    private var events: [HKSV1799BufferEvent] = []
    private var nextSequenceNumber: UInt64 = 1
    private var lastSequenceNumber: UInt64 = 0

    public init(
        videoTrack: MP4TrackConfiguration,
        audioTrack: MP4TrackConfiguration? = nil,
        capacity: TimeInterval = HKSVBufferManager.defaultCapacity,
        publish: HKSVBufferPublishHandler? = nil
    ) {
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
        self.capacity = max(0, capacity)
        self.publishHandler = publish
    }

    // MARK: - Ring accessors

    public var videoSampleCount: Int { video.count }
    /// Samples appended through the PCM path (`appendAudio`, re-encoded Opus).
    public var audioSampleCount: Int { audio.count }
    /// Samples appended through the encoded pass-through path (`appendEncodedAudio`).
    public var encodedAudioSampleCount: Int { encodedAudio.count }
    public var hasEncodedAudio: Bool { !encodedAudio.isEmpty }
    public var retainedParameterSets: [Data] { _latestParameterSets }
    public var eventCount: Int { events.count }

    public var oldestPresentationTime: CMTime? {
        let candidates = [video.first?.pts, audio.first?.pts, encodedAudio.first?.pts].compactMap { $0 }
        return candidates.min { CMTimeCompare($0, $1) < 0 }
    }

    public var latestPresentationTime: CMTime? {
        let candidates = [video.last?.pts, audio.last?.pts, encodedAudio.last?.pts].compactMap { $0 }
        return candidates.max { CMTimeCompare($0, $1) < 0 }
    }

    /// Last issued event sequence number, truncated to the `UInt32`
    /// characteristic width (0 before any event).
    public var currentSequenceNumber: UInt32 {
        UInt32(truncatingIfNeeded: lastSequenceNumber)
    }

    // MARK: - Ingestion

    /// Appends an encoded video access unit, inferring the codec from
    /// its NAL unit types. Non-monotonic timestamps are dropped, so the
    /// ring stays safe to feed to the muxer.
    public func appendVideo(_ frame: EncodedVideoFrame) {
        appendVideo(frame, codec: Self.inferCodec(from: frame.nalUnits))
    }

    /// Appends an encoded video access unit with an explicit codec.
    /// Prefer this when the caller knows the stream codec; it is the
    /// seam that will forward `EncodedVideoFrame.codec` once that
    /// property lands.
    public func appendVideo(_ frame: EncodedVideoFrame, codec: HKSVBufferVideoCodec) {
        guard frame.timestamp.isValid, frame.timestamp.isNumeric, !frame.nalUnits.isEmpty else { return }
        if let last = lastVideoPTS, CMTimeCompare(frame.timestamp, last) <= 0 { return }
        lastVideoPTS = frame.timestamp
        if Self.containsParameterSets(frame.nalUnits, codec: codec) {
            _latestParameterSets = frame.nalUnits.filter { Self.isParameterSet($0, codec: codec) }
        }
        video.append(VideoEntry(
            nalUnits: frame.nalUnits,
            pts: frame.timestamp,
            isKeyframe: frame.isKeyframe,
            codec: codec
        ))
        prune()
    }

    /// Appends one raw audio packet (Opus) or AAC access unit.
    public func appendAudio(data: Data, pts: CMTime, duration: CMTime) {
        guard pts.isValid, pts.isNumeric, duration.isValid, duration.isNumeric,
              CMTimeCompare(duration, .zero) > 0, !data.isEmpty else { return }
        if let last = lastAudioPTS, CMTimeCompare(pts, last) <= 0 { return }
        lastAudioPTS = pts
        audio.append(AudioEntry(data: data, pts: pts, duration: duration))
        prune()
    }

    /// Appends one raw encoded audio packet from the pipeline's encoded-audio tap
    /// (Opus RTP payload as-is, or AAC access unit without ADTS) on the same
    /// presentation timeline as video. Non-monotonic timestamps are dropped, as
    /// with `appendAudio`. Opus durations are derived from the packet's TOC byte;
    /// AAC durations are inferred from neighbouring encoded samples when a clip is
    /// built (1024 samples at the frame's sample rate when isolated).
    ///
    /// Encoded samples are kept separately from the PCM path (`appendAudio`). At
    /// clip-build time the encoded ring wins for the whole clip interval (see
    /// `buildClip`); PCM samples in the same interval are ignored.
    public func appendEncodedAudio(_ frame: EncodedAudioFrame) {
        guard frame.timestamp.isValid, frame.timestamp.isNumeric, !frame.data.isEmpty else { return }
        if let last = lastEncodedAudioPTS, CMTimeCompare(frame.timestamp, last) <= 0 { return }
        lastEncodedAudioPTS = frame.timestamp
        encodedAudio.append(EncodedAudioEntry(
            data: frame.data,
            pts: frame.timestamp,
            codec: frame.codec,
            sampleRate: frame.sampleRate,
            duration: frame.codec == .opus ? Self.opusFrameDuration(frame.data) : nil
        ))
        prune()
    }

    /// Drops samples older than `capacity` seconds behind the newest
    /// sample. Parameter sets survive pruning via `_latestParameterSets`.
    private func prune() {
        guard capacity.isFinite, capacity > 0 else { return }
        var latestSeconds = 0.0
        for pts in [video.last?.pts, audio.last?.pts, encodedAudio.last?.pts].compactMap({ $0 }) where pts.isValid {
            let seconds = CMTimeGetSeconds(pts)
            if seconds.isFinite, seconds > latestSeconds { latestSeconds = seconds }
        }
        let cutoff = latestSeconds - capacity
        if !video.isEmpty, let first = video.first, CMTimeGetSeconds(first.pts) < cutoff - 1e-9 {
            video.removeAll { CMTimeGetSeconds($0.pts) < cutoff - 1e-9 }
        }
        if !audio.isEmpty, let first = audio.first, CMTimeGetSeconds(first.pts) < cutoff - 1e-9 {
            audio.removeAll { CMTimeGetSeconds($0.pts) < cutoff - 1e-9 }
        }
        if !encodedAudio.isEmpty, let first = encodedAudio.first, CMTimeGetSeconds(first.pts) < cutoff - 1e-9 {
            encodedAudio.removeAll { CMTimeGetSeconds($0.pts) < cutoff - 1e-9 }
        }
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

    public func recordCMAFError(sessionID: UInt64, error: CMAFIngestError) {
        recordCMAFError(sessionID: sessionID, code: error.code)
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

    // MARK: - Clip building

    /// Builds a CMAF clip from the ring using a fresh `CMAFChunkBuilder`
    /// with the track configs fixed at init. The clip starts at the last
    /// keyframe at or before `start` (or the first keyframe at or after
    /// `start` when there is none), and ends at `end` or at the newest
    /// buffered sample. With `start == nil` the oldest buffered keyframe
    /// is used. Audio is included from the clip start onward. Returns
    /// only the init segment when no keyframe is available.
    ///
    /// Audio preference is whole-clip: if the interval contains encoded
    /// pass-through samples whose codec matches the buffer's audio track,
    /// only encoded audio is muxed for the entire clip and PCM-path
    /// samples in the interval are ignored. Otherwise (no encoded samples,
    /// or none matching the audio track) the PCM-path audio is muxed as
    /// before. This avoids interleaving two representations of the same
    /// audio in one clip.
    public func buildClip(start: CMTime? = nil, end: CMTime? = nil) -> CMAFClip {
        guard let builder = try? CMAFChunkBuilder(videoTrack: videoTrack, audioTrack: audioTrack),
              let initSegment = builder.initSegment else {
            return CMAFClip(initSegment: Data(), mediaSegments: [])
        }
        guard let clipStart = clipStart(for: start) else {
            return CMAFClip(initSegment: initSegment, mediaSegments: [])
        }
        guard end == nil || CMTimeCompare(end!, clipStart) > 0 else {
            return CMAFClip(initSegment: initSegment, mediaSegments: [])
        }
        let selectedVideo = video.filter {
            CMTimeCompare($0.pts, clipStart) >= 0 && (end == nil || CMTimeCompare($0.pts, end!) < 0)
        }
        let selectedEncoded = encodedAudio.filter {
            CMTimeCompare($0.pts, clipStart) >= 0 && (end == nil || CMTimeCompare($0.pts, end!) < 0)
                && audioTrackCodec == $0.codec
        }
        let selectedAudio: [AudioEntry]
        if !selectedEncoded.isEmpty {
            // Whole-clip encoded preference: durations are inferred from the
            // neighbouring encoded samples (TOC-derived Opus durations are
            // kept; AAC falls back to 1024 samples at its sample rate).
            selectedAudio = selectedEncoded.enumerated().map { index, entry in
                let nextPTS = index + 1 < selectedEncoded.count ? selectedEncoded[index + 1].pts : nil
                let previousPTS = index > 0 ? selectedEncoded[index - 1].pts : nil
                return AudioEntry(
                    data: entry.data,
                    pts: entry.pts,
                    duration: Self.encodedDuration(for: entry, nextPTS: nextPTS, previousPTS: previousPTS, audioTrack: audioTrack)
                )
            }
        } else {
            selectedAudio = audio.filter {
                CMTimeCompare($0.pts, clipStart) >= 0 && (end == nil || CMTimeCompare($0.pts, end!) < 0)
            }
        }
        var mediaSegments: [Data] = []

        var videoIndex = 0
        var audioIndex = 0
        while videoIndex < selectedVideo.count || audioIndex < selectedAudio.count {
            let takeVideo: Bool
            if audioIndex >= selectedAudio.count {
                takeVideo = true
            } else if videoIndex >= selectedVideo.count {
                takeVideo = false
            } else {
                // Video first on ties so a segment starts with its keyframe.
                takeVideo = CMTimeCompare(selectedVideo[videoIndex].pts, selectedAudio[audioIndex].pts) <= 0
            }
            if takeVideo {
                let entry = selectedVideo[videoIndex]
                let duration: CMTime
                if videoIndex + 1 < selectedVideo.count {
                    duration = CMTimeSubtract(selectedVideo[videoIndex + 1].pts, entry.pts)
                } else if videoIndex > 0 {
                    duration = CMTimeSubtract(entry.pts, selectedVideo[videoIndex - 1].pts)
                } else {
                    duration = CMTime(value: 1, timescale: 30)
                }
                if duration.isValid, duration.isNumeric, CMTimeCompare(duration, .zero) > 0 {
                    mediaSegments.append(contentsOf: builder.appendVideo(
                        nalUnits: entry.nalUnits,
                        pts: entry.pts,
                        duration: duration,
                        isKeyframe: entry.isKeyframe
                    ))
                }
                videoIndex += 1
            } else {
                let entry = selectedAudio[audioIndex]
                mediaSegments.append(contentsOf: builder.appendAudio(
                    data: entry.data,
                    pts: entry.pts,
                    duration: entry.duration
                ))
                audioIndex += 1
            }
        }
        mediaSegments.append(contentsOf: builder.finish())
        return CMAFClip(initSegment: initSegment, mediaSegments: mediaSegments)
    }

    /// Builds a clip and hands it to the injected publish closure. No
    /// I/O happens without this explicit call.
    public func publishClip(sessionID: UInt64, start: CMTime? = nil, end: CMTime? = nil) async throws -> CMAFClip {
        let clip = buildClip(start: start, end: end)
        if let publishHandler {
            try await publishHandler(sessionID, clip)
        }
        return clip
    }

    /// Codec of the buffer's audio track, or `nil` for video-only buffers.
    private var audioTrackCodec: EncodedAudioFrame.Codec? {
        guard case .audio(let codec, _) = audioTrack else { return nil }
        switch codec {
        case .opus: return .opus
        case .aac: return .aac
        }
    }

    /// Duration for an encoded sample: its TOC-derived duration when present,
    /// otherwise the gap to the next (or previous) encoded sample in the
    /// clip, otherwise a codec default (20 ms Opus; 1024 samples for AAC).
    private static func encodedDuration(
        for entry: EncodedAudioEntry,
        nextPTS: CMTime?,
        previousPTS: CMTime?,
        audioTrack: MP4TrackConfiguration?
    ) -> CMTime {
        if let duration = entry.duration, duration.isValid, duration.isNumeric, CMTimeCompare(duration, .zero) > 0 {
            return duration
        }
        if let nextPTS {
            let gap = CMTimeSubtract(nextPTS, entry.pts)
            if gap.isValid, gap.isNumeric, CMTimeCompare(gap, .zero) > 0 { return gap }
        }
        if let previousPTS {
            let gap = CMTimeSubtract(entry.pts, previousPTS)
            if gap.isValid, gap.isNumeric, CMTimeCompare(gap, .zero) > 0 { return gap }
        }
        switch entry.codec {
        case .opus:
            return CMTime(value: 960, timescale: 48_000)
        case .aac:
            let rate = entry.sampleRate
                ?? (audioTrack.flatMap { track -> Int? in
                    if case .audio(let codec, let timescale) = track, case .aac = codec { return timescale }
                    return nil
                })
                ?? 48_000
            return CMTime(value: 1024, timescale: CMTimeScale(max(1, rate)))
        }
    }

    /// Duration of an Opus packet from its TOC byte (RFC 6716 §3.1), on the
    /// 48 kHz Opus clock. Returns `nil` for an empty packet or a VBR packet
    /// missing its frame-count byte.
    static func opusFrameDuration(_ data: Data) -> CMTime? {
        guard let toc = data.first else { return nil }
        let singleFrameMillis: Double = [2.5, 5, 10, 20][Int(toc & 0x3)]
        let frameCount: Int
        switch (toc >> 2) & 0x3 {
        case 0: frameCount = 1
        case 1: frameCount = 2
        case 2: frameCount = 4
        default: // VBR: frame count is in the second byte.
            guard data.count >= 2 else { return nil }
            frameCount = Int(data[1] & 0x3F) + 1
        }
        let ticks = Int64((singleFrameMillis * Double(frameCount) * 48).rounded())
        guard ticks > 0 else { return nil }
        return CMTime(value: ticks, timescale: 48_000)
    }

    private func clipStart(for start: CMTime?) -> CMTime? {
        let keyframes = video.filter(\.isKeyframe)
        guard !keyframes.isEmpty else { return nil }
        guard let start, start.isValid, start.isNumeric else {
            return keyframes.first?.pts
        }
        if let lastAtOrBefore = keyframes.last(where: { CMTimeCompare($0.pts, start) <= 0 }) {
            return lastAtOrBefore.pts
        }
        return keyframes.first(where: { CMTimeCompare($0.pts, start) >= 0 })?.pts
    }

    // MARK: - NAL helpers

    static func inferCodec(from nalUnits: [Data]) -> HKSVBufferVideoCodec {
        // Slice types are unambiguous (HEVC 19/20 vs H.264 5); check them
        // first, because parameter-set first bytes collide under the two
        // header framings (e.g. H.264 slice 0x41 reads as HEVC type 32).
        for nal in nalUnits {
            guard let first = nal.first else { continue }
            let hevcType = Int((first >> 1) & 0x3F)
            if hevcType == 19 || hevcType == 20 { return .hevc }
            if Int(first & 0x1F) == 5 { return .h264 }
        }
        for nal in nalUnits {
            guard let first = nal.first else { continue }
            if Int(first & 0x1F) == 7 || Int(first & 0x1F) == 8 { return .h264 }
        }
        // Parameter-set-only access units: only a full VPS+SPS+PPS set
        // (first bytes 0x40/0x42/0x44) is treated as HEVC.
        let firstBytes = Set(nalUnits.compactMap(\.first))
        if firstBytes.contains(0x40), firstBytes.contains(0x42), firstBytes.contains(0x44) {
            return .hevc
        }
        return .h264
    }

    static func isParameterSet(_ nal: Data, codec: HKSVBufferVideoCodec) -> Bool {
        guard let first = nal.first else { return false }
        switch codec {
        case .hevc:
            let type = Int((first >> 1) & 0x3F)
            return type == 32 || type == 33 || type == 34
        case .h264:
            let type = Int(first & 0x1F)
            return type == 7 || type == 8
        }
    }

    static func containsParameterSets(_ nalUnits: [Data], codec: HKSVBufferVideoCodec) -> Bool {
        nalUnits.contains { isParameterSet($0, codec: codec) }
    }
}
