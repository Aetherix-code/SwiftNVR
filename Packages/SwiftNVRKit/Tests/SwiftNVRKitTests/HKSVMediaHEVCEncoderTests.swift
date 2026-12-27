import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import SwiftNVRKit

// MARK: - Decode helpers

private enum HKSVMediaTestError: Error {
    case osStatus(OSStatus)
}

private final class HEVCDecodeProbe: @unchecked Sendable {
    let session: VTDecompressionSession
    private let lock = NSLock()
    private var frames: [CVPixelBuffer] = []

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
            throw HKSVMediaTestError.osStatus(status)
        }
        self.session = session
    }

    deinit {
        VTDecompressionSessionInvalidate(session)
    }

    func decode(_ sampleBuffer: CMSampleBuffer) -> OSStatus {
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil) { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer, let self else { return }
            self.lock.lock()
            self.frames.append(imageBuffer)
            self.lock.unlock()
        }
    }

    func waitForFrames() -> [CVPixelBuffer] {
        _ = VTDecompressionSessionWaitForAsynchronousFrames(session)
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

private func makeHEVCSampleBuffer(
    frame: EncodedHEVCFrame,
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
        throw HKSVMediaTestError.osStatus(createStatus)
    }
    let copyStatus: OSStatus = avcc.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return -1 }
        return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: avcc.count)
    }
    guard copyStatus == kCMBlockBufferNoErr else {
        throw HKSVMediaTestError.osStatus(copyStatus)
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
        throw HKSVMediaTestError.osStatus(status)
    }
    return sampleBuffer
}

private final class FlagBox: @unchecked Sendable {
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

extension HKSVMediaTests {
    // MARK: - Tests

    @Test func hevcEncoderAvailabilityAndHardware() throws {
        #expect(HEVCEncoder.isHEVCEncodingAvailable(width: 640, height: 360))
        #expect(HEVCEncoder.isHEVCEncodingAvailable(width: 1920, height: 1080))

        let configuration = HEVCEncoderConfiguration(
            width: 640,
            height: 360,
            framesPerSecond: 30,
            averageBitRate: 500_000
        )
        let encoder = try HEVCEncoder(configuration: configuration)
        defer { encoder.invalidate() }
        #expect(encoder.parameterSets == nil)
        #expect(encoder.formatDescription == nil)
        #expect(encoder.frameCounts.submitted == 0)

        let hardwareAvailable = HEVCEncoder.isHardwareHEVCEncodingAvailable(width: 640, height: 360)
        if hardwareAvailable {
            #expect(encoder.isHardwareAccelerated)
            var required = configuration
            required.requireHardwareAcceleration = true
            let hardwareEncoder = try HEVCEncoder(configuration: required)
            #expect(hardwareEncoder.isHardwareAccelerated)
            hardwareEncoder.invalidate()
        } else {
            // Software fallback must still produce a usable encoder when hardware is unavailable.
            #expect(!encoder.isHardwareAccelerated)
        }
    }

    @Test func hevcEncoderProducesValidFrames() throws {
        let frameCount = 12
        let encoded = try hksvEncodeTestHEVC(frameCount: frameCount, keyFrameInterval: 6)
        let frames = encoded.frames
        #expect(frames.count == frameCount)

        // First frame is a keyframe, then one keyframe every 6 frames (frames 0 and 6).
        #expect(frames[0].isSyncSample)
        #expect(frames[0].isKeyframe)
        #expect(frames[0].containsParameterSets)
        for index in 1..<frameCount {
            #expect(frames[index].isSyncSample == (index == 6))
            #expect(frames[index].containsParameterSets == (index == 6))
        }

        let formatDimensions = CMVideoFormatDescriptionGetDimensions(encoded.formatDescription)
        #expect(formatDimensions.width == 640)
        #expect(formatDimensions.height == 360)

        // Parameter sets are extracted from the deterministic format description.
        let extracted = try HEVCParameterSets(formatDescription: encoded.formatDescription)
        #expect(extracted == encoded.parameterSets)
        #expect(extracted.isValid)
        #expect((extracted.vps.first ?? 0) >> 1 & 0x3F == 32)
        #expect((extracted.sps.first ?? 0) >> 1 & 0x3F == 33)
        #expect((extracted.pps.first ?? 0) >> 1 & 0x3F == 34)

        var previousTimestamp: CMTime?
        for (index, frame) in frames.enumerated() {
            #expect(!frame.data.isEmpty)
            #expect(!frame.nalUnits.isEmpty)
            #expect(frame.byteCount == frame.data.count)
            #expect(frame.parameterSets == encoded.parameterSets)

            // AVCC framing matches `nalUnits` exactly.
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

            // Every frame carries a deterministic format description of the configured size.
            let description = try #require(frame.formatDescription)
            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            #expect(dimensions.width == 640)
            #expect(dimensions.height == 360)

            let types = frame.nalUnits.compactMap { $0.first.map(HEVCParameterSets.nalUnitType) }
            if frame.isSyncSample {
                #expect(Array(types.prefix(3)) == [32, 33, 34])
            } else {
                #expect(!types.contains(32))
                #expect(!types.contains(33))
                #expect(!types.contains(34))
                #expect(types.contains(1))
            }
        }
    }

