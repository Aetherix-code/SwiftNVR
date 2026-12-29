import CoreMedia
import Testing
@testable import SwiftNVRKit

@Suite("Video timestamp smoother")
struct VideoTimestampSmootherTests {
    @Test func uniformCameraTimestampsStayExact() {
        var smoother = VideoTimestampSmoother()
        var raw: UInt32 = 1_000_000
        var times: [CMTime] = []
        for _ in 0..<40 {
            times.append(smoother.next(timestamp: raw))
            raw &+= 3_000
        }
        #expect(times[0] == .zero)
        for (index, time) in times.enumerated() {
            #expect(time == CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000))
        }
    }

    @Test func burstyCameraTimestampsBecomeSmoothAndStayPhaseLocked() {
        // 25 fps camera whose RTP timestamps arrive in bursts (short deltas followed by gaps);
        // every 20 frames sum to 1.0 s (72_000 ticks at 90 kHz), i.e. 3_600 ticks/frame average.
        let rawDeltas: [UInt32] = [
            3_600, 200, 400, 7_000, 3_600, 100, 7_000, 3_600, 300, 6_800,
            3_600, 200, 6_800, 3_600, 3_600, 400, 6_800, 3_600, 3_600, 7_200,
        ]
        var smoother = VideoTimestampSmoother()
        var raw: UInt32 = 90_000
        var times: [CMTime] = []
        for index in 0..<600 {
            times.append(smoother.next(timestamp: raw))
            raw &+= rawDeltas[index % rawDeltas.count]
        }
        let deltas = zip(times, times.dropFirst()).map { CMTimeGetSeconds(CMTimeSubtract($0.1, $0.0)) }
        // Steady state (after nominal warm-up) is paced rather than bursty.
        let steady = Array(deltas.dropFirst(60))
        let nominal = 3_600.0 / 90_000.0
        for delta in steady {
            #expect(delta > nominal * 0.9)
            #expect(delta < nominal * 1.1)
        }
        // Long-term phase stays locked to the raw RTP clock: 600 frames average 40 ms each.
        let endSeconds = CMTimeGetSeconds(times.last!)
        let expectedSeconds = Double(600) * nominal
        #expect(abs(endSeconds - expectedSeconds) < 0.1)
    }

    @Test func unevenAndBackwardTimestampsKeepRealTime() {
        // Median interval (2_970) is well below the mean (3_600), with backward steps.
        let rawDeltas: [Int32] = [
            2_970, 6_030, 2_970, 0, 6_030, 2_970, 0, 9_000, 0, 6_030,
            2_970, 0, 37_800, -30_870, 2_970, 0, 6_030, 2_970, 0, 2_160,
        ]
        let meanTicks = Double(rawDeltas.reduce(0, +)) / Double(rawDeltas.count)
        var smoother = VideoTimestampSmoother()
        var raw: UInt32 = 90_000
        var end = CMTime.zero
        for index in 0..<4_000 {
            let time = smoother.next(timestamp: raw)
            #expect(CMTimeCompare(time, end) >= 0)
            end = time
            raw &+= UInt32(bitPattern: rawDeltas[index % rawDeltas.count])
        }
        #expect(abs(CMTimeGetSeconds(end) - 4_000 * meanTicks / 90_000) < 1.1)
    }
}
