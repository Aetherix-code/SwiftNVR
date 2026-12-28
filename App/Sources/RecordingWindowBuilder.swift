import AVFoundation
import Foundation
import SwiftNVRKit

/// A trimmed piece of one recording that falls inside a requested wall-clock window.
struct RecordingWindowPiece: Sendable {
    let clip: CameraRecording
    /// Offset into the clip's media timeline where the piece starts.
    let offset: TimeInterval
    /// Trimmed length of the piece in seconds.
    let duration: TimeInterval
    let wallStart: Date
    let wallEnd: Date
    let hasAudio: Bool
}

/// The result of intersecting a set of clips with a wall-clock window before any media is
/// inserted into a composition. Overlapping clips are folded so every moment is covered once.
struct RecordingWindowPlan: Sendable {
    let pieces: [RecordingWindowPiece]

    static let empty = RecordingWindowPlan(pieces: [])

    var duration: TimeInterval {
        pieces.reduce(0) { $0 + $1.duration }
    }

    var clipCount: Int { pieces.count }

    /// Gaps between consecutive included clips (uncovered time before the first or after the
    /// last clip is not counted as a gap).
    var gapCount: Int {
        guard pieces.count > 1 else { return 0 }
        var gaps = 0
        for (previous, next) in zip(pieces, pieces.dropFirst())
        where next.wallStart.timeIntervalSince(previous.wallEnd) > 0.5 {
            gaps += 1
        }
        return gaps
    }
}

/// Maps one inserted composition segment back to its wall-clock position.
struct RecordingWindowSegment: Sendable {
    let clipID: String
    let wallStart: Date
    let wallEnd: Date
    let compStart: TimeInterval
    let compEnd: TimeInterval
}

/// A stitched composition covering a window plus the wall-clock mapping of each segment.
struct RecordingWindowComposition: @unchecked Sendable {
    let composition: AVMutableComposition
    let segments: [RecordingWindowSegment]
    let duration: TimeInterval
}

/// Shared builder for "all recordings of a camera clipped to [start, end]" compositions.
/// Continuous-recording export, event clip export and viewer playback all trim boundary clips
/// against the actual AVAsset media duration through this type.
enum RecordingWindowBuilder {
    private static let minimumDuration: TimeInterval = 0.05
    private static let timescale: CMTimeScale = 600
    /// Clips whose metadata duration ends this long before the window are not even probed.
    private static let probeSlack: TimeInterval = 60

    /// Intersects clips with `[start, end]`, trimming boundary clips to the actual media
    /// duration and skipping gaps and overlaps. Unreadable clips and clips without a video
    /// track are ignored; audio is included whenever the clip has an audio track.
    static func plan(clips: [CameraRecording], start: Date, end: Date) async -> RecordingWindowPlan {
        guard end > start else { return .empty }
        let candidates = clips
            .filter { clip in
                clip.startedAt.addingTimeInterval(max(clip.duration, 0) + probeSlack) > start
                    && clip.startedAt < end
            }
            .sorted { $0.startedAt < $1.startedAt }
        var pieces: [RecordingWindowPiece] = []
        var lastWallEnd = start

        for clip in candidates {
            if Task.isCancelled { return .empty }
            let asset = AVURLAsset(url: clip.url)
            // Use the video track's own duration, not the asset's: the container duration
            // can be inflated by an audio track whose timestamps are offset from the video
            // clock, which would let the plan insert ranges past the end of the picture.
            guard let videoTrack = try? await asset.loadTracks(withMediaType: .video).first else { continue }
            let mediaDuration = videoTrack.timeRange.duration.seconds
            guard mediaDuration.isFinite, mediaDuration > minimumDuration else { continue }

            let clipStart = clip.startedAt
            let clipEnd = clipStart.addingTimeInterval(mediaDuration)
            var segmentStart = max(clipStart, start)
            if segmentStart < lastWallEnd { segmentStart = lastWallEnd }
            let segmentEnd = min(clipEnd, end)
            guard segmentEnd > segmentStart else { continue }

            let offset = segmentStart.timeIntervalSince(clipStart)
            let length = min(segmentEnd.timeIntervalSince(segmentStart), mediaDuration - offset)
            guard offset >= 0, length > minimumDuration else { continue }

            let hasAudio = (try? await asset.loadTracks(withMediaType: .audio).first) != nil
            pieces.append(RecordingWindowPiece(
                clip: clip,
                offset: offset,
                duration: length,
                wallStart: segmentStart,
                wallEnd: segmentStart.addingTimeInterval(length),
                hasAudio: hasAudio
            ))
            lastWallEnd = segmentStart.addingTimeInterval(length)
        }
        return RecordingWindowPlan(pieces: pieces)
    }

