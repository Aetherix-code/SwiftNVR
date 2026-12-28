import AVFoundation
import AudioToolbox
import CoreAudioTypes
import CoreMedia
import Foundation

/// Records an H.264 or H.265 access-unit stream into fragmented MP4 segments using `AVAssetWriter`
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

    private var segmentDuration: TimeInterval
    private let preRoll: TimeInterval
    private let postRoll: TimeInterval

    /// Serializes all access to recorder and writer state.
    private let queue = DispatchQueue(label: "app.swiftnvr.stream-recorder")

    private var finished = false
    private var disabled = false

    // Latest parameter sets seen on the stream.
    private var videoCodec: RTSPVideoCodec = .h264
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?

    // Cached format description for the latest parameter sets.
    private var cachedFormat: CMVideoFormatDescription?
    private var cachedFormatKey: String?

    private var writer: SegmentWriter?
    private var audioConfig: (sampleRate: Double, channels: Int)?

    // Events mode state.
    private var ring: [BufferedEntry] = []
    private var objectsActive = false
    private var lastActiveTime: CMTime?

    private enum BufferedEntry {
        case video(nals: [Data], timestamp: CMTime, isKeyframe: Bool)
        case audio(chunk: AudioChunk, timestamp: CMTime)

        var timestamp: CMTime {
            switch self {
            case .video(_, let timestamp, _): timestamp
            case .audio(_, let timestamp): timestamp
            }
        }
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

    /// Changes the MP4 segment length for subsequent rotations (also affects the open file).
    public func setSegmentDuration(_ duration: TimeInterval) {
        queue.sync {
            self.segmentDuration = max(0.1, duration)
        }
    }

    /// Configures the compressed video codec for subsequent recordings. Call before appending frames.
    public func configureVideo(codec: RTSPVideoCodec) {
        queue.sync {
            guard !self.finished, self.mode != .off else { return }
            guard self.videoCodec != codec else { return }
            self.endWriter()
            self.ring.removeAll()
            self.videoCodec = codec
            self.vps = nil
            self.sps = nil
            self.pps = nil
            self.cachedFormat = nil
            self.cachedFormatKey = nil
        }
    }

    /// Configures an AAC audio track for subsequent recordings. Call once before appending frames.
    public func configureAudio(sampleRate: Double, channels: Int) {
        queue.sync {
            guard !self.finished, self.mode != .off, sampleRate > 0, channels > 0 else { return }
            self.audioConfig = (sampleRate, min(channels, 8))
        }
    }

    /// Feed one access unit: H.264 NAL units without length prefixes (may include SPS/PPS NALs).
    public func append(accessUnit: [Data], timestamp: CMTime) {
        queue.sync {
            self.handleAppend(accessUnit: accessUnit, timestamp: timestamp)
        }
    }

    /// Feed decoded live audio (PCM) to be muxed as an AAC track in the recording.
    public func appendAudio(_ chunk: AudioChunk, timestamp: CMTime) {
        guard !chunk.isEmpty else { return }
        queue.sync {
            self.handleAppendAudio(chunk, timestamp: timestamp)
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
        var parameterSetsChanged = false
        switch videoCodec {
        case .h264:
            for nal in accessUnit where !nal.isEmpty {
                switch nal[nal.startIndex] & 0x1F {
                case 7: // SPS
                    if sps != nal { sps = nal; parameterSetsChanged = true }
                case 8: // PPS
                    if pps != nal { pps = nal; parameterSetsChanged = true }
                case 9: // Access unit delimiter
                    continue
                default:
                    videoNals.append(nal)
                }
            }
        case .h265:
            for nal in accessUnit where !nal.isEmpty {
                switch H265Decoder.nalType(nal) {
                case 32: // VPS
                    if vps != nal { vps = nal; parameterSetsChanged = true }
                case 33: // SPS
                    if sps != nal { sps = nal; parameterSetsChanged = true }
                case 34: // PPS
                    if pps != nal { pps = nal; parameterSetsChanged = true }
                case 35: // Access unit delimiter
                    continue
                default:
                    videoNals.append(nal)
                }
            }
        }

        // Parameter sets changed: finalize any active segment and drop buffered pre-roll frames
        // from the old format so they can never be written under the new format description.
        if parameterSetsChanged {
            if let writer, let key = parameterSetsKey(), writer.formatKey != key {
                endWriter()
            }
            ring.removeAll()
        }

        guard !videoNals.isEmpty else { return }
        // Skip metadata-only access units (SEI/AUD, no VCL slice): writing them as MP4 samples
        // produces files AVFoundation cannot decode. Recorded files must contain one picture per
        // video sample.
        let hasPicture: Bool
        let isKeyframe: Bool
        switch videoCodec {
        case .h264:
            hasPicture = videoNals.contains { nal in
                let type = nal[nal.startIndex] & 0x1F
                return type >= 1 && type <= 5
            }
            isKeyframe = videoNals.contains { ($0[$0.startIndex] & 0x1F) == 5 }
        case .h265:
            hasPicture = videoNals.contains(where: H265Decoder.isVCLSlice)
            isKeyframe = videoNals.contains(where: H265Decoder.isKeyframeSlice)
        }
        guard hasPicture else { return }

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
                        bufferVideo(nals: videoNals, timestamp: timestamp, isKeyframe: isKeyframe)
                        return
                    }
                    // Still within the post-roll tail: keep writing.
                } else {
                    bufferVideo(nals: videoNals, timestamp: timestamp, isKeyframe: isKeyframe)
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

    private func handleAppendAudio(_ chunk: AudioChunk, timestamp: CMTime) {
        guard !finished, !disabled, mode != .off, timestamp.isValid, audioConfig != nil else { return }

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
                        bufferAudio(chunk, timestamp: timestamp)
                        return
                    }
                    // Still within the post-roll tail: keep writing.
                } else {
                    bufferAudio(chunk, timestamp: timestamp)
                    return
                }
            }
        }

        // Audio never starts a segment on its own; wait for a video keyframe to open the file.
        guard let writer else { return }
        guard CMTimeCompare(timestamp, writer.startTime) >= 0 else { return }
        appendAudioToWriter(chunk, timestamp: timestamp, writer: writer)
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
            // Only record the true -> false transition. Callers report the current state on
            // every frame/detection run; resetting lastActiveTime on repeated false updates used
            // to push the post-roll deadline forward forever, leaving event files open until
            // the writer eventually failed and deleted them.
            guard objectsActive else { return }
            objectsActive = false
            lastActiveTime = timestamp
        }
    }

    // MARK: - Events pre-roll

    private func trimRing(beforeCutoff cutoff: CMTime) {
        while let first = ring.first, CMTimeCompare(first.timestamp, cutoff) < 0 {
            ring.removeFirst()
        }
    }

    private func bufferVideo(nals: [Data], timestamp: CMTime, isKeyframe: Bool) {
        guard !nals.isEmpty else { return }
        ring.append(.video(nals: nals, timestamp: timestamp, isKeyframe: isKeyframe))
        let cutoff = CMTimeSubtract(timestamp, CMTime(seconds: preRoll, preferredTimescale: 600))
        trimRing(beforeCutoff: cutoff)
    }

    private func bufferAudio(_ chunk: AudioChunk, timestamp: CMTime) {
        ring.append(.audio(chunk: chunk, timestamp: timestamp))
        let cutoff = CMTimeSubtract(timestamp, CMTime(seconds: preRoll, preferredTimescale: 600))
        trimRing(beforeCutoff: cutoff)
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
        // one, start there and drop the undecodable leading inter frames / earlier audio.
        guard let keyframeIndex = candidates.firstIndex(where: { entry in
            if case .video(_, _, let isKeyframe) = entry { return isKeyframe }
            return false
        }) else { return }

        let startTime = candidates[keyframeIndex].timestamp
        let usable = candidates[keyframeIndex...].filter {
            CMTimeCompare($0.timestamp, startTime) >= 0
        }
        guard !usable.isEmpty else { return }
        guard startWriter(at: startTime, format: format, formatKey: key) else { return }

        for entry in usable {
            switch entry {
            case .video(let nals, let timestamp, let isKeyframe):
                appendToWriter(nals: nals, timestamp: timestamp, isSync: isKeyframe)
            case .audio(let chunk, let timestamp):
                if let writer {
                    appendAudioToWriter(chunk, timestamp: timestamp, writer: writer)
                }
            }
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
            startTime: startTime,
            audio: audioConfig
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

    private func appendAudioToWriter(_ chunk: AudioChunk, timestamp: CMTime, writer: SegmentWriter) {
        guard !disabled else { return }
        guard let sampleBuffer = writer.makeAudioSampleBuffer(chunk, timestamp: writer.normalizedAudioTimestamp(timestamp)) else { return }
        if !writer.appendAudio(sampleBuffer) {
            disabled = true
            endWriter()
        }
    }

    // MARK: - Format description

    private func parameterSetsKey() -> String? {
        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty else { return nil }
        switch videoCodec {
        case .h264:
            return "h264|" + sps.base64EncodedString() + "|" + pps.base64EncodedString()
        case .h265:
            guard let vps, !vps.isEmpty else { return nil }
            return "h265|" + vps.base64EncodedString() + "|" + sps.base64EncodedString() + "|" + pps.base64EncodedString()
        }
    }

    private func ensureFormatDescription() -> (CMVideoFormatDescription, String)? {
        guard let sps, let pps, !sps.isEmpty, !pps.isEmpty, let key = parameterSetsKey() else { return nil }
        if cachedFormatKey == key, let cachedFormat {
            return (cachedFormat, key)
        }

        var format: CMVideoFormatDescription?
        let status: OSStatus
        switch videoCodec {
        case .h264:
            status = sps.withUnsafeBytes { spsRaw in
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
        case .h265:
            guard let vps, !vps.isEmpty else { return nil }
            status = vps.withUnsafeBytes { vpsRaw in
                sps.withUnsafeBytes { spsRaw in
                    pps.withUnsafeBytes { ppsRaw in
                        guard let vpsBase = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                              let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                            return -1
                        }
                        let pointers: [UnsafePointer<UInt8>] = [vpsBase, spsBase, ppsBase]
                        let sizes: [Int] = [vps.count, sps.count, pps.count]
                        return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 3,
                            parameterSetPointers: pointers,
                            parameterSetSizes: sizes,
                            nalUnitHeaderLength: 4,
                            extensions: nil,
                            formatDescriptionOut: &format
                        )
                    }
                }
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

/// One open MP4 file with its `AVAssetWriter`, pass-through video input and optional AAC audio
/// input (PCM from the live decoder is encoded to AAC by AVAssetWriter).
private final class SegmentWriter {
    let url: URL
    let formatDescription: CMVideoFormatDescription
    let formatKey: String
    let startTime: CMTime
    var lastPTS: CMTime?

    private let assetWriter: AVAssetWriter
    private let input: AVAssetWriterInput
    private let audioInput: AVAssetWriterInput?
    private let audioFormatDescription: CMAudioFormatDescription?
    /// Audio-clock offset from the session start, captured from the first audio sample.
    /// Decoded audio timestamps can run far ahead of (or behind) the video clock; writing
    /// them raw inflates the MP4 header duration and breaks playback trimming.
    private var audioClockOffset: CMTime?
    private var isFinished = false

    init?(
        url: URL,
        formatDescription: CMVideoFormatDescription,
        formatKey: String,
        startTime: CMTime,
        audio: (sampleRate: Double, channels: Int)?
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

        var audioInput: AVAssetWriterInput?
        var audioFormat: CMAudioFormatDescription?
        if let audio {
            // 64 kbps is rejected by the AAC encoder for narrow-band mono (e.g. 16 kHz).
            let bitrate = audio.sampleRate <= 16_000 && audio.channels == 1 ? 32_000 : 64_000
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: audio.sampleRate,
                AVNumberOfChannelsKey: audio.channels,
                AVEncoderBitRateKey: bitrate,
            ]
            let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            candidate.expectsMediaDataInRealTime = true
            if assetWriter.canAdd(candidate) {
                assetWriter.add(candidate)
                audioInput = candidate
                audioFormat = Self.makeAudioFormatDescription(sampleRate: audio.sampleRate, channels: audio.channels)
            }
        }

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
        self.audioInput = audioInput
        self.audioFormatDescription = audioFormat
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

    func appendAudio(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard !isFinished, assetWriter.status == .writing, let audioInput else { return false }
        guard audioInput.isReadyForMoreMediaData else { return true }
        return audioInput.append(sampleBuffer)
    }

    /// Audio timestamps so the first sample lands at the session start, preserving the
    /// audio clock's own spacing thereafter.
    func normalizedAudioTimestamp(_ timestamp: CMTime) -> CMTime {
        if audioClockOffset == nil {
            audioClockOffset = CMTimeSubtract(timestamp, startTime)
        }
        guard let shift = audioClockOffset, CMTimeCompare(shift, .zero) != 0 else { return timestamp }
        return CMTimeSubtract(timestamp, shift)
    }

    func makeAudioSampleBuffer(_ chunk: AudioChunk, timestamp: CMTime) -> CMSampleBuffer? {
        guard let audioFormatDescription, let audio = audioConfig else { return nil }
        let channels = min(audio.channels, chunk.channelCount)
        let frames = chunk.frameCount
        guard channels > 0, frames > 0 else { return nil }

        // Interleave the non-interleaved Float32 channel data.
        let byteCount = frames * channels * MemoryLayout<Float>.size
        var pcm = Data(count: byteCount)
        pcm.withUnsafeMutableBytes { destination in
            guard let destinationBase = destination.bindMemory(to: Float.self).baseAddress else { return }
            for channel in 0..<channels {
                chunk.channels[channel].withUnsafeBytes { raw in
                    guard let source = raw.bindMemory(to: Float.self).baseAddress else { return }
                    let count = min(frames, raw.count / MemoryLayout<Float>.size)
                    for frame in 0..<count {
                        destinationBase[frame * channels + channel] = source[frame]
                    }
                }
            }
        }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard blockStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copyStatus: OSStatus = pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(audio.sampleRate)),
            presentationTimeStamp: timestamp,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: audioFormatDescription,
            sampleCount: frames,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }

    private var audioConfig: (sampleRate: Double, channels: Int)? {
        guard let audioFormatDescription else { return nil }
        let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(audioFormatDescription)?.pointee
        guard let asbd else { return nil }
        return (asbd.mSampleRate, Int(asbd.mChannelsPerFrame))
    }

    private static func makeAudioFormatDescription(sampleRate: Double, channels: Int) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: UInt32(4 * channels),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(4 * channels),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &format
        )
        return status == noErr ? format : nil
    }

    /// Marks the inputs finished and waits for `finishWriting` to complete. Idempotent.
    func finish() {
        guard !isFinished else { return }
        isFinished = true

        guard assetWriter.status == .writing else {
            assetWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            return
        }

        input.markAsFinished()
        audioInput?.markAsFinished()
        let semaphore = DispatchSemaphore(value: 0)
        assetWriter.finishWriting {
            semaphore.signal()
        }
        // Allow AVAssetWriter enough time to finalize the movie trailer under heavy system load;
        // timing out too early discards the whole open clip.
        if semaphore.wait(timeout: .now() + 15) == .timedOut {
            assetWriter.cancelWriting()
            try? FileManager.default.removeItem(at: url)
        } else if assetWriter.status != .completed {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
