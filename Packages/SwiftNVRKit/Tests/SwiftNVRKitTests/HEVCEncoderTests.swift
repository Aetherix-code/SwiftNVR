import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import SwiftNVRKit

// MARK: - HEVC NAL helpers (test-local)
//
// NOTE: `HEVCParameterSets.init(nalUnits: [Data])` does not exist yet (it is being added
// by a parallel task and this file must not edit HEVCParameterSets.swift). These helpers
// parse VPS/SPS/PPS directly from raw NAL units instead, mirroring the 32/33/34
// classification used by `FragmentedMP4Muxer` and `HEVCEncoder`. When the initializer
// lands, the parameter-set assertions below should be re-checked against it.

private func hevcTestNALUnitType(_ nal: Data) -> Int? {
    nal.first.map { Int(($0 >> 1) & 0x3F) }
}

private func hevcTestParameterSets(from nalUnits: [Data]) -> HEVCParameterSets? {
    var vps: Data?
    var sps: Data?
    var pps: Data?
    for nal in nalUnits {
        switch hevcTestNALUnitType(nal) {
        case 32 where vps == nil: vps = nal
        case 33 where sps == nil: sps = nal
        case 34 where pps == nil: pps = nal
        default: break
        }
    }
    guard let vps, let sps, let pps else { return nil }
    return HEVCParameterSets(vps: vps, sps: sps, pps: pps)
}

private final class HEVCFlagBox: @unchecked Sendable {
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
struct HEVCEncoderTests {
    // MARK: Helpers

    /// Encodes `frameCount` synthetic frames at `width` x `height`, flushes, and returns
    /// the frames plus the (still usable) encoder.
    private func encodeSyntheticVideo(
        frameCount: Int,
        width: Int = 640,
        height: Int = 360,
        framesPerSecond: Double = 30,
        keyFrameInterval: Int? = 30,
        bitRate: Int = 500_000,
        profile: HEVCProfile = .main,
        prependParameterSets: Bool = true,
        pixelFormats: [OSType] = [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ]
    ) throws -> (frames: [EncodedHEVCFrame], encoder: HEVCEncoder) {
        let configuration = HEVCEncoderConfiguration(
            width: width,
            height: height,
            framesPerSecond: framesPerSecond,
            averageBitRate: bitRate,
            keyFrameInterval: keyFrameInterval,
            keyFrameIntervalDuration: 2.0,
            profile: profile,
            prependParameterSetsToKeyFrames: prependParameterSets
        )
        let encoder = try HEVCEncoder(configuration: configuration)
        var frames: [EncodedHEVCFrame] = []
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

    @Test func hevcEncoderConfigurationDefaultsAndValidation() throws {
        let defaults = HEVCEncoderConfiguration(width: 1920, height: 1080)
        #expect(defaults.width == 1920)
        #expect(defaults.height == 1080)
        #expect(defaults.framesPerSecond == 30)
        #expect(defaults.averageBitRate == 2_000_000)
        #expect(defaults.keyFrameInterval == nil)
        #expect(defaults.keyFrameIntervalDuration == 2.0)
        #expect(defaults.profile == .main)
        #expect(defaults.preferHardwareAcceleration)
        #expect(defaults.requireHardwareAcceleration == false)
        #expect(defaults.prependParameterSetsToKeyFrames)
        #expect(defaults.prioritizeEncodingSpeedOverQuality)
        #expect(defaults.validationError == nil)
        #expect(defaults.resolvedKeyFrameInterval == 60)
        #expect(CMTimeCompare(defaults.frameDuration, CMTime(value: 1, timescale: 30)) == 0)

        var configured = defaults
        configured.keyFrameInterval = 24
        #expect(configured.resolvedKeyFrameInterval == 24)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: 4).resolvedKeyFrameInterval == 120)

        #expect(HEVCProfile.allCases == [.main, .main10, .main42210])
        #expect(HEVCProfile.main.vtValue == kVTProfileLevel_HEVC_Main_AutoLevel)
        #expect(HEVCProfile.main10.vtValue == kVTProfileLevel_HEVC_Main10_AutoLevel)
        #expect(HEVCProfile.main42210.vtValue == kVTProfileLevel_HEVC_Main42210_AutoLevel)
        #expect(HEVCProfile(rawValue: "main") == .main)

        #expect(HEVCEncoderConfiguration(width: 13, height: 1080).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1081).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 8, height: 16).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, framesPerSecond: 0).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, framesPerSecond: -30).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, framesPerSecond: 241).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, framesPerSecond: .nan).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, averageBitRate: 0).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, averageBitRate: 200_000_001).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: 0).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: -1).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, keyFrameIntervalDuration: .infinity).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, keyFrameInterval: 0).validationError != nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, framesPerSecond: 240).validationError == nil)
        #expect(HEVCEncoderConfiguration(width: 1920, height: 1080, averageBitRate: 200_000_000).validationError == nil)

        #expect(throws: HEVCEncoderError.self) {
            _ = try HEVCEncoder(configuration: HEVCEncoderConfiguration(width: 1919, height: 1080))
        }
        #expect(throws: HEVCEncoderError.self) {
            _ = try HEVCEncoder(configuration: HEVCEncoderConfiguration(width: 1920, height: 1080, averageBitRate: 0))
        }
    }

