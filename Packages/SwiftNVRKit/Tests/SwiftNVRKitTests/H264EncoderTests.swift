import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import SwiftNVRKit

// MARK: - Decode helpers

private enum H264EncoderTestError: Error {
    case osStatus(OSStatus)
    case missingFrame
}

private func h264TestMakeFormatDescription(from sets: H264ParameterSets) throws -> CMVideoFormatDescription {
    let units = sets.sps + sets.pps
    var flat: [UInt8] = []
    var sizes: [Int] = []
    for unit in units {
        flat.append(contentsOf: unit)
        sizes.append(unit.count)
    }
    let result: (OSStatus, CMVideoFormatDescription?) = flat.withUnsafeBufferPointer { buffer in
        guard let base = buffer.baseAddress else { return (-1, nil) }
        var pointers: [UnsafePointer<UInt8>] = []
        var offset = 0
        for size in sizes {
            pointers.append(base.advanced(by: offset))
            offset += size
        }
        var description: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: pointers.count,
            parameterSetPointers: pointers,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            formatDescriptionOut: &description
        )
        return (status, description)
    }
    guard result.0 == noErr, let description = result.1 else {
        throw H264EncoderTestError.osStatus(result.0)
    }
    return description
}

private func h264TestMakeSampleBuffer(
    frame: EncodedH264Frame,
    formatDescription: CMVideoFormatDescription
) throws -> CMSampleBuffer {
    let avcc = frame.data
    var blockBuffer: CMBlockBuffer?
    let createStatus = CMBlockBufferCreateWithMemoryBlock(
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
    guard createStatus == kCMBlockBufferNoErr, let blockBuffer else {
        throw H264EncoderTestError.osStatus(createStatus)
    }
    let copyStatus: OSStatus = avcc.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return -1 }
        return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: avcc.count)
    }
    guard copyStatus == kCMBlockBufferNoErr else {
        throw H264EncoderTestError.osStatus(copyStatus)
    }
    var timing = CMSampleTimingInfo(
        duration: frame.duration,
        presentationTimeStamp: frame.presentationTimestamp,
        decodeTimeStamp: .invalid
    )
    var sampleSize = avcc.count
    var sampleBuffer: CMSampleBuffer?
    let status = CMSampleBufferCreateReady(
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
    guard status == noErr, let sampleBuffer else {
        throw H264EncoderTestError.osStatus(status)
    }
    return sampleBuffer
}

private final class H264DecodeProbe: @unchecked Sendable {
    let session: VTDecompressionSession
    private let lock = NSLock()
    private var frames: [CVPixelBuffer] = []
    private var errors: [OSStatus] = []

    init(formatDescription: CMVideoFormatDescription) throws {
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: nil,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw H264EncoderTestError.osStatus(status)
        }
        self.session = session
    }

    deinit {
        VTDecompressionSessionInvalidate(session)
    }

    func decode(_ sampleBuffer: CMSampleBuffer) -> OSStatus {
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil) { [weak self] status, _, imageBuffer, _, _ in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if status == noErr, let imageBuffer {
                self.frames.append(imageBuffer)
            } else if status != noErr {
                self.errors.append(status)
            }
        }
    }

    func waitForFrames() -> [CVPixelBuffer] {
        _ = VTDecompressionSessionWaitForAsynchronousFrames(session)
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    func decodeErrors() -> [OSStatus] {
        lock.lock()
        defer { lock.unlock() }
        return errors
    }
}

private final class H264FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// MARK: - Tests

@Suite(.serialized)
struct H264EncoderTests {
    // MARK: Helpers

