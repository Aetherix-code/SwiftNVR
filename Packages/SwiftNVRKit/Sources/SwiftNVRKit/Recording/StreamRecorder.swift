import AVFoundation
import CoreMedia
import Foundation

/// Records an H.264 access-unit stream into fragmented MP4 segments using `AVAssetWriter`
/// in pass-through mode (no re-encoding).
///
/// - `.off`: ignores everything and never creates files.
/// - `.continuous`: stream-copies every access unit, rotating files every `segmentDuration`
///   seconds of presentation timestamps.
/// - `.events`: keeps a `preRoll` ring buffer and records from `preRoll` before an activation
///   until `postRoll` seconds after the last deactivation, rotating at `segmentDuration`.
public final class StreamRecorder: @unchecked Sendable {
    public let cameraID: String
    public let mode: RecordingMode
    public let directory: URL

    private let segmentDuration: TimeInterval
    private let preRoll: TimeInterval
    private let postRoll: TimeInterval

    /// Serializes all access to recorder and writer state.
    private let queue = DispatchQueue(label: "app.swiftnvr.stream-recorder")

    private var finished = false
    private var disabled = false

    // Latest parameter sets seen on the stream.
    private var sps: Data?
    private var pps: Data?

    // Cached format description for the latest parameter sets.
    private var cachedFormat: CMVideoFormatDescription?
    private var cachedFormatKey: String?

    private var writer: SegmentWriter?

    // Events mode state.
    private var ring: [BufferedAccessUnit] = []
    private var objectsActive = false
    private var lastActiveTime: CMTime?

    private struct BufferedAccessUnit {
        let nals: [Data]
        let timestamp: CMTime
        let isKeyframe: Bool
    }

    public init(
        cameraID: String,
        mode: RecordingMode,
        directory: URL = AppPaths.recordingsDirectory(),
        segmentDuration: TimeInterval = 60,
        preRoll: TimeInterval = 5,
        postRoll: TimeInterval = 5
    ) {
        self.cameraID = cameraID
        self.mode = mode
        self.directory = directory
        self.segmentDuration = max(0.1, segmentDuration)
        self.preRoll = max(0, preRoll)
        self.postRoll = max(0, postRoll)
    }

    deinit {
        finish()
    }

    /// Feed one access unit: H.264 NAL units without length prefixes (may include SPS/PPS NALs).
    public func append(accessUnit: [Data], timestamp: CMTime) {
        queue.sync {
            self.handleAppend(accessUnit: accessUnit, timestamp: timestamp)
        }
    }

    /// Events mode only: whether tracked objects are currently active at `timestamp`.
    public func setObjectsActive(_ active: Bool, at timestamp: CMTime) {
        queue.sync {
            self.handleSetObjectsActive(active, at: timestamp)
        }
    }

    /// Closes the open file (if any) and waits until it is finalized. Idempotent.
    public func finish() {
        queue.sync {
            guard !self.finished else { return }
            self.finished = true
            self.endWriter()
            self.ring.removeAll()
        }
    }

    /// True while a file is open for writing.
    public var isRecording: Bool {
        queue.sync { self.writer != nil }
    }

    // MARK: - Access unit handling

    private func handleAppend(accessUnit: [Data], timestamp: CMTime) {
        guard !finished, !disabled, mode != .off, timestamp.isValid else { return }

        var videoNals: [Data] = []
        for nal in accessUnit where !nal.isEmpty {
            switch nal[nal.startIndex] & 0x1F {
            case 7: // SPS
                if sps != nal { sps = nal }
            case 8: // PPS
                if pps != nal { pps = nal }
            case 9: // Access unit delimiter
                continue
            default:
                videoNals.append(nal)
            }
        }

        // Parameter sets changed while recording: finalize the current file so the next
        // file starts with the new format description.
        if let writer, let key = parameterSetsKey(), writer.formatKey != key {
            endWriter()
        }

        guard !videoNals.isEmpty else { return }
        let isKeyframe = videoNals.contains { ($0[$0.startIndex] & 0x1F) == 5 }

        switch mode {
        case .off:
            return

        case .continuous:
            break

        case .events:
            if !objectsActive {
                if let lastActiveTime {
                    let postRollEnd = CMTimeAdd(lastActiveTime, CMTime(seconds: postRoll, preferredTimescale: 600))
                    if CMTimeCompare(timestamp, postRollEnd) > 0 {
                        endWriter()
                        self.lastActiveTime = nil
                        buffer(nals: videoNals, timestamp: timestamp, isKeyframe: isKeyframe)
                        return
                    }
                    // Still within the post-roll tail: keep writing.
                } else {
                    buffer(nals: videoNals, timestamp: timestamp, isKeyframe: isKeyframe)
                    return
                }
            }
        }

        if let writer {
            let elapsed = CMTimeSubtract(timestamp, writer.startTime)
            let limit = CMTime(seconds: segmentDuration, preferredTimescale: 600)
            if CMTimeCompare(elapsed, limit) >= 0 {
                endWriter()
            }
        }

        if writer == nil {
            // A playable MP4 must start on an IDR keyframe; skip leading inter frames.
            guard isKeyframe else { return }
            guard let (format, key) = ensureFormatDescription() else { return }
            guard startWriter(at: timestamp, format: format, formatKey: key) else { return }
        }

        appendToWriter(nals: videoNals, timestamp: timestamp, isSync: isKeyframe)
    }

