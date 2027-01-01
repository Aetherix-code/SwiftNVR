import CoreMedia
import Testing
@testable import SwiftNVRKit

@Suite("Frame cadence estimator")
struct FrameCadenceEstimatorTests {
    @Test func estimatesSteadyCameraCadence() throws {
        var estimator = FrameCadenceEstimator()
        for index in 0..<20 {
            estimator.add(timestamp: CMTime(value: CMTimeValue(index * 6_000), timescale: 90_000))
        }
        let fps = try #require(estimator.estimatedFramesPerSecond)
        #expect(abs(fps - 15.0) < 0.1)
    }

    @Test func estimatesAfterEnoughSamplesAndIgnoresOutliers() throws {
        var estimator = FrameCadenceEstimator()
        estimator.add(timestamp: .zero)
        for index in 1..<7 {
            estimator.add(timestamp: CMTime(value: CMTimeValue(index * 3_600), timescale: 90_000))
        }
        #expect(estimator.estimatedFramesPerSecond == nil)
        // Jittered 25 fps cadence with a few burst outliers; the median stays near 40 ms.
        var ticks: Int64 = 6 * 3_600
        for index in 0..<20 {
            let delta: Int64 = index % 5 == 0 ? 500 : (index % 5 == 1 ? 6_700 : 3_600)
            ticks += delta
            estimator.add(timestamp: CMTime(value: ticks, timescale: 90_000))
        }
        let fps = try #require(estimator.estimatedFramesPerSecond)
        #expect(fps > 20 && fps < 30)
        estimator.reset()
        #expect(estimator.estimatedFramesPerSecond == nil)
    }
}

@Suite("Frame rate gate")
struct FrameRateGateTests {
    @Test func acceptsFramesAgainWhenTheTimelineRestarts() {
        var gate = FrameRateGate()
        for second in 0..<3_600 {
            _ = gate.shouldAccept(CMTime(value: CMTimeValue(second), timescale: 1), framesPerSecond: 30)
        }
        // A reconnected camera starts over at zero.
        let accepted = (0..<30).filter {
            gate.shouldAccept(CMTime(value: CMTimeValue($0), timescale: 30), framesPerSecond: 30)
        }
        #expect(accepted.count == 30)
    }
}
