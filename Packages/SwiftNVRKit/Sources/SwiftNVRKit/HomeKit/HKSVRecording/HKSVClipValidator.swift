import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

// MARK: - Report

/// What AVFoundation observed when reading one concatenated track (`init` + all media segments).
public struct HKSVClipTrackValidation: Sendable, Equatable {
    public let trackName: String
    public let kind: HAPCMAFTrackKind
    /// Number of samples returned by `AVAssetReader`: coded video frames (passthrough) or
    /// decoded PCM frames for audio tracks.
    public let sampleCount: Int
    /// Decoded PCM frames for audio tracks (0 for video); equals `sampleCount` for audio.
    public let decodedAudioFrameCount: Int
    /// Presentation span of the samples in seconds.
    public let duration: TimeInterval
    /// Presentation timestamp of the first sample relative to the clip origin, in seconds, as
    /// reported by `AVAssetReader`. Note: for audio tracks AVFoundation may rebase decoded PCM
    /// output to zero even when the container `tfdt` carries a non-zero offset; use the track's
    /// `tfdt` when cross-track alignment must be verified.
    public let firstPresentationTime: TimeInterval
    /// Exclusive end timestamp of the last sample relative to the clip origin, in seconds.
    public let endPresentationTime: TimeInterval
    /// True when presentation timestamps increase strictly.
    public let presentationTimesMonotonic: Bool
    /// Codec four-character code reported by AVFoundation (`hvc1` or `Opus`).
    public let codecFourCC: String
    /// Encoded video dimensions reported by AVFoundation (nil for audio).
    public let naturalWidth: Int?
    public let naturalHeight: Int?
}

/// Result of validating a `HAPCMAFClip` with AVFoundation.
public struct HKSVClipValidationReport: Sendable, Equatable {
    public let tracks: [HKSVClipTrackValidation]
    public let segmentCount: Int
    public let totalDuration: TimeInterval

    public var video: HKSVClipTrackValidation? { tracks.first { $0.kind == .video } }
    public var audio: HKSVClipTrackValidation? { tracks.first { $0.kind == .audio } }
}

// MARK: - Validator

/// Validates that AVFoundation can open and read the concatenation of every track's
/// initialization segment and media segments (video-only and audio-only files, as uploaded).
///
/// Each track is written to a temporary `.mp4` file (plaintext, before AES-GCM sealing), opened
/// with `AVURLAsset`, and read with `AVAssetReader`: video samples are read in passthrough mode,
/// audio (Opus) is decoded to linear PCM. This catches malformed boxes, truncated segments and
/// broken sample tables before a clip is uploaded.
public enum HKSVClipValidator {
    public static func validate(_ clip: HAPCMAFClip) async throws -> HKSVClipValidationReport {
        guard !clip.tracks.isEmpty else {
            throw HKSVClipError.validationFailed("clip has no tracks")
        }
        var tracks: [HKSVClipTrackValidation] = []
        var segmentCount = 0
        for track in clip.tracks {
            guard !track.segments.isEmpty else {
                throw HKSVClipError.validationFailed("track \(track.name) has no media segments")
            }
            segmentCount += track.segments.count
            tracks.append(try await validateTrack(track))
        }
        let totalDuration = tracks.map(\.endPresentationTime).max() ?? 0
        return HKSVClipValidationReport(tracks: tracks, segmentCount: segmentCount, totalDuration: totalDuration)
    }

