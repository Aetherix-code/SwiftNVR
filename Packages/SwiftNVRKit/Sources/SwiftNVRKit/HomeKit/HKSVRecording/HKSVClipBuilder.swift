import CoreMedia
import Foundation

// MARK: - Errors

public enum HKSVClipError: Error, LocalizedError, Sendable, Equatable {
    case invalidWindow
    case noVideoSamples
    case emptyClip
    case missingParameterSets
    case invalidConfiguration(String)
    case muxingFailed(String)
    case playlistFailed(String)
    case validationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidWindow:
            "The clip window is empty or has an end before its start."
        case .noVideoSamples:
            "The clip window contains no decodable HEVC video samples (no keyframe)."
        case .emptyClip:
            "No buffered samples fall inside the requested clip window."
        case .missingParameterSets:
            "No HEVC parameter sets (VPS/SPS/PPS) are available for the clip."
        case .invalidConfiguration(let message):
            "Invalid HKSV clip configuration: \(message)."
        case .muxingFailed(let message):
            "Fragmented MP4 muxing failed: \(message)."
        case .playlistFailed(let message):
            "Playlist generation failed: \(message)."
        case .validationFailed(let message):
            "AVFoundation could not read the generated clip: \(message)."
        }
    }
}

// MARK: - HEVC codec string (RFC 6381)

/// Builds RFC 6381 `CODECS` strings for HEVC tracks from the encoder's parameter sets, for
/// example `hvc1.1.6.L93.b0` (Main profile, level 3.1).
public enum HKSVHEVCCodecString {
    /// Fallback used when the SPS cannot be parsed.
    public static let fallback = "hvc1.1.6.L93.b0"

    public static func make(from parameterSets: HEVCParameterSets, sampleEntry: String = "hvc1") -> String {
        guard let info = try? HEVCSPSParser.parse(sps: parameterSets.sps) else {
            return fallback
        }
        var profileSpace = ""
        switch info.profileSpace {
        case 1: profileSpace = "A"
        case 2: profileSpace = "B"
        case 3: profileSpace = "C"
        default: profileSpace = ""
        }
        let reversedCompatibility = reverseBits32(info.compatibilityFlags)
        let compatibility = reversedCompatibility == 0
            ? "0"
            : String(reversedCompatibility, radix: 16, uppercase: false)
        let tier = info.tierFlag ? "H" : "L"
        var result = "\(sampleEntry).\(profileSpace)\(info.profileIDC).\(compatibility).\(tier)\(info.levelIDC)"
        if let constraint = constraintBytes(info.constraintIndicatorFlags) {
            result += ".\(constraint)"
        }
        return result
    }

    /// Reverses the 32 general_profile_compatibility_flags bits (RFC 6381 lists them in reverse
    /// bit order, as a hexadecimal number).
    static func reverseBits32(_ value: UInt32) -> UInt32 {
        var source = value
        var result: UInt32 = 0
        for _ in 0..<32 {
            result = (result << 1) | (source & 1)
            source >>= 1
        }
        return result
    }