    @Test func hevcEncoderForceKeyFrameFlushAndInvalidate() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 300,
            keyFrameIntervalDuration: 10
        ))

        func encodeFrame(_ index: Int, force: Bool = false) throws -> [EncodedHEVCFrame] {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            return try encoder.encode(
                buffer,
                presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30),
                forceKeyFrame: force
            )
        }

        // VideoToolbox may hold back a few frames at this size (observed up to 4 frames of output
        // latency for 320x180), so outputs are inspected after an explicit flush; frames must still
        // arrive complete and in submission order.
        var outputs: [EncodedHEVCFrame] = []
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

        // A flush leaves the encoder usable, and the next submitted frame is forced to be a keyframe.
        outputs.append(contentsOf: try encodeFrame(7))
        outputs.append(contentsOf: try encoder.flush())
        #expect(outputs.count == 8)
        #expect(outputs.last?.isSyncSample == true)
        for (index, frame) in outputs.enumerated() {
            #expect(frame.presentationTimestamp == CMTime(value: CMTimeValue(index), timescale: 30))
        }
        for (earlier, later) in zip(outputs, outputs.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimestamp, later.presentationTimestamp) < 0)
        }
        #expect(encoder.frameCounts.submitted == 8)
        #expect(encoder.frameCounts.emitted == 8)

        encoder.invalidate()
        encoder.invalidate()
        #expect(encoder.isInvalidated)
        encoder.forceKeyFrame() // no-op after invalidation
        #expect(try encoder.flush().isEmpty)
        let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: 99)
        #expect(throws: HEVCEncoderError.encoderInvalidated) {
            _ = try encoder.encode(buffer, presentationTimestamp: CMTime(value: 99, timescale: 30))
        }
    }

    @Test func hevcEncoderAccepts420fAnd420vPixelBuffers() throws {
        for pixelFormat in [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange] {
            let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
                width: 320,
                height: 180,
                framesPerSecond: 30,
                averageBitRate: 300_000,
                keyFrameInterval: 15
            ))
            var frames: [EncodedHEVCFrame] = []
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
            if let description = frames.first?.formatDescription {
                let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                #expect(dimensions.width == 320)
                #expect(dimensions.height == 180)
            } else {
                Issue.record("Missing format description for pixel format \(pixelFormat)")
            }
        }
    }

    @Test func hevcEncoderValidatesInputAndConfiguration() throws {
        #expect(throws: HEVCEncoderError.self) {
            _ = try HEVCEncoder(configuration: HEVCEncoderConfiguration(width: 13, height: 180))
        }
        #expect(throws: HEVCEncoderError.self) {
            _ = try HEVCEncoder(configuration: HEVCEncoderConfiguration(width: 320, height: 180, framesPerSecond: 0))
        }
        #expect(throws: HEVCEncoderError.self) {
            _ = try HEVCEncoder(configuration: HEVCEncoderConfiguration(width: 320, height: 180, averageBitRate: 0))
        }

        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(width: 320, height: 180))
        defer { encoder.invalidate() }

        let wrongSize = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: 0)
        #expect(throws: HEVCEncoderError.pixelBufferDimensionMismatch(
            expectedWidth: 320,
            expectedHeight: 180,
            actualWidth: 640,
            actualHeight: 360
        )) {
            _ = try encoder.encode(wrongSize, presentationTimestamp: .zero)
        }

        let good = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: 0)
        #expect(throws: HEVCEncoderError.invalidTimestamp) {
            _ = try encoder.encode(good, presentationTimestamp: .invalid)
        }
        #expect(throws: HEVCEncoderError.invalidDuration) {
            _ = try encoder.encode(good, presentationTimestamp: .zero, duration: .zero)
        }
        let argb = hksvMakePixelBuffer(width: 320, height: 180, pixelFormat: kCVPixelFormatType_32ARGB, frameIndex: 0)
        #expect(throws: HEVCEncoderError.unsupportedPixelBufferFormat(kCVPixelFormatType_32ARGB)) {
            _ = try encoder.encode(argb, presentationTimestamp: .zero)
        }
        #expect(encoder.frameCounts.submitted == 0)
    }

    @Test func hevcEncoderOutputDecodesWithVideoToolbox() throws {
        let encoded = try hksvEncodeTestHEVC(frameCount: 8, keyFrameInterval: 8)
        let probe = try HEVCDecodeProbe(formatDescription: encoded.formatDescription)

        // Feed the keyframe and following delta frames; at least the IDR must decode back to a
        // 640x360 pixel buffer through VideoToolbox.
        for (index, frame) in encoded.frames.prefix(4).enumerated() {
            let sampleBuffer = try makeHEVCSampleBuffer(frame: frame, formatDescription: encoded.formatDescription)
            let status = probe.decode(sampleBuffer)
            #expect(status == noErr, "Decode call \(index) failed with status \(status)")
        }
        let decoded = probe.waitForFrames()
        #expect(decoded.count >= 1)
        #expect(decoded.count <= 4)
        if let first = decoded.first {
            #expect(CVPixelBufferGetWidth(first) == 640)
            #expect(CVPixelBufferGetHeight(first) == 360)
        }
    }

    @Test func hevcEncoderIsThreadSafe() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 60
        ))
        let finished = FlagBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { group.leave() }
            while !finished.get() {
                encoder.forceKeyFrame()
                _ = encoder.parameterSets
                _ = encoder.formatDescription
                _ = encoder.frameCounts
                Thread.sleep(forTimeInterval: 0.0002)
            }
        }

        var outputs: [EncodedHEVCFrame] = []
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
        #expect(encoder.frameCounts.submitted == 30)
        #expect(encoder.frameCounts.emitted == 30)
        for (earlier, later) in zip(outputs, outputs.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimestamp, later.presentationTimestamp) < 0)
        }
    }

    @Test func hevcEncoderCanOmitInBandParameterSets() throws {
        let configuration = HEVCEncoderConfiguration(
            width: 640,
            height: 360,
            framesPerSecond: 30,
            averageBitRate: 500_000,
            keyFrameInterval: 30,
            prependParameterSetsToKeyFrames: false
        )
        let encoder = try HEVCEncoder(configuration: configuration)
        var frames: [EncodedHEVCFrame] = []
        for index in 0..<3 {
            let buffer = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: index)
            frames.append(contentsOf: try encoder.encode(
                buffer,
                presentationTimestamp: CMTime(value: CMTimeValue(index), timescale: 30)
            ))
        }
        frames.append(contentsOf: try encoder.flush())
        encoder.invalidate()

        #expect(frames.count == 3)
        let keyframe = try #require(frames.first)
        #expect(keyframe.isSyncSample)
        #expect(keyframe.containsParameterSets == false)
        let types = keyframe.nalUnits.compactMap { $0.first.map(HEVCParameterSets.nalUnitType) }
        #expect(!types.contains(32) && !types.contains(33) && !types.contains(34))
        // Parameter sets are still available out-of-band for hvcC and the format description.
        #expect(keyframe.parameterSets == encoder.parameterSets)
        #expect(keyframe.parameterSets?.isValid == true)
        #expect(keyframe.formatDescription != nil)
        let extracted = try HEVCParameterSets(formatDescription: try #require(keyframe.formatDescription))
        #expect(extracted == keyframe.parameterSets)
        #expect(frames.dropFirst().allSatisfy { !$0.isSyncSample && !$0.containsParameterSets })
    }
}