    /// Builds a composition by concatenating the planned pieces in wall-clock order, skipping
    /// gaps. Video and audio are inserted in sync. Once any piece has audio, the audio track is
    /// padded with generated silence over gaps and audio-less pieces so it stays aligned with
    /// the picture — AVAssetExportSession otherwise carries the previous audio into empty ranges.
    static func build(plan: RecordingWindowPlan) async -> RecordingWindowComposition? {
        guard !plan.pieces.isEmpty else { return nil }
        let composition = AVMutableComposition()
        guard let videoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else { return nil }

        var audioTrack: AVMutableCompositionTrack?
        var audioCursor = CMTime.zero
        var silence: SilenceTrack?
        var segments: [RecordingWindowSegment] = []
        var cursor = CMTime.zero

        for piece in plan.pieces {
            if Task.isCancelled { return nil }
            let asset = AVURLAsset(url: piece.clip.url)
            guard let sourceVideo = try? await asset.loadTracks(withMediaType: .video).first else { continue }
            let range = CMTimeRange(
                start: CMTime(seconds: piece.offset, preferredTimescale: timescale),
                duration: CMTime(seconds: piece.duration, preferredTimescale: timescale)
            )
            let insertAt = cursor
            do {
                try videoTrack.insertTimeRange(range, of: sourceVideo, at: insertAt)
            } catch {
                continue
            }

            if piece.hasAudio, let sourceAudio = try? await asset.loadTracks(withMediaType: .audio).first {
                if audioTrack == nil {
                    audioTrack = composition.addMutableTrack(
                        withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                }
                if let audioTrack {
                    if silence == nil {
                        silence = await makeSilenceTrack(matching: sourceAudio)
                    }
                    audioCursor = await fillSilence(
                        from: audioCursor,
                        to: insertAt,
                        in: audioTrack,
                        silence: silence
                    )
                    do {
                        try audioTrack.insertTimeRange(range, of: sourceAudio, at: insertAt)
                        audioCursor = CMTimeAdd(insertAt, range.duration)
                    } catch {
                        // Leave this piece silent; the next fillSilence call catches up.
                    }
                }
            }

            let compStart = insertAt.seconds
            let compEnd = compStart + range.duration.seconds
            segments.append(RecordingWindowSegment(
                clipID: piece.clip.id,
                wallStart: piece.wallStart,
                wallEnd: piece.wallEnd,
                compStart: compStart,
                compEnd: compEnd
            ))
            cursor = CMTimeAdd(insertAt, range.duration)
        }

        guard !segments.isEmpty, cursor.seconds > minimumDuration else { return nil }
        if let audioTrack, audioCursor < cursor {
            _ = await fillSilence(from: audioCursor, to: cursor, in: audioTrack, silence: silence)
        }
        return RecordingWindowComposition(composition: composition, segments: segments, duration: cursor.seconds)
    }

    /// Plans and builds in one step.
    static func build(clips: [CameraRecording], start: Date, end: Date) async -> RecordingWindowComposition? {
        let plan = await plan(clips: clips, start: start, end: end)
        guard !Task.isCancelled else { return nil }
        return await build(plan: plan)
    }

    // MARK: - Silence padding

    private struct SilenceTrack {
        /// Kept alive for as long as the silence track is inserted from; an AVAssetTrack does
        /// not retain its asset, and inserts from a deallocated asset fail.
        let asset: AVURLAsset
        let track: AVAssetTrack
        let chunkDuration: CMTime
    }

    /// Silence clip matching the first audio clip's sample rate and channel count.
    private static func makeSilenceTrack(matching sourceAudio: AVAssetTrack) async -> SilenceTrack? {
        var sampleRate = 48_000.0
        var channels = 1
        if let descriptions = try? await sourceAudio.load(.formatDescriptions),
           let description = descriptions.first,
           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee {
            if asbd.mSampleRate.isFinite, asbd.mSampleRate > 0 {
                sampleRate = asbd.mSampleRate
            }
            if asbd.mChannelsPerFrame > 0 {
                channels = Int(asbd.mChannelsPerFrame)
            }
        }
        guard let url = await RecordingSilenceStore.shared.silenceFileURL(sampleRate: sampleRate, channels: channels) else {
            return nil
        }
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              duration.seconds > 0.5,
              let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        let chunk = min(duration.seconds, 20)
        return SilenceTrack(
            asset: asset,
            track: track,
            chunkDuration: CMTime(seconds: chunk, preferredTimescale: timescale)
        )
    }

    /// Inserts silence from `start` up to `end` into the audio track, returning the new cursor.
    private static func fillSilence(
        from start: CMTime,
        to end: CMTime,
        in track: AVMutableCompositionTrack,
        silence: SilenceTrack?
    ) async -> CMTime {
        guard let silence, CMTimeCompare(end, start) > 0 else { return start }
        var cursor = start
        while CMTimeCompare(cursor, end) < 0 {
            if Task.isCancelled { break }
            let remaining = CMTimeSubtract(end, cursor)
            let chunk = CMTimeMinimum(remaining, silence.chunkDuration)
            let range = CMTimeRange(start: .zero, duration: chunk)
            do {
                try track.insertTimeRange(range, of: silence.track, at: cursor)
            } catch {
                break
            }
            cursor = CMTimeAdd(cursor, chunk)
        }
        return cursor
    }
}

/// Lazily generates and caches a short AAC file of digital silence in the requested format so
/// compositions can pad gaps between audio clips without reusing the previous clip's audio.
private actor RecordingSilenceStore {
    static let shared = RecordingSilenceStore()

    func silenceFileURL(sampleRate: Double, channels: Int) -> URL? {
        let rate = sampleRate.isFinite && sampleRate >= 8_000 && sampleRate <= 96_000 ? sampleRate : 48_000
        let channelCount = max(1, min(channels, 2))
        if let url = existingFile(sampleRate: rate, channels: channelCount) {
            return url
        }
        if let url = generate(sampleRate: rate, channels: channelCount) {
            return url
        }
        // Some rates/channel layouts may not be encodable; fall back to a common AAC layout.
        if rate != 48_000 || channelCount != 1 {
            if let url = existingFile(sampleRate: 48_000, channels: 1) {
                return url
            }
            return generate(sampleRate: 48_000, channels: 1)
        }
        return nil
    }

    private func fileURL(sampleRate: Double, channels: Int) -> URL {
        let label = "SwiftNVR-silence-\(Int(sampleRate.rounded()))-\(channels).m4a"
        return FileManager.default.temporaryDirectory.appendingPathComponent(label)
    }

    private func existingFile(sampleRate: Double, channels: Int) -> URL? {
        let url = fileURL(sampleRate: sampleRate, channels: channels)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.intValue > 1000 else { return nil }
        return url
    }

    private func generate(sampleRate: Double, channels: Int) -> URL? {
        let destination = fileURL(sampleRate: sampleRate, channels: channels)
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftNVR-silence-\(UUID().uuidString).m4a")
        guard Self.writeSilence(to: scratch, sampleRate: sampleRate, channels: channels, seconds: 20) else {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: scratch, to: destination)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: scratch)
            return nil
        }
    }

    private static func writeSilence(to url: URL, sampleRate: Double, channels: Int, seconds: Double) -> Bool {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels == 1 && sampleRate <= 16_000 ? 32_000 : 64_000,
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                channels: AVAudioChannelCount(channels),
                interleaved: false
            ), let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: AVAudioFrameCount(sampleRate * seconds)
            ) else { return false }
            buffer.frameLength = buffer.frameCapacity
            if let data = buffer.floatChannelData {
                for channel in 0..<Int(format.channelCount) {
                    memset(data[channel], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
                }
            }
            try file.write(from: buffer)
            return true
        } catch {
            return false
        }
    }
}