    /// Formats the 48-bit general_constraint_indicator_flags as dot-prefixed hexadecimal bytes,
    /// omitting trailing zero bytes (`0xB00000000000` → `"b0"`). Returns nil when all bits are zero.
    static func constraintBytes(_ flags: UInt64) -> String? {
        var bytes: [UInt8] = []
        for shift in stride(from: 40, through: 0, by: -8) {
            bytes.append(UInt8((flags >> UInt64(shift)) & 0xFF))
        }
        while let last = bytes.last, last == 0 {
            bytes.removeLast()
        }
        guard !bytes.isEmpty else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Configuration and result

/// Configuration for turning buffered HKSV samples into a `HAPCMAFClip`.
public struct HKSVClipBuildConfiguration: Sendable, Equatable {
    /// Video track directory name (`highest`, `high`, `mid`, `low`). Default `high`.
    public var videoTrackName: String
    /// Audio track directory name. Default `audio1`.
    public var audioTrackName: String
    /// Audio group id declared in the multivariant playlist. Default `aud`.
    public var audioGroupID: String
    /// Audio rendition name in the multivariant playlist.
    public var audioName: String
    /// Audio channel count advertised in the multivariant playlist.
    public var audioChannels: Int
    /// Input sample rate written to the Opus `dOps` box (encoder capture rate, 24 kHz).
    public var audioInputSampleRate: Int
    /// Opus pre-skip written to `dOps`, in 48 kHz samples.
    public var opusPreSkip: UInt16
    /// Stated audio bitrate in bits per second (included in BANDWIDTH sums).
    public var audioBitRate: Int
    /// Target fMP4 segment duration in seconds (default 4).
    public var segmentDuration: TimeInterval
    /// First media segment sequence number (`#EXT-X-MEDIA-SEQUENCE`), default 1001.
    public var mediaSequence: UInt64
    /// Explicit `#EXT-X-TARGETDURATION`; nil derives it from the longest generated segment.
    public var targetDuration: Int?
    /// Seal initialization segments as well as media segments. Default true.
    public var sealInitializationSegments: Bool
    /// Override for the video `CODECS` string; nil derives it from the SPS.
    public var videoCodecs: String?
    /// Validate the generated clip with AVFoundation before returning it. Default true.
    public var validateWithAVFoundation: Bool

    public init(
        videoTrackName: String = "high",
        audioTrackName: String = "audio1",
        audioGroupID: String = "aud",
        audioName: String = "Camera Audio",
        audioChannels: Int = 1,
        audioInputSampleRate: Int = 24_000,
        opusPreSkip: UInt16 = 312,
        audioBitRate: Int = 24_000,
        segmentDuration: TimeInterval = 4.0,
        mediaSequence: UInt64 = 1001,
        targetDuration: Int? = nil,
        sealInitializationSegments: Bool = true,
        videoCodecs: String? = nil,
        validateWithAVFoundation: Bool = true
    ) {
        self.videoTrackName = videoTrackName
        self.audioTrackName = audioTrackName
        self.audioGroupID = audioGroupID
        self.audioName = audioName
        self.audioChannels = audioChannels
        self.audioInputSampleRate = audioInputSampleRate
        self.opusPreSkip = opusPreSkip
        self.audioBitRate = audioBitRate
        self.segmentDuration = segmentDuration
        self.mediaSequence = mediaSequence
        self.targetDuration = targetDuration
        self.sealInitializationSegments = sealInitializationSegments
        self.videoCodecs = videoCodecs
        self.validateWithAVFoundation = validateWithAVFoundation
    }

    public var validationError: String? {
        guard !videoTrackName.isEmpty, !audioTrackName.isEmpty, videoTrackName != audioTrackName else {
            return "video and audio track names must be non-empty and distinct"
        }
        guard audioGroupID.unicodeScalars.allSatisfy({ $0.isASCII && !$0.properties.isWhitespace && $0 != "\"" }) else {
            return "audioGroupID contains invalid characters"
        }
        guard audioChannels >= 1, audioChannels <= 2 else {
            return "audioChannels must be 1 or 2"
        }
        guard audioInputSampleRate == 16_000 || audioInputSampleRate == 24_000 else {
            return "audioInputSampleRate must be 16000 or 24000"
        }
        guard segmentDuration.isFinite, segmentDuration >= 0.25, segmentDuration <= 30 else {
            return "segmentDuration must be between 0.25 and 30 seconds"
        }
        guard targetDuration == nil || (targetDuration ?? 0) >= 1 else {
            return "targetDuration must be at least 1"
        }
        return nil
    }
}

/// Result of building a clip: the upload-ready clip, its wall-clock span, bandwidth metadata and
/// the optional AVFoundation validation report.
public struct HKSVClipBuildResult: Sendable {
    public let clip: HAPCMAFClip
    /// Wall-clock start of the first selected sample (clip origin, sealed in the playlist).
    public let startDate: Date
    /// Exclusive wall-clock end of the selected window content.
    public let requestedEndDate: Date
    public let videoCodecString: String
    public let bandwidth: Int
    public let averageBandwidth: Int
    public let videoSegmentDurations: [Double]
    public let audioSegmentDurations: [Double]
    public let validation: HKSVClipValidationReport?

    public var videoSegmentCount: Int { clip.tracks.first { $0.kind == .video }?.segments.count ?? 0 }
    public var audioSegmentCount: Int { clip.tracks.first { $0.kind == .audio }?.segments.count ?? 0 }
}

// MARK: - Builder

/// Builds a CMAF/HLS `HAPCMAFClip` from selected HEVC frames and Opus packets.
///
/// Layout (HKSV / CMAF Ingest):
/// - One single-track fragmented-MP4 muxer per track: video is `hvc1` + `hvcC` (HEVC Main, 90 kHz
///   timescale); audio is `Opus` + `dOps` (48 kHz timescale, `dSine`/pre-skip 312).
/// - Each track gets one initialization segment (`ftyp` + `moov`) and ~4 s CMAF media segments
///   (`styp` + `moof` + `mdat`) built by `FragmentedMP4Muxer`; the final segment is a shorter
///   partial segment. Video segments always begin with a keyframe and every audio packet is
///   independently decodable.
/// - Sample timestamps are expressed relative to the clip's wall-clock origin (earliest selected
///   sample), so each track's first `tfdt` is zero when that track starts at the origin, and both
///   tracks share the same timeline when played together.
/// - The multivariant playlist (`index.m3u8`) lists one video level (`high` by default) with the
///   `hvc1` codec string (plus `Opus` when audio is present), an AES-256-GCM session key and the
///   sealed clip start timestamp. Track media playlists are produced by `HAPCMAFUploader` from
///   the `HAPCMAFClip` (sealing each object with a fresh IV).
public enum HKSVClipBuilder {
    private struct BuiltSegment {
        let data: Data
        let duration: Double
    }

    /// Builds and (by default) AVFoundation-validates a clip.
    public static func buildClip(
        selection: HKSVRecordingSelection,
        parameterSets: HEVCParameterSets?,
        width: Int,
        height: Int,
        contentKey: HAPCMAFContentKey,
        sessionFolder: UInt64,
        sensorUUID: UUID? = nil,
        configuration: HKSVClipBuildConfiguration = HKSVClipBuildConfiguration(),
        validate: Bool? = nil
    ) async throws -> HKSVClipBuildResult {
        if let error = configuration.validationError {
            throw HKSVClipError.invalidConfiguration(error)
        }
        guard !selection.videoFrames.isEmpty else {
            throw HKSVClipError.noVideoSamples
        }
        guard let parameterSets else {
            throw HKSVClipError.missingParameterSets
        }
        guard let firstVideo = selection.videoFrames.first, let startDate = selection.startDate else {
            throw HKSVClipError.emptyClip
        }
        guard firstVideo.isSyncSample else {
            throw HKSVClipError.noVideoSamples
        }
        let audioPackets = selection.audioPackets
        let origin = min(startDate, audioPackets.first?.wallClock ?? startDate)
        let requestedEnd = selection.endDate ?? firstVideo.endDate

        // MARK: Video track (single-track muxer, hvc1)

        let videoMuxer: FragmentedMP4Muxer
        do {
            videoMuxer = try FragmentedMP4Muxer(
                tracks: [.hevc(parameterSets: parameterSets, width: width, height: height, sampleEntry: .hvc1, timescale: 90_000)],
                configuration: FragmentedMP4Configuration(
                    segmentDuration: configuration.segmentDuration,
                    presentationOrigin: .zero
                )
            )
        } catch {
            throw HKSVClipError.muxingFailed(String(describing: error))
        }

        var videoSegments: [BuiltSegment] = []
        var lastVideoPTS = CMTime.invalid
        for (frameIndex, frame) in selection.videoFrames.enumerated() {
            let seconds = frame.wallClock.timeIntervalSince(origin)
            guard seconds.isFinite else { continue }
            let pts = CMTime(seconds: max(0, seconds), preferredTimescale: 90_000)
            if lastVideoPTS.isValid, CMTimeCompare(pts, lastVideoPTS) <= 0 { continue }
            let duration = normalizedDuration(frame.duration, fallbackTimescale: 30)
            let sample = MP4Sample(
                data: frame.data,
                presentationTimeStamp: pts,
                duration: duration,
                isSyncSample: frame.isSyncSample
            )
            do {
                if let segment = try videoMuxer.appendVideo(sample) {
                    videoSegments.append(BuiltSegment(data: segment.data, duration: segmentDuration(segment, fallback: configuration.segmentDuration)))
                }
            } catch {
                throw HKSVClipError.muxingFailed(
                    "video frame \(frameIndex) (sync=\(frame.isSyncSample), \(frame.byteCount) bytes): \(error)"
                )
            }
            lastVideoPTS = pts
        }
        do {
            if let last = try videoMuxer.finish() {
                videoSegments.append(BuiltSegment(data: last.data, duration: segmentDuration(last, fallback: 0)))
            }
        } catch {
            throw HKSVClipError.muxingFailed(String(describing: error))
        }
        guard !videoSegments.isEmpty else {
            throw HKSVClipError.noVideoSamples
        }

        // MARK: Audio track (single-track muxer, Opus)

        var audioSegments: [BuiltSegment] = []
        var audioTrackInitialization: Data?
        if !audioPackets.isEmpty {
            let opusConfiguration = OpusAudioConfiguration(
                inputSampleRate: configuration.audioInputSampleRate,
                channels: configuration.audioChannels,
                preSkip: configuration.opusPreSkip
            )
            let audioMuxer: FragmentedMP4Muxer
            do {
                audioMuxer = try FragmentedMP4Muxer(
                    tracks: [.opus(opusConfiguration, timescale: 48_000)],
                    configuration: FragmentedMP4Configuration(
                        segmentDuration: configuration.segmentDuration,
                        presentationOrigin: .zero
                    )
                )
            } catch {
                throw HKSVClipError.muxingFailed(String(describing: error))
            }
            var lastAudioPTS = CMTime.invalid
            for packet in audioPackets {
                let seconds = packet.wallClock.timeIntervalSince(origin)
                guard seconds.isFinite else { continue }
                let pts = CMTime(seconds: max(0, seconds), preferredTimescale: 48_000)
                if lastAudioPTS.isValid, CMTimeCompare(pts, lastAudioPTS) <= 0 { continue }
                let packetDuration = CMTime(value: 960, timescale: 48_000)
                let sample = MP4Sample(
                    data: packet.data,
                    presentationTimeStamp: pts,
                    duration: packetDuration,
                    isSyncSample: true
                )
                do {
                    if let segment = try audioMuxer.appendAudio(sample) {
                        audioSegments.append(BuiltSegment(data: segment.data, duration: segmentDuration(segment, fallback: configuration.segmentDuration)))
                    }
                } catch {
                    throw HKSVClipError.muxingFailed(String(describing: error))
                }
                lastAudioPTS = pts
            }
            do {
                if let last = try audioMuxer.finish() {
                    audioSegments.append(BuiltSegment(data: last.data, duration: segmentDuration(last, fallback: 0)))
                }
            } catch {
                throw HKSVClipError.muxingFailed(String(describing: error))
            }
            if !audioSegments.isEmpty {
                audioTrackInitialization = audioMuxer.initializationSegment
            }
        }
        let hasAudio = !audioSegments.isEmpty && audioTrackInitialization != nil

        // MARK: Playlists

        let codecString = configuration.videoCodecs
            ?? HKSVHEVCCodecString.make(from: parameterSets)
        let videoAverageBps = aggregateBitRate(segments: videoSegments)
        let videoPeakBps = peakBitRate(segments: videoSegments)
        let audioAverageBps: Double
        let audioPeakBps: Double
        if hasAudio {
            audioAverageBps = max(aggregateBitRate(segments: audioSegments), Double(configuration.audioBitRate))
            audioPeakBps = max(peakBitRate(segments: audioSegments), audioAverageBps)
        } else {
            audioAverageBps = 0
            audioPeakBps = 0
        }
        let averageBandwidth = max(1, Int((videoAverageBps + audioAverageBps).rounded(.up)))
        let bandwidth = max(averageBandwidth, Int((max(videoPeakBps, videoAverageBps) + audioPeakBps).rounded(.up)))

        let level = HAPCMAFVideoLevel(
            trackName: configuration.videoTrackName,
            bandwidth: bandwidth,
            averageBandwidth: averageBandwidth,
            width: width,
            height: height,
            codecs: codecString,
            audioGroup: hasAudio ? configuration.audioGroupID : nil
        )
        let playlistInput = HAPCMAFMultivariantPlaylist(
            startDate: origin,
            contentKey: contentKey,
            includeDateLine: true,
            sensorUUID: sensorUUID,
            audioName: configuration.audioName,
            audioGroupID: configuration.audioGroupID,
            audioTrackName: configuration.audioTrackName,
            audioChannels: configuration.audioChannels,
            levels: [level]
        )
        let multivariant: String
        do {
            multivariant = try HAPCMAFPlaylistBuilder.multivariantPlaylist(playlistInput)
        } catch {
            throw HKSVClipError.playlistFailed(String(describing: error))
        }

        let maxSegmentDuration = max(
            videoSegments.map(\.duration).max() ?? 0,
            audioSegments.map(\.duration).max() ?? 0
        )
        let targetDuration = configuration.targetDuration
            ?? max(1, Int((maxSegmentDuration - 1e-6).rounded(.up)))

        // MARK: Tracks and clip

        func mediaSegments(_ built: [BuiltSegment]) -> [HAPCMAFMediaSegment] {
            built.enumerated().map { index, segment in
                HAPCMAFMediaSegment(
                    sequence: configuration.mediaSequence + UInt64(index),
                    duration: segment.duration,
                    data: segment.data
                )
            }
        }

        var tracks: [HAPCMAFTrack] = [
            HAPCMAFTrack(
                name: configuration.videoTrackName,
                kind: .video,
                initializationSegment: videoMuxer.initializationSegment,
                segments: mediaSegments(videoSegments)
            ),
        ]
        if hasAudio, let audioTrackInitialization {
            tracks.append(HAPCMAFTrack(
                name: configuration.audioTrackName,
                kind: .audio,
                initializationSegment: audioTrackInitialization,
                segments: mediaSegments(audioSegments)
            ))
        }

        let clip = HAPCMAFClip(
            sessionFolder: sessionFolder,
            targetDuration: targetDuration,
            mediaSequence: configuration.mediaSequence,
            multivariantPlaylist: multivariant,
            sealInitializationSegments: configuration.sealInitializationSegments,
            tracks: tracks,
            contentKey: contentKey
        )

        // MARK: AVFoundation validation

        var validation: HKSVClipValidationReport?
        if validate ?? configuration.validateWithAVFoundation {
            do {
                let report = try await HKSVClipValidator.validate(clip)
                // Sanity-check what AVFoundation actually decoded against the requested shape.
                guard let video = report.video,
                      video.sampleCount > 0,
                      video.presentationTimesMonotonic,
                      video.naturalWidth == width,
                      video.naturalHeight == height else {
                    throw HKSVClipError.validationFailed("video track failed sanity checks: \(String(describing: report.video))")
                }
                if hasAudio {
                    guard let audio = report.audio,
                          audio.sampleCount > 0,
                          audio.decodedAudioFrameCount > 0,
                          audio.presentationTimesMonotonic else {
                        throw HKSVClipError.validationFailed("audio track failed sanity checks: \(String(describing: report.audio))")
                    }
                }
                validation = report
            } catch let error as HKSVClipError {
                throw error
            } catch {
                throw HKSVClipError.validationFailed(error.localizedDescription)
            }
        }

        return HKSVClipBuildResult(
            clip: clip,
            startDate: origin,
            requestedEndDate: requestedEnd,
            videoCodecString: codecString,
            bandwidth: bandwidth,
            averageBandwidth: averageBandwidth,
            videoSegmentDurations: videoSegments.map(\.duration),
            audioSegmentDurations: audioSegments.map(\.duration),
            validation: validation
        )
    }

    // MARK: Helpers

    private static func normalizedDuration(_ duration: CMTime, fallbackTimescale: Int32) -> CMTime {
        if duration.isValid, duration.isNumeric, CMTimeCompare(duration, .zero) > 0 {
            return duration
        }
        return CMTime(value: 1, timescale: fallbackTimescale)
    }

    private static func segmentDuration(_ segment: HKSVMediaSegment, fallback: Double) -> Double {
        if let fragment = segment.trackFragments.first {
            let seconds = CMTimeGetSeconds(fragment.duration)
            if seconds.isFinite, seconds > 0 { return seconds }
            let span = CMTimeGetSeconds(CMTimeSubtract(segment.presentationEndTime, segment.presentationStartTime))
            if span.isFinite, span > 0 { return span }
        }
        let span = CMTimeGetSeconds(CMTimeSubtract(segment.presentationEndTime, segment.presentationStartTime))
        if span.isFinite, span > 0 { return span }
        return max(0.001, fallback)
    }

    private static func aggregateBitRate(segments: [BuiltSegment]) -> Double {
        let seconds = segments.reduce(0.0) { $0 + $1.duration }
        guard seconds > 0 else { return 0 }
        let bytes = segments.reduce(0) { $0 + $1.data.count }
        return Double(bytes) * 8 / seconds
    }

    private static func peakBitRate(segments: [BuiltSegment]) -> Double {
        segments.map { Double($0.data.count) * 8 / max($0.duration, 0.001) }.max() ?? 0
    }
}