    /// Encodes `frameCount` synthetic frames at `width` x `height`, flushes and invalidates.
    private func encodeSyntheticVideo(
        frameCount: Int,
        width: Int = 640,
        height: Int = 360,
        framesPerSecond: Double = 30,
        keyFrameInterval: Int? = 30,
        bitRate: Int = 500_000,
        profile: H264Profile = .high,
        prependParameterSets: Bool = true,
        pixelFormats: [OSType] = [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
    ) throws -> (frames: [EncodedH264Frame], encoder: H264Encoder) {
        let configuration = H264EncoderConfiguration(
            width: width,
            height: height,
            framesPerSecond: framesPerSecond,
            averageBitRate: bitRate,
            keyFrameInterval: keyFrameInterval,
            keyFrameIntervalDuration: 2.0,
            profile: profile,
            prependParameterSetsToKeyFrames: prependParameterSets
        )
        let encoder = try H264Encoder(configuration: configuration)
        var frames: [EncodedH264Frame] = []
        for index in 0..<frameCount {
            let pixelFormat = pixelFormats[index % pixelFormats.count]
            let buffer = hksvMakePixelBuffer(width: width, height: height, pixelFormat: pixelFormat, frameIndex: index)
            let timestamp = CMTime(value: CMTimeValue(index), timescale: CMTimeScale(framesPerSecond))
            frames.append(contentsOf: try encoder.encode(buffer, presentationTimestamp: timestamp))
        }
        frames.append(contentsOf: try encoder.flush())
        return (frames, encoder)
    }

    // MARK: Configuration

    @Test func h264EncoderConfigurationDefaultsAndValidation() throws {
        let defaults = H264EncoderConfiguration(width: 1920, height: 1080)
        #expect(defaults.width == 1920)
        #expect(defaults.height == 1080)
        #expect(defaults.framesPerSecond == 30)
        #expect(defaults.averageBitRate == 2_000_000)
        #expect(defaults.keyFrameInterval == nil)
        #expect(defaults.keyFrameIntervalDuration == 2.0)
        #expect(defaults.profile == .high)
        #expect(defaults.preferHardwareAcceleration)
        #expect(defaults.requireHardwareAcceleration == false)
        #expect(defaults.prependParameterSetsToKeyFrames)
        #expect(defaults.prioritizeEncodingSpeedOverQuality)
        #expect(defaults.validationError == nil)
        #expect(defaults.resolvedKeyFrameInterval == 60)
        #expect(CMTimeCompare(defaults.frameDuration, CMTime(value: 1, timescale: 30)) == 0)

        // Explicit frame interval overrides the duration-derived one.
        var configured = defaults
        configured.keyFrameInterval = 24
        #expect(configured.resolvedKeyFrameInterval == 24)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: 4).resolvedKeyFrameInterval == 120)

        // Profiles map to the matching VideoToolbox constants and cover all cases.
        #expect(H264Profile.allCases == [.baseline, .main, .high])
        #expect(H264Profile.baseline.vtValue == kVTProfileLevel_H264_Baseline_AutoLevel)
        #expect(H264Profile.main.vtValue == kVTProfileLevel_H264_Main_AutoLevel)
        #expect(H264Profile.high.vtValue == kVTProfileLevel_H264_High_AutoLevel)
        #expect(H264Profile(rawValue: "high") == .high)

        // Invalid configurations report a validation error.
        #expect(H264EncoderConfiguration(width: 13, height: 1080).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1081).validationError != nil)
        #expect(H264EncoderConfiguration(width: 8, height: 16).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, framesPerSecond: 0).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, framesPerSecond: -30).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, framesPerSecond: 241).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, framesPerSecond: .nan).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, averageBitRate: 0).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, averageBitRate: 200_000_001).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: 0).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: -1).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: .infinity).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, keyFrameInterval: 0).validationError != nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, framesPerSecond: 240).validationError == nil)
        #expect(H264EncoderConfiguration(width: 1920, height: 1080, averageBitRate: 200_000_000).validationError == nil)

        // Invalid configurations are rejected by the initializer.
        #expect(throws: H264EncoderError.self) {
            _ = try H264Encoder(configuration: H264EncoderConfiguration(width: 1919, height: 1080))
        }
        #expect(throws: H264EncoderError.self) {
            _ = try H264Encoder(configuration: H264EncoderConfiguration(width: 1920, height: 1080, averageBitRate: 0))
        }
    }

    // MARK: Availability

    @Test func h264EncoderAvailabilityAndHardware() throws {
        #expect(H264Encoder.isH264EncodingAvailable(width: 640, height: 360))
        #expect(H264Encoder.isH264EncodingAvailable(width: 1920, height: 1080))

        let configuration = H264EncoderConfiguration(
            width: 640,
            height: 360,
            framesPerSecond: 30,
            averageBitRate: 500_000
        )
        let encoder = try H264Encoder(configuration: configuration)
        defer { encoder.invalidate() }
        #expect(encoder.parameterSets == nil)
        #expect(encoder.frameCounts.submitted == 0)
        #expect(encoder.frameCounts.emitted == 0)
        #expect(encoder.isInvalidated == false)

        let hardwareAvailable = H264Encoder.isHardwareH264EncodingAvailable(width: 640, height: 360)
        if hardwareAvailable {
            #expect(encoder.isHardwareAccelerated)
            var required = configuration
            required.requireHardwareAcceleration = true
            let hardwareEncoder = try H264Encoder(configuration: required)
            #expect(hardwareEncoder.isHardwareAccelerated)
            hardwareEncoder.invalidate()
        } else {
            // Software fallback must still produce a usable encoder when hardware is unavailable.
            #expect(!encoder.isHardwareAccelerated)
        }
    }

    @Test func h264EncoderUpdatesRuntimeRateSettings() throws {
        let encoder = try H264Encoder(configuration: H264EncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 500_000
        ))
        defer { encoder.invalidate() }
        #expect(encoder.expectedFrameRate == 30)
        #expect(encoder.activeAverageBitRate == 500_000)
        #expect(encoder.setExpectedFrameRate(25))
        #expect(encoder.expectedFrameRate == 25)
        #expect(!encoder.setExpectedFrameRate(0))
        #expect(!encoder.setExpectedFrameRate(.nan))
        #expect(encoder.setAverageBitRate(1_000_000))
        #expect(encoder.activeAverageBitRate == 1_000_000)
        #expect(!encoder.setAverageBitRate(0))

        let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: 0)
        _ = try encoder.encode(buffer, presentationTimestamp: .zero)
        let frames = try encoder.flush()
        #expect(!frames.isEmpty)
        encoder.invalidate()
        #expect(!encoder.setAverageBitRate(900_000))
        #expect(!encoder.setExpectedFrameRate(24))
    }

    // MARK: Encoding

    @Test func h264EncoderProducesValidAVCCFrames() throws {
        let frameCount = 12
        let encoded = try encodeSyntheticVideo(frameCount: frameCount, keyFrameInterval: 6)
        let frames = encoded.frames
        let encoder = encoded.encoder
        defer { encoder.invalidate() }
        #expect(frames.count == frameCount)

        // SPS/PPS are available out-of-band for avcC and the decoder format description.
        let parameterSets = try #require(encoder.parameterSets)
        #expect(parameterSets.isValid)
        #expect(parameterSets == frames.first?.parameterSets)
        #expect(parameterSets.sps.allSatisfy { ($0.first ?? 0) & 0x1F == 7 })
        #expect(parameterSets.pps.allSatisfy { ($0.first ?? 0) & 0x1F == 8 })
        let formatDescription = try h264TestMakeFormatDescription(from: parameterSets)
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        #expect(dimensions.width == 640)
        #expect(dimensions.height == 360)

        // First frame is a keyframe, then one keyframe every 6 frames (frames 0 and 6).
        #expect(frames[0].isSyncSample)
        #expect(frames[0].isKeyframe)
        #expect(frames[0].containsParameterSets)
        for index in 1..<frameCount {
            #expect(frames[index].isSyncSample == (index == 6))
            #expect(frames[index].containsParameterSets == (index == 6))
        }

        var previousTimestamp: CMTime?
        for (index, frame) in frames.enumerated() {
            #expect(!frame.data.isEmpty)
            #expect(!frame.nalUnits.isEmpty)
            #expect(frame.byteCount == frame.data.count)
            #expect(frame.parameterSets == parameterSets)

            // AVCC framing matches `nalUnits` exactly and parses back cleanly.
            #expect(MP4NALUnits.lengthPrefixedData(from: frame.nalUnits) == frame.data)
            #expect(MP4NALUnits.splitLengthPrefixed(frame.data) == frame.nalUnits)

            // Timestamps echo the input PTSs, strictly monotonic, with positive durations.
            #expect(frame.presentationTimestamp == CMTime(value: CMTimeValue(index), timescale: 30))
            #expect(frame.duration.isValid && frame.duration.isNumeric)
            #expect(CMTimeCompare(frame.duration, .zero) > 0)
            if let previousTimestamp {
                #expect(CMTimeCompare(previousTimestamp, frame.presentationTimestamp) < 0)
            }
            previousTimestamp = frame.presentationTimestamp

            let types = frame.nalUnits.compactMap { $0.first.map { Int($0 & 0x1F) } }
            if frame.isSyncSample {
                // Parameter sets precede the IDR slice, and the access unit contains NAL type 5.
                #expect(Array(types.prefix(2)) == [7, 8])
                #expect(types.contains(5))
            } else {
                #expect(!types.contains(5))
                #expect(!types.contains(7))
                #expect(!types.contains(8))
                #expect(types.contains(1))
            }
        }

        #expect(encoder.frameCounts == (submitted: frameCount, emitted: frameCount))
    }

    @Test func h264EncoderPreservesTimestampsAndCustomDurations() throws {
        let encoder = try H264Encoder(configuration: H264EncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 30
        ))
        defer { encoder.invalidate() }
        var frames: [EncodedH264Frame] = []
        let timescale: CMTimeScale = 90_000
        let duration = CMTime(value: 3_000, timescale: timescale)
        // Non-zero-based, slightly jittered PTSs must be preserved verbatim.
        let timestamps = [9_000, 12_100, 15_000, 18_050, 21_000].map { CMTime(value: CMTimeValue($0), timescale: timescale) }
        for (index, timestamp) in timestamps.enumerated() {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            frames.append(contentsOf: try encoder.encode(buffer, presentationTimestamp: timestamp, duration: duration))
        }
        frames.append(contentsOf: try encoder.flush())
        #expect(frames.map(\.presentationTimestamp) == timestamps)
        for (earlier, later) in zip(frames, frames.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimestamp, later.presentationTimestamp) < 0)
        }
        #expect(frames.allSatisfy { $0.duration.isValid && $0.duration.isNumeric && CMTimeCompare($0.duration, .zero) > 0 })
        #expect(frames.first?.isSyncSample == true)
        #expect(frames.dropFirst().allSatisfy { !$0.isSyncSample })
    }

    @Test func h264EncoderForceKeyFrameFlushAndInvalidate() throws {
        let encoder = try H264Encoder(configuration: H264EncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 300,
            keyFrameIntervalDuration: 10
        ))

        func encodeFrame(_ index: Int, force: Bool = false) throws -> [EncodedH264Frame] {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            return try encoder.encode(
                buffer,
                presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30),
                forceKeyFrame: force
            )
        }

        // Output can be buffered by VideoToolbox, so inspect after an explicit flush; frames must
        // still arrive complete and in submission order.
        var outputs: [EncodedH264Frame] = []
        for index in 0..<4 {
            outputs.append(contentsOf: try encodeFrame(index))
        }
        #expect(outputs.count <= 4)

        encoder.forceKeyFrame() // frame 4 must be a sync sample
        outputs.append(contentsOf: try encodeFrame(4))
        outputs.append(contentsOf: try encodeFrame(5))
        outputs.append(contentsOf: try encodeFrame(6, force: true)) // per-call request: frame 6 sync
        outputs.append(contentsOf: try encoder.flush())
        #expect(outputs.count == 7)
        #expect(outputs.map(\.isSyncSample) == [true, false, false, false, true, false, true])
        for (index, frame) in outputs.enumerated() {
            #expect(frame.presentationTimestamp == CMTime(value: CMTimeValue(index), timescale: 30))
        }

        // Forced sync samples carry SPS/PPS followed by an IDR slice (NAL type 5).
        for index in [0, 4, 6] {
            let frame = outputs[index]
            let types = frame.nalUnits.compactMap { $0.first.map { Int($0 & 0x1F) } }
            #expect(Array(types.prefix(2)) == [7, 8])
            #expect(types.contains(5))
            #expect(frame.containsParameterSets)
            #expect(frame.data == MP4NALUnits.lengthPrefixedData(from: frame.nalUnits))
        }

        // A flush leaves the encoder usable, and the next submitted frame is forced to be a keyframe.
        outputs.append(contentsOf: try encodeFrame(7))
        outputs.append(contentsOf: try encoder.flush())
        #expect(outputs.count == 8)
        #expect(outputs.last?.isSyncSample == true)
        #expect(outputs.last?.nalUnits.contains { ($0.first ?? 0) & 0x1F == 5 } == true)
        for (earlier, later) in zip(outputs, outputs.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimestamp, later.presentationTimestamp) < 0)
        }
        #expect(encoder.frameCounts == (submitted: 8, emitted: 8))
        // Flushing an empty encoder returns no frames.
        #expect(try encoder.flush().isEmpty)

        encoder.invalidate()
        encoder.invalidate()
        #expect(encoder.isInvalidated)
        encoder.forceKeyFrame() // no-op after invalidation
        #expect(try encoder.flush().isEmpty)
        let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: 99)
        #expect(throws: H264EncoderError.encoderInvalidated) {
            _ = try encoder.encode(buffer, presentationTimestamp: CMTime(value: 99, timescale: 30))
        }
    }

    @Test func h264EncoderCanOmitInBandParameterSets() throws {
        let configuration = H264EncoderConfiguration(
            width: 640,
            height: 360,
            framesPerSecond: 30,
            averageBitRate: 500_000,
            keyFrameInterval: 30,
            prependParameterSetsToKeyFrames: false
        )
        let encoder = try H264Encoder(configuration: configuration)
        defer { encoder.invalidate() }
        var frames: [EncodedH264Frame] = []
        for index in 0..<3 {
            let buffer = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: index)
            frames.append(contentsOf: try encoder.encode(
                buffer,
                presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30)
            ))
        }
        frames.append(contentsOf: try encoder.flush())
        #expect(frames.count == 3)
        let keyframe = try #require(frames.first)
        #expect(keyframe.isSyncSample)
        #expect(keyframe.containsParameterSets == false)
        let types = keyframe.nalUnits.compactMap { $0.first.map { Int($0 & 0x1F) } }
        #expect(!types.contains(7) && !types.contains(8))
        #expect(types.contains(5))
        // Parameter sets are still available out-of-band for avcC and the format description.
        #expect(keyframe.parameterSets == encoder.parameterSets)
        #expect(keyframe.parameterSets?.isValid == true)
        #expect(frames.dropFirst().allSatisfy { !$0.isSyncSample && !$0.containsParameterSets })
    }

    @Test func h264EncoderEncodesAllProfiles() throws {
        for profile in H264Profile.allCases {
            let encoded = try encodeSyntheticVideo(
                frameCount: 6,
                width: 640,
                height: 360,
                keyFrameInterval: 30,
                bitRate: 500_000,
                profile: profile,
                pixelFormats: [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            )
            encoded.encoder.invalidate()
            #expect(encoded.frames.count == 6, "Profile \(profile.rawValue) did not produce all frames")
            #expect(encoded.frames.first?.isSyncSample == true)
            #expect(encoded.frames.allSatisfy { !$0.data.isEmpty })
            // The SPS signals the requested profile_idc (66 Baseline, 77 Main, 100 High) in its
            // second byte, directly after the NAL unit header.
            let sps = try #require(encoded.frames.first?.parameterSets?.sps.first)
            let expectedProfileIDC: UInt8 = switch profile {
            case .baseline: 66
            case .main: 77
            case .high: 100
            }
            #expect(sps.count > 3)
            if sps.count > 3 {
                #expect(sps[sps.startIndex + 1] == expectedProfileIDC)
            }
        }
    }

    @Test func h264EncoderAccepts420fAnd420vPixelBuffers() throws {
        for pixelFormat in [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] {
            let encoder = try H264Encoder(configuration: H264EncoderConfiguration(
                width: 320,
                height: 180,
                framesPerSecond: 30,
                averageBitRate: 300_000,
                keyFrameInterval: 15
            ))
            var frames: [EncodedH264Frame] = []
            for index in 0..<5 {
                let buffer = hksvMakePixelBuffer(width: 320, height: 180, pixelFormat: pixelFormat, frameIndex: index)
                frames.append(contentsOf: try encoder.encode(
                    buffer,
                    presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30)
                ))
            }
            frames.append(contentsOf: try encoder.flush())
            encoder.invalidate()
            #expect(frames.count == 5)
            #expect(frames.first?.isSyncSample == true)
            #expect(frames.allSatisfy { !$0.data.isEmpty })
            let parameterSets = try #require(frames.first?.parameterSets)
            #expect(parameterSets.isValid)
            let description = try h264TestMakeFormatDescription(from: parameterSets)
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            #expect(dimensions.width == 320)
            #expect(dimensions.height == 180)
        }
    }

    @Test func h264EncoderValidatesInputAndConfiguration() throws {
        let encoder = try H264Encoder(configuration: H264EncoderConfiguration(width: 320, height: 180))
        defer { encoder.invalidate() }

        let wrongSize = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: 0)
        #expect(throws: H264EncoderError.pixelBufferDimensionMismatch(
            expectedWidth: 320,
            expectedHeight: 180,
            actualWidth: 640,
            actualHeight: 360
        )) {
            _ = try encoder.encode(wrongSize, presentationTimestamp: .zero)
        }

        let good = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: 0)
        #expect(throws: H264EncoderError.invalidTimestamp) {
            _ = try encoder.encode(good, presentationTimestamp: .invalid)
        }
        #expect(throws: H264EncoderError.invalidDuration) {
            _ = try encoder.encode(good, presentationTimestamp: .zero, duration: .zero)
        }
        #expect(throws: H264EncoderError.invalidDuration) {
            _ = try encoder.encode(good, presentationTimestamp: .zero, duration: CMTime(seconds: -1, preferredTimescale: 30))
        }
        let argb = hksvMakePixelBuffer(width: 320, height: 180, pixelFormat: kCVPixelFormatType_32ARGB, frameIndex: 0)
        #expect(throws: H264EncoderError.unsupportedPixelBufferFormat(kCVPixelFormatType_32ARGB)) {
            _ = try encoder.encode(argb, presentationTimestamp: .zero)
        }
        #expect(encoder.frameCounts == (submitted: 0, emitted: 0))
        #expect(encoder.parameterSets == nil)
    }

    // MARK: NAL parsing

    @Test func h264EncoderParsesAVCCAndAnnexBFraming() throws {
        // A single NAL unit 300 bytes long has an AVCC length prefix of 00 00 01 2C, which starts
        // with bytes that look like a 3-byte Annex-B start code and must not be misparsed.
        let payload = Data([0x65] + [UInt8](repeating: 0xAB, count: 299))
        let avcc = MP4NALUnits.lengthPrefixedData(from: [payload])
        #expect(Array(avcc.prefix(4)) == [0x00, 0x00, 0x01, 0x2C])
        #expect(try H264Encoder.parseNALUnits(from: avcc) == [payload])

        // Two length-prefixed NAL units, the first 256 bytes long (prefix 00 00 01 00).
        let first = Data([0x65] + [UInt8](repeating: 0x11, count: 255))
        let second = Data([0x41, 0x9A, 0x22])
        let twoUnits = MP4NALUnits.lengthPrefixedData(from: [first, second])
        #expect(Array(twoUnits.prefix(4)) == [0x00, 0x00, 0x01, 0x00])
        #expect(try H264Encoder.parseNALUnits(from: twoUnits) == [first, second])

        // Annex-B output (4-byte and 3-byte start codes) is accepted defensively.
        let sps = Data([0x67, 0x64, 0x00, 0x1F])
        let pps = Data([0x68, 0xEE, 0x3C, 0x80])
        let idr = Data([0x65, 0x88, 0x84, 0x21])
        let annexB = MP4NALUnits.annexBData(from: [sps, pps, idr])
        #expect(try H264Encoder.parseNALUnits(from: annexB) == [sps, pps, idr])
        var threeByte = Data([0, 0, 1])
        threeByte.append(idr)
        threeByte.append(contentsOf: [0, 0, 1])
        threeByte.append(sps)
        #expect(try H264Encoder.parseNALUnits(from: threeByte) == [idr, sps])

        // Malformed data and empty input.
        #expect(try H264Encoder.parseNALUnits(from: Data()) == [])
        #expect(throws: H264EncoderError.malformedEncodedData) {
            _ = try H264Encoder.parseNALUnits(from: Data([0x00, 0x00, 0x00, 0x10, 0x65, 0x01]))
        }
        #expect(throws: H264EncoderError.malformedEncodedData) {
            _ = try H264Encoder.parseNALUnits(from: Data([0x12, 0x34, 0x56]))
        }
    }

    // MARK: Decode round trip

    @Test func h264EncoderOutputDecodesWithVideoToolbox() throws {
        let frameCount = 12
        let encoded = try encodeSyntheticVideo(
            frameCount: frameCount,
            width: 640,
            height: 360,
            framesPerSecond: 30,
            keyFrameInterval: 30,
            bitRate: 800_000
        )
        let encoder = encoded.encoder
        defer { encoder.invalidate() }
        #expect(encoded.frames.count == frameCount)
        // The first frame is the only sync sample for this stream.
        #expect(encoded.frames.first?.isSyncSample == true)
        #expect(encoded.frames.dropFirst().allSatisfy { !$0.isSyncSample })

        let parameterSets = try #require(encoder.parameterSets)
        let formatDescription = try h264TestMakeFormatDescription(from: parameterSets)
        let probe = try H264DecodeProbe(formatDescription: formatDescription)
        for (index, frame) in encoded.frames.enumerated() {
            let sampleBuffer = try h264TestMakeSampleBuffer(frame: frame, formatDescription: formatDescription)
            let status = probe.decode(sampleBuffer)
            #expect(status == noErr, "Decode call \(index) failed with status \(status)")
        }
        let decoded = probe.waitForFrames()
        #expect(probe.decodeErrors().isEmpty, "Decoder reported errors: \(probe.decodeErrors())")
        #expect(decoded.count >= 10, "Expected at least 10 decoded frames, got \(decoded.count)")
        #expect(decoded.count <= frameCount)
        for buffer in decoded {
            #expect(CVPixelBufferGetWidth(buffer) == 640)
            #expect(CVPixelBufferGetHeight(buffer) == 360)
        }
    }

    @Test func h264Encoder1080pHighProfileRoundTrip() throws {
        // Classic HKSV target: 1920x1080, High profile, 30 fps, real-time hardware encode.
        let frameCount = 6
        let encoded = try encodeSyntheticVideo(
            frameCount: frameCount,
            width: 1920,
            height: 1080,
            framesPerSecond: 30,
            keyFrameInterval: 30,
            bitRate: 4_000_000,
            profile: .high
        )
        let encoder = encoded.encoder
        defer { encoder.invalidate() }
        #expect(encoded.frames.count == frameCount)
        #expect(encoded.frames.first?.isSyncSample == true)
        let keyframe = try #require(encoded.frames.first)
        let parameterSets = try #require(keyframe.parameterSets)
        #expect(parameterSets.isValid)
        let formatDescription = try h264TestMakeFormatDescription(from: parameterSets)
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        #expect(dimensions.width == 1920)
        #expect(dimensions.height == 1080)

        let probe = try H264DecodeProbe(formatDescription: formatDescription)
        for frame in encoded.frames {
            let sampleBuffer = try h264TestMakeSampleBuffer(frame: frame, formatDescription: formatDescription)
            let status = probe.decode(sampleBuffer)
            #expect(status == noErr)
        }
        let decoded = probe.waitForFrames()
        #expect(probe.decodeErrors().isEmpty)
        #expect(decoded.count >= frameCount - 1)
        if let first = decoded.first {
            #expect(CVPixelBufferGetWidth(first) == 1920)
            #expect(CVPixelBufferGetHeight(first) == 1080)
        }
    }

    // MARK: Thread safety

    @Test func h264EncoderIsThreadSafe() throws {
        let encoder = try H264Encoder(configuration: H264EncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 60
        ))
        let finished = H264FlagBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            while !finished.get() {
                encoder.forceKeyFrame()
                _ = encoder.parameterSets
                _ = encoder.frameCounts
                _ = encoder.isInvalidated
                Thread.sleep(forTimeInterval: 0.0002)
            }
        }

        var outputs: [EncodedH264Frame] = []
        for index in 0..<30 {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            outputs.append(contentsOf: try encoder.encode(
                buffer,
                presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30)
            ))
        }
        finished.set()
        group.wait()
        outputs.append(contentsOf: try encoder.flush())
        encoder.invalidate()

        #expect(outputs.count == 30)
        #expect(encoder.frameCounts == (submitted: 30, emitted: 30))
        for (earlier, later) in zip(outputs, outputs.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimestamp, later.presentationTimestamp) < 0)
        }
        // Parameter sets remain reachable on every emitted frame, and every sync sample carries
        // them in-band ahead of an IDR slice.
        for frame in outputs {
            #expect(frame.parameterSets?.isValid == true)
            if frame.isSyncSample {
                let types = frame.nalUnits.compactMap { $0.first.map { Int($0 & 0x1F) } }
                #expect(Array(types.prefix(2)) == [7, 8])
                #expect(types.contains(5))
            }
        }
        // Because the background thread continuously requests keyframes, at least one frame
        // beyond the first must be a sync sample.
        #expect(outputs.dropFirst().contains { $0.isSyncSample })
    }
}