    private func handleSetObjectsActive(_ active: Bool, at timestamp: CMTime) {
        guard mode == .events, !finished, !disabled else { return }
        guard timestamp.isValid else { return }

        if active {
            objectsActive = true
            lastActiveTime = timestamp
            if writer == nil {
                flushPreRoll(activationTime: timestamp)
            }
        } else {
            guard objectsActive || lastActiveTime != nil else { return }
            objectsActive = false
            lastActiveTime = timestamp
        }
    }

    // MARK: - Events pre-roll

    private func buffer(nals: [Data], timestamp: CMTime, isKeyframe: Bool) {
        guard !nals.isEmpty else { return }
        ring.append(BufferedAccessUnit(nals: nals, timestamp: timestamp, isKeyframe: isKeyframe))
        let cutoff = CMTimeSubtract(timestamp, CMTime(seconds: preRoll, preferredTimescale: 600))
        while let first = ring.first, CMTimeCompare(first.timestamp, cutoff) < 0 {
            ring.removeFirst()
        }
    }

    private func flushPreRoll(activationTime: CMTime) {
        guard let (format, key) = ensureFormatDescription() else { return }
        guard !ring.isEmpty else { return }

        let windowStart = CMTimeSubtract(activationTime, CMTime(seconds: preRoll, preferredTimescale: 600))
        let candidates = ring.filter {
            CMTimeCompare($0.timestamp, windowStart) >= 0 &&
            CMTimeCompare($0.timestamp, activationTime) <= 0
        }
        ring.removeAll()
        // The clip must begin on an IDR keyframe to be decodable; if the pre-roll contains
        // one, start there and drop the undecodable leading inter frames.
        guard let keyframeIndex = candidates.firstIndex(where: \.isKeyframe) else { return }
        let usable = candidates[keyframeIndex...]
        guard let first = usable.first else { return }

        guard startWriter(at: first.timestamp, format: format, formatKey: key) else { return }
        for entry in usable {
            appendToWriter(nals: entry.nals, timestamp: entry.timestamp, isSync: entry.isKeyframe)
            if disabled { break }
        }
    }

    // MARK: - Writer lifecycle

    private func endWriter() {
        guard let writer else { return }
        self.writer = nil
        writer.finish()
    }

