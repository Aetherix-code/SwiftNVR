import CoreMedia
import Foundation

// MARK: - ISO BMFF top-level box splitting

/// One top-level ISO BMFF box (`size` + 4-character `type` + payload).
public struct MP4TopLevelBox: Sendable, Equatable {
    public let type: String
    public let data: Data

    public init(type: String, data: Data) {
        self.type = type
        self.data = data
    }
}

/// Splits a byte stream into its top-level ISO BMFF boxes.
///
/// `FragmentedMP4Muxer` already returns its initialization segment separately
/// (`initializationSegment`: `ftyp` + `moov`) from media segments (`styp` +
/// `moof` + `mdat`), so `CMAFChunkBuilder` does not need this helper on its
/// normal path. It exists for callers that receive a combined
/// initialization + first-media byte stream (for example from a hub or a
/// legacy HDS source) and need the init segment separated exactly once.
public enum CMAFBoxSplitter {
    /// Returns every top-level box in order, or nil when the data is not a
    /// well-formed sequence of boxes (truncated header, size < 8, size past
    /// the end of the buffer, or a non-ASCII type).
    public static func split(_ data: Data) -> [MP4TopLevelBox]? {
        var boxes: [MP4TopLevelBox] = []
        var offset = data.startIndex
        while offset < data.endIndex {
            guard offset + 8 <= data.endIndex else { return nil }
            let sizeField = readUInt32(data, at: offset)
            let typeBytes = data[(offset + 4)..<(offset + 8)]
            guard typeBytes.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }),
                  let type = String(bytes: Array(typeBytes), encoding: .ascii) else {
                return nil
            }
            let size: Int
            var headerSize = 8
            if sizeField == 1 {
                // 64-bit largesize follows the type.
                guard offset + 16 <= data.endIndex else { return nil }
                let large = readUInt64(data, at: offset + 8)
                guard large >= 16, large <= UInt64(data.endIndex - offset) else { return nil }
                size = Int(large)
                headerSize = 16
            } else if sizeField == 0 {
                // Box extends to the end of the enclosing stream.
                size = data.endIndex - offset
            } else {
                guard sizeField >= 8, Int(sizeField) <= data.endIndex - offset else { return nil }
                size = Int(sizeField)
            }
            guard size >= headerSize else { return nil }
            boxes.append(MP4TopLevelBox(type: type, data: data[offset..<(offset + size)]))
            offset += size
        }
        return offset == data.endIndex ? boxes : nil
    }

    /// Separates a combined `ftyp` + `moov` + media-segment stream into the
    /// init segment and the remaining media bytes. The init segment is the
    /// leading `ftyp` followed by a `moov` box; everything after the `moov`
    /// is returned verbatim as one media segment. Returns nil when the
    /// stream does not start with `ftyp` + `moov` or is malformed.
    public static func splitInitAndMedia(_ data: Data) -> (initSegment: Data, mediaSegment: Data?) {
        guard let boxes = split(data), boxes.count >= 2,
              boxes[0].type == "ftyp", boxes[1].type == "moov" else {
            return (initSegment: Data(), mediaSegment: nil)
        }
        var initSegment = Data()
        initSegment.append(boxes[0].data)
        initSegment.append(boxes[1].data)
        let mediaSegment = boxes.dropFirst(2).isEmpty ? nil : boxes.dropFirst(2).reduce(Data()) { $0 + $1.data }
        return (initSegment: initSegment, mediaSegment: mediaSegment)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        (UInt64(readUInt32(data, at: offset)) << 32) | UInt64(readUInt32(data, at: offset + 4))
    }
}

/// One CMAF clip: the init segment plus the media segments that follow it, in order.
public struct CMAFClip: Sendable, Equatable {
    public let initSegment: Data
    public let mediaSegments: [Data]

    public init(initSegment: Data, mediaSegments: [Data]) {
        self.initSegment = initSegment
        self.mediaSegments = mediaSegments
    }
}

// MARK: - CMAF chunk builder

/// Builds CMAF media segments from encoded access units on top of
/// `FragmentedMP4Muxer`.
///
/// Muxer behaviour relied on here (read from `FragmentedMP4Muxer`):
/// - The initialization segment (`ftyp` + `moov`) is built once at muxer
///   init and exposed as `initializationSegment`; `append*` only ever
///   returns media segments (`styp` + `moof` + `mdat`), never the init
///   segment again. `initSegment` below therefore surfaces that stored
///   segment before any media segment and it is never re-emitted.
/// - A media segment is emitted when every *active* (pending-samples) track
///   has reached `segmentDuration`, or when any active track reaches the
///   hard `maximumSegmentDuration` cap. Tracks with no pending samples do
///   not block emission, so a video-only interval (or an audio-only
///   interval) still emits on schedule. The cap bounds how long a track
///   with only a trickle of samples can hold a segment hostage.
/// - Segment cutting is duration-based in the muxer, not keyframe-based.
///   To cut on keyframes, `appendVideo` flushes the pending segment before
///   appending a keyframe that arrives at least `segmentDuration` after the
///   current segment started. The hard cap (2 × target) still bounds the
///   case where keyframes are sparse.
/// - `encryption` (CENC, `MP4Encryption`) is passed straight to the
///   muxer: only the video track is encrypted (audio stays clear), the
///   init segment carries `sinf`/`schi`/`tenc` on the video `trak`, and
///   each media segment carries `senc`/`saio`. Nil (the default) is
///   byte-for-byte clear output.
public final class CMAFChunkBuilder: @unchecked Sendable {
    /// Target media-segment duration in seconds. Segments are cut at the
    /// first keyframe at or after this age.
    public static let targetSegmentDuration: TimeInterval = 2.0
    /// Hard cap passed to the muxer; a segment is emitted once any active
    /// track is this old even if another track has not reached the target.
    public static let maximumSegmentDuration: TimeInterval = 4.0