    /// Validates one track by concatenating its initialization segment and media segments.
    public static func validateTrack(_ track: HAPCMAFTrack) async throws -> HKSVClipTrackValidation {
        var fileData = track.initializationSegment
        for segment in track.segments {
            guard let data = segment.data, !data.isEmpty else {
                throw HKSVClipError.validationFailed("track \(track.name) has an empty or gap segment")
            }
            fileData.append(data)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hksv-clip-\(track.name)-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            try fileData.write(to: url, options: .atomic)
        } catch {
            throw HKSVClipError.validationFailed("cannot write temporary track file: \(error.localizedDescription)")
        }

        let asset = AVURLAsset(url: url)
        let mediaType: AVMediaType = track.kind == .video ? .video : .audio
        let allTracks: [AVAssetTrack]
        do {
            allTracks = try await asset.loadTracks(withMediaType: mediaType)
        } catch {
            throw HKSVClipError.validationFailed("AVFoundation could not load \(track.name): \(error.localizedDescription)")
        }
        guard allTracks.count == 1, let assetTrack = allTracks.first else {
            throw HKSVClipError.validationFailed(
                "expected one \(track.kind.rawValue) track for \(track.name), found \(allTracks.count)"
            )
        }

        let formatDescriptions: [CMFormatDescription]
        do {
            formatDescriptions = try await assetTrack.load(.formatDescriptions)
        } catch {
            throw HKSVClipError.validationFailed("cannot load format descriptions for \(track.name): \(error.localizedDescription)")
        }
        guard let formatDescription = formatDescriptions.first else {
            throw HKSVClipError.validationFailed("no format description for \(track.name)")
        }
        let codecFourCC = fourCC(CMFormatDescriptionGetMediaSubType(formatDescription))
        var naturalWidth: Int?
        var naturalHeight: Int?
        if track.kind == .video {
            do {
                let size = try await assetTrack.load(.naturalSize)
                naturalWidth = Int(size.width.rounded())
                naturalHeight = Int(size.height.rounded())
            } catch {
                throw HKSVClipError.validationFailed("cannot load natural size for \(track.name): \(error.localizedDescription)")
            }
        } else {
            guard CMFormatDescriptionGetMediaSubType(formatDescription) == kAudioFormatOpus else {
                throw HKSVClipError.validationFailed(
                    "track \(track.name) has codec \(codecFourCC), expected Opus"
                )
            }
        }

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw HKSVClipError.validationFailed("AVAssetReader init failed for \(track.name): \(error.localizedDescription)")
        }
        let outputSettings: [String: Any]? = track.kind == .audio
            ? [AVFormatIDKey: kAudioFormatLinearPCM]
            : nil
        let output = AVAssetReaderTrackOutput(track: assetTrack, outputSettings: outputSettings)
        let provider = reader.outputProvider(for: output)
        do {
            try reader.start()
        } catch {
            throw HKSVClipError.validationFailed("AVAssetReader start failed for \(track.name): \(error.localizedDescription)")
        }

        var sampleCount = 0
        var decodedAudioFrames = 0
        var firstPTS = CMTime.invalid
        var lastPTS = CMTime.invalid
        var lastEndPTS = CMTime.invalid
        var monotonic = true
        do {
            while let buffer = try await provider.next() {
                let count = buffer.sampleCount
                guard count > 0 else { continue }
                let pts = buffer.presentationTimeStamp
                if lastPTS.isValid, CMTimeCompare(pts, lastPTS) <= 0 {
                    monotonic = false
                }
                lastPTS = pts
                if !firstPTS.isValid { firstPTS = pts }
                let duration = buffer.duration
                let end = duration.isValid && duration.isNumeric && CMTimeCompare(duration, .zero) > 0
                    ? CMTimeAdd(pts, duration)
                    : pts
                lastEndPTS = end
                sampleCount += count
                if track.kind == .audio {
                    decodedAudioFrames += count
                }
            }
        } catch {
            throw HKSVClipError.validationFailed("AVAssetReader failed for \(track.name): \(error.localizedDescription)")
        }
        guard reader.status == .completed else {
            let detail = reader.error?.localizedDescription ?? "status \(reader.status.rawValue)"
            throw HKSVClipError.validationFailed("AVAssetReader for \(track.name) ended with \(detail)")
        }
        guard sampleCount > 0, firstPTS.isValid, lastEndPTS.isValid else {
            throw HKSVClipError.validationFailed("track \(track.name) produced no readable samples")
        }
        if track.kind == .audio, decodedAudioFrames <= 0 {
            throw HKSVClipError.validationFailed("audio track \(track.name) decoded to no PCM frames")
        }

        let firstSeconds = CMTimeGetSeconds(firstPTS)
        let endSeconds = CMTimeGetSeconds(lastEndPTS)
        return HKSVClipTrackValidation(
            trackName: track.name,
            kind: track.kind,
            sampleCount: sampleCount,
            decodedAudioFrameCount: decodedAudioFrames,
            duration: max(0, endSeconds - firstSeconds),
            firstPresentationTime: firstSeconds,
            endPresentationTime: endSeconds,
            presentationTimesMonotonic: monotonic,
            codecFourCC: codecFourCC,
            naturalWidth: naturalWidth,
            naturalHeight: naturalHeight
        )
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }
}
