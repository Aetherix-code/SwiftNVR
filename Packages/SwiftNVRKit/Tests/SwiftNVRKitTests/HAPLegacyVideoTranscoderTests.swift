import CoreMedia
import CoreVideo
import Foundation
import Testing
import VideoToolbox
@testable import SwiftNVRKit

@Suite(.serialized)
struct HAPLegacyVideoTranscoderTests {
    private func selectedVideo(
        width: UInt16,
        height: UInt16,
        frameRate: UInt8 = 30,
        bitrateKbps: UInt16 = 800,
        profileID: UInt8 = HAPLegacySelectedVideoParameters.profileMain,
        level: UInt8 = HAPLegacySelectedVideoParameters.level4_0
    ) -> HAPLegacySelectedVideoParameters {
        HAPLegacySelectedVideoParameters(
            profileID: profileID,
            level: level,
            width: width,
            height: height,
            frameRate: frameRate,
            rtp: HAPLegacyRTPParameters(
                payloadType: 99,
                ssrc: 0x1122_3344,
                maximumBitrate: bitrateKbps,
                minimumRTCPInterval: 1.0,
                maximumMTU: 1378
            )
        )
    }

    @Test func transcodeConfigurationFollowsSelectedParameters() throws {
        let selected = selectedVideo(width: 1920, height: 1080, bitrateKbps: 2000, profileID: 2)
        let configuration = try #require(HAPLegacyVideoTranscodeConfiguration(selected: selected))
        #expect(configuration.width == 1920)
        #expect(configuration.height == 1080)
        #expect(configuration.framesPerSecond == 30)
        #expect(configuration.averageBitRate == 6_220_800)
        #expect(configuration.minimumBitRate == 1_555_200)
        #expect(configuration.profile == .high)
        #expect(configuration.keyFrameIntervalDuration == 1.0)
        #expect(configuration.validationError == nil)

        // Apple Home's 299 kbps iPhone query must not throttle a 1080p stream.
        let iphone = try #require(HAPLegacyVideoTranscodeConfiguration(
            selected: selectedVideo(width: 1920, height: 1080, bitrateKbps: 299, profileID: 2)
        ))
        #expect(iphone.averageBitRate >= 6_000_000)
        let ipad720p = try #require(HAPLegacyVideoTranscodeConfiguration(
            selected: selectedVideo(width: 1280, height: 720, bitrateKbps: 802, profileID: 1)
        ))
        #expect(ipad720p.averageBitRate > 2_500_000 && ipad720p.averageBitRate < 3_000_000)
        #expect(ipad720p.minimumBitRate == 1_000_000)
        let lowRes = try #require(HAPLegacyVideoTranscodeConfiguration(
            selected: selectedVideo(width: 320, height: 240, frameRate: 15, bitrateKbps: 299)
        ))
        #expect(lowRes.averageBitRate == 1_500_000)
        #expect(lowRes.minimumBitRate == 1_000_000)
        // A controller requesting more than the quality target is still honoured.
        let highRequest = try #require(HAPLegacyVideoTranscodeConfiguration(
            selected: selectedVideo(width: 1280, height: 720, bitrateKbps: 6000, profileID: 1)
        ))
        #expect(highRequest.averageBitRate == 6_000_000)

        let main = try #require(HAPLegacyVideoTranscodeConfiguration(selected: selectedVideo(width: 1280, height: 720, bitrateKbps: 800, profileID: 1)))
        #expect(main.profile == .main)
        let baseline = try #require(HAPLegacyVideoTranscodeConfiguration(selected: selectedVideo(width: 640, height: 360, bitrateKbps: 300, profileID: 0)))
        #expect(baseline.profile == .baseline)

        // Odd dimensions and non-H.264 codecs are rejected.
        #expect(HAPLegacyVideoTranscodeConfiguration(selected: selectedVideo(width: 641, height: 360)) == nil)
        let hevc = HAPLegacySelectedVideoParameters(
            codecType: 1,
            profileID: 2,
            level: 2,
            width: 1920,
            height: 1080,
            frameRate: 30,
            rtp: HAPLegacyRTPParameters(payloadType: 99, ssrc: 1, maximumBitrate: 2000, minimumRTCPInterval: 1)
        )
        #expect(HAPLegacyVideoTranscodeConfiguration(selected: hevc) == nil)
    }

    @Test func transcoderScalesAndEncodesFramesToSelectedSize() async throws {
        let selected = selectedVideo(width: 320, height: 180, bitrateKbps: 400)
        let configuration = try #require(HAPLegacyVideoTranscodeConfiguration(selected: selected, keyFrameIntervalDuration: 0.5))
        let transcoder = try HAPLegacyVideoTranscoder(configuration: configuration)

        let collector = HKSVRecordingCollector<EncodedH264Frame>()
        for index in 0..<12 {
            let buffer = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: index)
            let timestamp = CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000)
            transcoder.enqueue(pixelBuffer: buffer, timestamp: timestamp) { frame in
                collector.append(frame)
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while collector.count < 10, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        transcoder.stop()

        let frames = collector.values
        #expect(frames.count >= 8)
        let first = try #require(frames.first)
        #expect(first.isSyncSample)
        #expect(first.containsParameterSets)
        let parameterSets = try #require(first.parameterSets)
        #expect(parameterSets.isValid)

        // The encoded resolution is the controller's selected size, not the 1280x720 source.
        let sps = try #require(parameterSets.sps.first)
        let pps = try #require(parameterSets.pps.first)
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsRaw -> OSStatus in
            pps.withUnsafeBytes { ppsRaw -> OSStatus in
                let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress!
                let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress!
                var pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: &pointers,
                    parameterSetSizes: [sps.count, pps.count],
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format
                )
            }
        }
        #expect(status == noErr)
        let dimensions = CMVideoFormatDescriptionGetDimensions(try #require(format))
        #expect(dimensions.width == 320)
        #expect(dimensions.height == 180)

        // Timestamps are preserved and monotonic.
        let timestamps = frames.map(\.presentationTimestamp)
        #expect(timestamps == timestamps.sorted { CMTimeCompare($0, $1) < 0 })
        #expect(CMTimeGetSeconds(first.presentationTimestamp) == 0)
    }

    @Test func transcoderRestartsOnTimestampRegression() async throws {
        let selected = selectedVideo(width: 320, height: 180, bitrateKbps: 400)
        let configuration = try #require(HAPLegacyVideoTranscodeConfiguration(selected: selected, keyFrameIntervalDuration: 1.0))
        let transcoder = try HAPLegacyVideoTranscoder(configuration: configuration)
        let collector = HKSVRecordingCollector<EncodedH264Frame>()
        for index in 0..<4 {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            transcoder.enqueue(
                pixelBuffer: buffer,
                timestamp: CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000)
            ) { frame in collector.append(frame) }
        }
        let deadline1 = ContinuousClock.now + .seconds(2)
        while collector.count < 2, ContinuousClock.now < deadline1 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        // Simulate a camera reconnect: presentation timestamps restart at zero.
        let firstBatchCount = collector.count
        for index in 0..<4 {
            let buffer = hksvMakePixelBuffer(width: 320, height: 180, frameIndex: index)
            transcoder.enqueue(
                pixelBuffer: buffer,
                timestamp: CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000)
            ) { frame in collector.append(frame) }
        }
        let deadline2 = ContinuousClock.now + .seconds(2)
        while collector.count < firstBatchCount + 2, ContinuousClock.now < deadline2 {
            try? await Task.sleep(for: .milliseconds(20))
        }
        transcoder.stop()
        let syncFrames = collector.values.filter(\.isSyncSample)
        #expect(syncFrames.count >= 2)
    }

    @Test func adaptiveBitrateDownshiftsUnderCongestionAndRecovers() {
        var controller = HAPLegacyAdaptiveBitrate(maximumBitRate: 6_000_000, minimumBitRate: 1_500_000)
        #expect(controller.currentBitRate == 6_000_000)
        #expect(controller.recordHealthy(at: 0) == nil)
        #expect(controller.recordCongestion(at: 1.0) == 4_500_000)
        #expect(controller.recordCongestion(at: 1.2) == nil) // inside cooldown
        #expect(controller.recordCongestion(at: 2.0) == 3_375_000)
        let steppedDown = controller.recordCongestion(at: 3.0)
        #expect(steppedDown == 2_531_250)
        // Recovery waits for the stable window after the last congestion.
        #expect(controller.recordHealthy(at: 5.0) == nil)
        let recovered = controller.recordHealthy(at: 11.0)
        #expect(recovered == 2_784_375)
        #expect(controller.recordHealthy(at: 11.5) == nil) // upshift interval
        let next = controller.recordHealthy(at: 13.5)
        #expect(next == 3_062_813)
    }

    @Test func adaptiveBitrateNeverLeavesBounds() {
        var controller = HAPLegacyAdaptiveBitrate(maximumBitRate: 600_000, minimumBitRate: 500_000)
        for time in stride(from: 0.0, through: 5.0, by: 1.0) {
            _ = controller.recordCongestion(at: time)
        }
        #expect(controller.currentBitRate == 500_000)
        for time in stride(from: 20.0, through: 80.0, by: 3.0) {
            _ = controller.recordHealthy(at: time)
        }
        #expect(controller.currentBitRate == 600_000)
    }
}