    @Test func hevcEncoderConvenienceInitializers() throws {
        let byBitRate = try HEVCEncoder(width: 640, height: 360, averageBitRate: 500_000, keyFrameInterval: 30)
        defer { byBitRate.invalidate() }
        #expect(byBitRate.configuration.width == 640)
        #expect(byBitRate.configuration.averageBitRate == 500_000)
        #expect(byBitRate.configuration.keyFrameInterval == 30)

        // kbps variant: 500 kbps -> 500_000 bps.
        let byKbps = try HEVCEncoder(width: 640, height: 360, bitRateKbps: 500, frameRate: 30, keyFrameInterval: 30)
        defer { byKbps.invalidate() }
        #expect(byKbps.configuration.averageBitRate == 500_000)
        #expect(byKbps.configuration.framesPerSecond == 30)
    }

    // MARK: Availability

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
        #expect(encoder.frameCounts.submitted == 0)
        #expect(encoder.frameCounts.emitted == 0)
        #expect(encoder.isInvalidated == false)

        let hardwareAvailable = HEVCEncoder.isHardwareHEVCEncodingAvailable(width: 640, height: 360)
        if hardwareAvailable {
            #expect(encoder.isHardwareAccelerated)
            var required = configuration
            required.requireHardwareAcceleration = true
            let hardwareEncoder = try HEVCEncoder(configuration: required)
            #expect(hardwareEncoder.isHardwareAccelerated)
            hardwareEncoder.invalidate()
        } else {
            #expect(!encoder.isHardwareAccelerated)
        }
    }

    @Test func hevcEncoderUpdatesRuntimeRateSettings() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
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

    @Test func hevcEncoderProducesValidFrames() throws {
        let frameCount = 15
        let encoded = try encodeSyntheticVideo(frameCount: frameCount, keyFrameInterval: 30)
        let frames = encoded.frames
        let encoder = encoded.encoder
        defer { encoder.invalidate() }
        #expect(frames.count == frameCount)

        // Out-of-band VPS/SPS/PPS for hvcC.
        let parameterSets = try #require(encoder.parameterSets)
        #expect(parameterSets.isValid)
        #expect(parameterSets == frames.first?.parameterSets)
        #expect(hevcTestNALUnitType(parameterSets.vps) == 32)
        #expect(hevcTestNALUnitType(parameterSets.sps) == 33)
        #expect(hevcTestNALUnitType(parameterSets.pps) == 34)

        // First frame is a keyframe carrying VPS+SPS+PPS in-band, in that order, followed
        // by an IDR slice; no later frame is a keyframe at this interval.
        let first = try #require(frames.first)
        #expect(first.isKeyframe)
        #expect(first.isSyncSample)
        #expect(first.containsParameterSets)
        let firstTypes = first.nalUnits.compactMap(hevcTestNALUnitType)
        #expect(Array(firstTypes.prefix(3)) == [32, 33, 34])
        #expect(firstTypes.contains(19) || firstTypes.contains(20))
        for frame in frames.dropFirst() {
            #expect(!frame.isKeyframe)
            #expect(!frame.containsParameterSets)
        }

        var previousTimestamp: CMTime?
        for (index, frame) in frames.enumerated() {
            #expect(!frame.nalUnits.isEmpty)
            #expect(frame.byteCount == frame.lengthPrefixedData.count)
            #expect(frame.data == frame.lengthPrefixedData)
            #expect(frame.parameterSets == parameterSets)

            // HVCC framing matches `nalUnits` exactly and parses back cleanly.
            #expect(MP4NALUnits.lengthPrefixedData(from: frame.nalUnits) == frame.lengthPrefixedData)
            #expect(MP4NALUnits.splitLengthPrefixed(frame.lengthPrefixedData) == frame.nalUnits)

            // Timestamps echo the input PTSs, strictly monotonic, with positive durations.
            #expect(frame.presentationTimeStamp == CMTime(value: CMTimeValue(index), timescale: 30))
            #expect(frame.presentationTimestamp == frame.presentationTimeStamp)
            #expect(frame.duration.isValid && frame.duration.isNumeric)
            #expect(CMTimeCompare(frame.duration, .zero) > 0)
            if let previousTimestamp {
                #expect(CMTimeCompare(previousTimestamp, frame.presentationTimeStamp) < 0)
            }
            previousTimestamp = frame.presentationTimeStamp

            // Every NAL unit has a clean HEVC header: forbidden_zero_bit clear and a
            // 6-bit type in 0...63.
            for nal in frame.nalUnits {
                #expect(nal.count >= 2)
                #expect((nal.first ?? 0) & 0x80 == 0)
                let type = try #require(hevcTestNALUnitType(nal))
                #expect((0...63).contains(type))
            }
            let types = frame.nalUnits.compactMap(hevcTestNALUnitType)
            if frame.isKeyframe {
                #expect(types.contains(19) || types.contains(20))
                #expect(types.contains(32) && types.contains(33) && types.contains(34))
            } else {
                // Non-keyframes carry no parameter sets or IDR, but do carry a slice
                // (TRAIL_N = 0 / TRAIL_R = 1, or CRA = 21).
                #expect(!types.contains(32))
                #expect(!types.contains(33))
                #expect(!types.contains(34))
                #expect(!types.contains(19))
                #expect(!types.contains(20))
                #expect(types.contains(0) || types.contains(1) || types.contains(21))
            }
        }

        #expect(encoder.frameCounts == (submitted: frameCount, emitted: frameCount))
    }

    @Test func hevcEncoderFirstFrameParameterSetsParseFromNALUnits() throws {
        // Stand-in for the not-yet-added `HEVCParameterSets.init(nalUnits:)` (see the
        // header note): parse VPS/SPS/PPS from the first frame's raw NAL units with the
        // test-local helper and require a valid, encoder-matching result.
        let encoded = try encodeSyntheticVideo(frameCount: 3, keyFrameInterval: 30)
        encoded.encoder.invalidate()
        let first = try #require(encoded.frames.first)
        #expect(first.isKeyframe)
        let parsed = try #require(hevcTestParameterSets(from: first.nalUnits))
        #expect(parsed.isValid)
        // The real initializer (added by the parallel HEVC-ingest task) agrees.
        let fromInitializer = try HEVCParameterSets(nalUnits: first.nalUnits)
        #expect(fromInitializer == parsed)
        #expect(parsed == first.parameterSets)
        #expect(parsed == encoded.encoder.parameterSets)
        #expect(parsed.vps == first.nalUnits.first)
    }

    @Test func hevcEncoderKeyframeInterval() throws {
        let frameCount = 12
        let encoded = try encodeSyntheticVideo(frameCount: frameCount, keyFrameInterval: 6)
        defer { encoded.encoder.invalidate() }
        #expect(encoded.frames.count == frameCount)
        #expect(encoded.frames[0].isKeyframe)
        for index in 1..<frameCount {
            #expect(encoded.frames[index].isKeyframe == (index == 6))
            #expect(encoded.frames[index].containsParameterSets == (index == 6))
            if encoded.frames[index].isKeyframe {
                let types = encoded.frames[index].nalUnits.compactMap(hevcTestNALUnitType)
                #expect(Array(types.prefix(3)) == [32, 33, 34])
                #expect(types.contains(19) || types.contains(20))
            }
        }
    }

    @Test func hevcEncoderPreservesTimestampsAndCustomDurations() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 30
        ))
        defer { encoder.invalidate() }
        var frames: [EncodedHEVCFrame] = []
        let timescale: CMTimeScale = 90_000
        let duration = CMTime(value: 3_000, timescale: timescale)
        let timestamps = [9_000, 12_100, 15_000, 18_050, 21_000].map { CMTime(value: CMTimeValue($0), timescale: timescale) }
        for (index, timestamp) in timestamps.enumerated() {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            frames.append(contentsOf: try encoder.encode(buffer, presentationTimestamp: timestamp, duration: duration))
        }
        frames.append(contentsOf: try encoder.flush())
        #expect(frames.map(\.presentationTimeStamp) == timestamps)
        for (earlier, later) in zip(frames, frames.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimeStamp, later.presentationTimeStamp) < 0)
        }
        #expect(frames.allSatisfy { $0.duration.isValid && $0.duration.isNumeric && CMTimeCompare($0.duration, .zero) > 0 })
        #expect(frames.first?.isKeyframe == true)
        #expect(frames.dropFirst().allSatisfy { !$0.isKeyframe })
    }

    @Test func hevcEncoderPixelBufferTimestampAlias() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 30
        ))
        defer { encoder.invalidate() }
        var frames: [EncodedHEVCFrame] = []
        for index in 0..<3 {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            frames.append(contentsOf: try encoder.encode(
                pixelBuffer: buffer,
                timestamp: CMTime(value: CMTimeValue(index), timescale: 30)
            ))
        }
        frames.append(contentsOf: try encoder.flush())
        #expect(frames.count == 3)
        #expect(frames.first?.isKeyframe == true)
        #expect(frames.map(\.presentationTimeStamp) == [0, 1, 2].map { CMTime(value: CMTimeValue($0), timescale: 30) })
    }

    @Test func hevcEncoderForceKeyFrameFlushAndStop() throws {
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
        #expect(outputs.map(\.isKeyframe) == [true, false, false, false, true, false, true])
        for (index, frame) in outputs.enumerated() {
            #expect(frame.presentationTimeStamp == CMTime(value: CMTimeValue(index), timescale: 30))
        }

        for index in [0, 4, 6] {
            let frame = outputs[index]
            let types = frame.nalUnits.compactMap(hevcTestNALUnitType)
            #expect(Array(types.prefix(3)) == [32, 33, 34])
            #expect(types.contains(19) || types.contains(20))
            #expect(frame.containsParameterSets)
            #expect(frame.lengthPrefixedData == MP4NALUnits.lengthPrefixedData(from: frame.nalUnits))
        }

        // A flush leaves the encoder usable, and the next submitted frame is forced to be a keyframe.
        outputs.append(contentsOf: try encodeFrame(7))
        outputs.append(contentsOf: try encoder.flush())
        #expect(outputs.count == 8)
        #expect(outputs.last?.isKeyframe == true)
        #expect(outputs.last?.nalUnits.contains { hevcTestNALUnitType($0) == 19 || hevcTestNALUnitType($0) == 20 } == true)
        for (earlier, later) in zip(outputs, outputs.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimeStamp, later.presentationTimeStamp) < 0)
        }
        #expect(encoder.frameCounts == (submitted: 8, emitted: 8))
        #expect(try encoder.flush().isEmpty)

        encoder.stop()
        encoder.stop()
        #expect(encoder.isInvalidated)
        encoder.forceKeyFrame() // no-op after stop
        #expect(try encoder.flush().isEmpty)
        let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: 99)
        #expect(throws: HEVCEncoderError.encoderInvalidated) {
            _ = try encoder.encode(buffer, presentationTimestamp: CMTime(value: 99, timescale: 30))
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
        defer { encoder.invalidate() }
        var frames: [EncodedHEVCFrame] = []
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
        #expect(keyframe.isKeyframe)
        #expect(keyframe.containsParameterSets == false)
        let types = keyframe.nalUnits.compactMap(hevcTestNALUnitType)
        #expect(!types.contains(32) && !types.contains(33) && !types.contains(34))
        #expect(types.contains(19) || types.contains(20))
        #expect(keyframe.parameterSets == encoder.parameterSets)
        #expect(keyframe.parameterSets?.isValid == true)
        #expect(frames.dropFirst().allSatisfy { !$0.isKeyframe && !$0.containsParameterSets })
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
            #expect(frames.first?.isKeyframe == true)
            #expect(frames.allSatisfy { !$0.lengthPrefixedData.isEmpty })
            let parameterSets = try #require(frames.first?.parameterSets)
            #expect(parameterSets.isValid)
        }
    }

    @Test func hevcEncoderMainProfileProducesValidFrames() throws {
        let encoded = try encodeSyntheticVideo(
            frameCount: 6,
            width: 640,
            height: 360,
            keyFrameInterval: 30,
            bitRate: 500_000,
            profile: .main,
            pixelFormats: [kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        )
        encoded.encoder.invalidate()
        #expect(encoded.frames.count == 6)
        #expect(encoded.frames.first?.isKeyframe == true)
        #expect(encoded.frames.allSatisfy { !$0.lengthPrefixedData.isEmpty })
        let firstTypes = encoded.frames.first?.nalUnits.compactMap(hevcTestNALUnitType) ?? []
        #expect(Array(firstTypes.prefix(3)) == [32, 33, 34])
    }

    @Test func hevcEncoderValidatesInputAndConfiguration() throws {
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
        #expect(throws: HEVCEncoderError.invalidDuration) {
            _ = try encoder.encode(good, presentationTimestamp: .zero, duration: CMTime(seconds: -1, preferredTimescale: 30))
        }
        let argb = hksvMakePixelBuffer(width: 320, height: 180, pixelFormat: kCVPixelFormatType_32ARGB, frameIndex: 0)
        #expect(throws: HEVCEncoderError.unsupportedPixelBufferFormat(kCVPixelFormatType_32ARGB)) {
            _ = try encoder.encode(argb, presentationTimestamp: .zero)
        }
        #expect(encoder.frameCounts == (submitted: 0, emitted: 0))
        #expect(encoder.parameterSets == nil)
    }

    // MARK: NAL parsing

    @Test func hevcEncoderParsesHVCCAndAnnexBFraming() throws {
        // A single NAL unit 300 bytes long has an HVCC length prefix of 00 00 01 2C, which
        // starts with bytes that look like a 3-byte Annex-B start code and must not be misparsed.
        // First byte 0x26 -> (0x26 >> 1) & 0x3F == 19 (IDR_W_RADL).
        let payload = Data([0x26] + [UInt8](repeating: 0xAB, count: 299))
        let hvcc = MP4NALUnits.lengthPrefixedData(from: [payload])
        #expect(Array(hvcc.prefix(4)) == [0x00, 0x00, 0x01, 0x2C])
        #expect(try HEVCEncoder.parseNALUnits(from: hvcc) == [payload])

        // Two length-prefixed NAL units, the first 256 bytes long (prefix 00 00 01 00).
        // 0x40 -> type 32 (VPS); 0x02 -> type 1 (TRAIL_R).
        let first = Data([0x40] + [UInt8](repeating: 0x11, count: 255))
        let second = Data([0x02, 0x9A, 0x22])
        let twoUnits = MP4NALUnits.lengthPrefixedData(from: [first, second])
        #expect(Array(twoUnits.prefix(4)) == [0x00, 0x00, 0x01, 0x00])
        #expect(try HEVCEncoder.parseNALUnits(from: twoUnits) == [first, second])

        // Annex-B output (4-byte and 3-byte start codes) is accepted defensively.
        let vps = Data([0x40, 0x01, 0x0C, 0x01])
        let sps = Data([0x42, 0x01, 0x01])
        let idr = Data([0x26, 0x01, 0x21, 0x02])
        let annexB = MP4NALUnits.annexBData(from: [vps, sps, idr])
        #expect(try HEVCEncoder.parseNALUnits(from: annexB) == [vps, sps, idr])
        var threeByte = Data([0, 0, 1])
        threeByte.append(idr)
        threeByte.append(contentsOf: [0, 0, 1])
        threeByte.append(vps)
        #expect(try HEVCEncoder.parseNALUnits(from: threeByte) == [idr, vps])

        // Malformed data and empty input.
        #expect(try HEVCEncoder.parseNALUnits(from: Data()) == [])
        #expect(throws: HEVCEncoderError.malformedEncodedData) {
            _ = try HEVCEncoder.parseNALUnits(from: Data([0x00, 0x00, 0x00, 0x10, 0x26, 0x01]))
        }
        #expect(throws: HEVCEncoderError.malformedEncodedData) {
            _ = try HEVCEncoder.parseNALUnits(from: Data([0x12, 0x34, 0x56]))
        }
    }

    @Test func hevcEncodedFrameParameterSetDetection() throws {
        let vps = Data([0x40, 0x01])
        let sps = Data([0x42, 0x01])
        let pps = Data([0x44, 0x01])
        let idr = Data([0x26, 0x01])
        let sets = HEVCParameterSets(vps: vps, sps: sps, pps: pps)

        let keyframe = EncodedHEVCFrame(
            nalUnits: [vps, sps, pps, idr],
            presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 30),
            isKeyframe: true,
            parameterSets: sets
        )
        #expect(keyframe.containsParameterSets)
        #expect(keyframe.isSyncSample)
        #expect(keyframe.presentationTimestamp == .zero)
        #expect(keyframe.lengthPrefixedData == MP4NALUnits.lengthPrefixedData(from: [vps, sps, pps, idr]))
        #expect(keyframe.data == keyframe.lengthPrefixedData)

        let delta = EncodedHEVCFrame(
            nalUnits: [Data([0x02, 0x01])],
            presentationTimeStamp: CMTime(value: 1, timescale: 30),
            duration: CMTime(value: 1, timescale: 30),
            isKeyframe: false
        )
        #expect(!delta.containsParameterSets)
        #expect(!delta.isSyncSample)
        #expect(delta.parameterSets == nil)
    }

    // MARK: Thread safety

    @Test func hevcEncoderIsThreadSafe() throws {
        let encoder = try HEVCEncoder(configuration: HEVCEncoderConfiguration(
            width: 320,
            height: 180,
            framesPerSecond: 30,
            averageBitRate: 300_000,
            keyFrameInterval: 60
        ))
        let finished = HEVCFlagBox()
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
        #expect(encoder.frameCounts == (submitted: 30, emitted: 30))
        for (earlier, later) in zip(outputs, outputs.dropFirst()) {
            #expect(CMTimeCompare(earlier.presentationTimeStamp, later.presentationTimeStamp) < 0)
        }
        for frame in outputs {
            #expect(frame.parameterSets?.isValid == true)
            if frame.isKeyframe {
                let types = frame.nalUnits.compactMap(hevcTestNALUnitType)
                #expect(Array(types.prefix(3)) == [32, 33, 34])
                #expect(types.contains(19) || types.contains(20))
            }
        }
        #expect(outputs.dropFirst().contains { $0.isKeyframe })
    }
}