    private func startWriter(at startTime: CMTime, format: CMVideoFormatDescription, formatKey: String) -> Bool {
        guard !disabled else { return false }
        let cameraDirectory = directory.appendingPathComponent(cameraID, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: cameraDirectory, withIntermediateDirectories: true)
        } catch {
            disabled = true
            return false
        }
        guard let url = nextFileURL(in: cameraDirectory) else {
            disabled = true
            return false
        }
        guard let segment = SegmentWriter(
            url: url,
            formatDescription: format,
            formatKey: formatKey,
            startTime: startTime
        ) else {
            disabled = true
            return false
        }
        writer = segment
        return true
    }

    private func appendToWriter(nals: [Data], timestamp: CMTime, isSync: Bool) {
        guard !disabled, let writer else { return }
        let duration = writer.duration(for: timestamp)
        guard let sampleBuffer = Self.makeSampleBuffer(
            nals: nals,
            formatDescription: writer.formatDescription,
            presentationTimeStamp: timestamp,
            duration: duration,
            isSync: isSync
        ) else {
            return
        }
        writer.lastPTS = timestamp
        if !writer.append(sampleBuffer) {
            disabled = true
            endWriter()
        }
    }

    private func nextFileURL(in cameraDirectory: URL) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let stamp = formatter.string(from: Date())

        var suffix = 0
        while suffix < 10_000 {
            let name = suffix == 0 ? "\(stamp).mp4" : "\(stamp)-\(suffix).mp4"
            let url = cameraDirectory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) {
                return url
            }
            suffix += 1
        }
        return nil
    }

    // MARK: - Format description

    private func parameterSetsKey() -> String? {
        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty else { return nil }
        return sps.base64EncodedString() + "|" + pps.base64EncodedString()
    }

    private func ensureFormatDescription() -> (CMVideoFormatDescription, String)? {
        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty, let key = parameterSetsKey() else { return nil }
        if cachedFormatKey == key, let cachedFormat {
            return (cachedFormat, key)
        }

        var format: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                let sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        guard status == noErr, let format else { return nil }
        cachedFormat = format
        cachedFormatKey = key
        return (format, key)
    }

    private static func makeSampleBuffer(
        nals: [Data],
        formatDescription: CMVideoFormatDescription,
        presentationTimeStamp: CMTime,
        duration: CMTime,
        isSync: Bool
    ) -> CMSampleBuffer? {
        var avcc = Data()
        avcc.reserveCapacity(nals.reduce(0) { $0 + $1.count + 4 })
        for nal in nals {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }
        guard !avcc.isEmpty else { return nil }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus: OSStatus = avcc.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: presentationTimeStamp,
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sampleStatus == noErr, let sampleBuffer else { return nil }
        // Mark inter frames as non-sync so AVAssetWriter writes an `stss` table and players
        // seek to keyframes instead of trying to decode from the middle of a GOP.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(isSync ? kCFBooleanFalse : kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }
}

// MARK: - Segment writer

/// One open MP4 file with its `AVAssetWriter` and video input.
private final class SegmentWriter {
    let url: URL
    let formatDescription: CMVideoFormatDescription
    let formatKey: String
    let startTime: CMTime
    var lastPTS: CMTime?

    private let assetWriter: AVAssetWriter
    private let input: AVAssetWriterInput
    private var isFinished = false

    init?(
        url: URL,
        formatDescription: CMVideoFormatDescription,
        formatKey: String,
        startTime: CMTime
    ) {
        self.url = url
        self.formatDescription = formatDescription
        self.formatKey = formatKey
        self.startTime = startTime

        let assetWriter: AVAssetWriter
        do {
            assetWriter = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            return nil
        }
        assetWriter.movieFragmentInterval = CMTime(seconds: 1, preferredTimescale: 600)
        // Pass-through input (nil output settings); the format hint is required for AVAssetWriter
        // to accept a compressed input on macOS 27.
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: formatDescription
        )
        input.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(input) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        assetWriter.add(input)
        guard assetWriter.startWriting() else {
            assetWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        guard assetWriter.status == .writing else {
            assetWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        assetWriter.startSession(atSourceTime: startTime)
        self.assetWriter = assetWriter
        self.input = input
    }

    func duration(for presentationTimeStamp: CMTime) -> CMTime {
        let fallback = CMTime(value: 1, timescale: 15)
        guard let lastPTS else { return fallback }
        let delta = CMTimeSubtract(presentationTimeStamp, lastPTS)
        guard delta.isValid, CMTimeCompare(delta, .zero) > 0,
              CMTimeCompare(delta, CMTime(seconds: 1, preferredTimescale: 600)) <= 0 else {
            return fallback
        }
        return delta
    }

    /// Returns false when the writer has failed.
    func append(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard !isFinished, assetWriter.status == .writing else { return false }
        guard input.isReadyForMoreMediaData else { return true }
        return input.append(sampleBuffer)
    }

    /// Marks the input finished and waits for `finishWriting` to complete. Idempotent.
    func finish() {
        guard !isFinished else { return }
        isFinished = true

        guard assetWriter.status == .writing else {
            assetWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return
        }

        input.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        assetWriter.finishWriting {
            semaphore.signal()
        }
        if semaphore.wait(timeout: .now() + 5) == .timedOut {
            assetWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
        } else if assetWriter.status != .completed {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