    public let videoTrack: MP4TrackConfiguration
    public let audioTrack: MP4TrackConfiguration?
    public let muxer: FragmentedMP4Muxer
    /// CENC encryption for the video track, or nil for clear output.
    /// Passed through to the muxer unchanged; audio stays clear.
    public let encryption: MP4Encryption?

    private let lock = NSLock()
    /// Presentation timestamp of the first sample of the segment currently
    /// being accumulated, or nil when nothing is pending.
    private var segmentStartPTS: CMTime?

    public init(
        videoTrack: MP4TrackConfiguration,
        audioTrack: MP4TrackConfiguration? = nil,
        encryption: MP4Encryption? = nil
    ) throws {
        self.videoTrack = videoTrack
        self.audioTrack = audioTrack
        self.encryption = encryption
        var tracks = [videoTrack]
        if let audioTrack { tracks.append(audioTrack) }
        self.muxer = try FragmentedMP4Muxer(
            tracks: tracks,
            configuration: FragmentedMP4Configuration(
                segmentDuration: Self.targetSegmentDuration,
                maximumSegmentDuration: Self.maximumSegmentDuration,
                presentationTimescale: 90_000,
                movieTimescale: 1_000,
                includeSegmentTypeBox: true,
                ftypMajorBrand: "isom",
                ftypMinorVersion: 0,
                ftypCompatibleBrands: ["isom", "iso6", "dash", "mmp4"],
                segmentMajorBrand: "dash",
                segmentMinorVersion: 0,
                segmentCompatibleBrands: ["dash", "mmp4"],
                creationTime: 0,
                firstSequenceNumber: 1,
                encryption: encryption
            )
        )
    }

    /// The `ftyp` + `moov` init segment, available from init and never
    /// re-emitted by `appendVideo`/`appendAudio`. Upload it exactly once,
    /// before the first media segment.
    public var initSegment: Data? {
        muxer.initializationSegment
    }

    /// Appends one video access unit. Returns any media segments completed
    /// by this sample (usually none; one when a 2 s keyframe boundary is
    /// crossed or the muxer emits). Muxer errors drop the sample rather
    /// than trap: timestamps must be strictly increasing per track and
    /// samples must carry at least one non-parameter-set NAL unit.
    public func appendVideo(
        nalUnits: [Data],
        pts: CMTime,
        duration: CMTime,
        isKeyframe: Bool
    ) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        var emitted: [Data] = []
        if isKeyframe, let start = segmentStartPTS, muxer.pendingSampleCount > 0,
           elapsedSeconds(from: start, to: pts) >= Self.targetSegmentDuration - 1e-9 {
            if let segment = try? muxer.flush() {
                emitted.append(segment.data)
            }
            segmentStartPTS = nil
        }
        if segmentStartPTS == nil {
            segmentStartPTS = pts
        }
        do {
            if let segment = try muxer.appendVideo(
                MP4Sample.video(
                    nalUnits: nalUnits,
                    presentationTimeStamp: pts,
                    duration: duration,
                    isSyncSample: isKeyframe
                )
            ) {
                emitted.append(segment.data)
                segmentStartPTS = nil
            }
        } catch {
            if muxer.pendingSampleCount == 0 {
                segmentStartPTS = nil
            }
        }
        return emitted
    }

    /// Appends one raw audio packet (Opus packet or raw AAC access unit
    /// without ADTS). Returns any media segments completed by this sample.
    public func appendAudio(data: Data, pts: CMTime, duration: CMTime) -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        if segmentStartPTS == nil {
            segmentStartPTS = pts
        }
        do {
            if let segment = try muxer.appendAudio(
                MP4Sample(
                    data: data,
                    presentationTimeStamp: pts,
                    duration: duration,
                    isSyncSample: true
                )
            ) {
                segmentStartPTS = nil
                return [segment.data]
            }
        } catch {
            if muxer.pendingSampleCount == 0 {
                segmentStartPTS = nil
            }
        }
        return []
    }

    /// Emits a partial segment from all pending samples, if any.
    public func flush() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        guard let segment = try? muxer.flush() else { return [] }
        segmentStartPTS = nil
        return [segment.data]
    }

    /// Flushes any pending samples as a final segment and finishes the
    /// underlying muxer.
    public func finish() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        guard let segment = try? muxer.finish() else { return [] }
        segmentStartPTS = nil
        return [segment.data]
    }

    private func elapsedSeconds(from start: CMTime, to end: CMTime) -> Double {
        let delta = CMTimeSubtract(end, start)
        guard delta.isValid, delta.isNumeric else { return 0 }
        return CMTimeGetSeconds(delta)
    }
}
