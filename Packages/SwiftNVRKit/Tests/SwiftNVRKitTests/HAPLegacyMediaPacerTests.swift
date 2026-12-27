import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("HAP legacy media pacer")
struct HAPLegacyMediaPacerTests {
    private func sample(milliseconds: Int) -> HAPLegacyMediaSample {
        .video(HAPLegacyVideoAccessUnit(
            nalUnits: [hapStreamingTestNAL(type: 1, size: 8, seed: UInt8(milliseconds & 0xFF))],
            timestamp: CMTime(value: CMTimeValue(milliseconds), timescale: 1_000)
        ))
    }

    @Test("pacing state spaces burst timestamps and releases in due order")
    func pacingStateSpacesBurst() {
        var state = HAPLegacyMediaPacingState()
        let base: TimeInterval = 1_000
        // Enqueue burst in non-monotonic wall arrival order, with 50 ms media spacing.
        let times = [0, 50, 100, 150, 200]
        for ms in times {
            let due = state.enqueue(sample(milliseconds: ms), mediaSeconds: Double(ms) / 1_000, now: base)
            #expect(abs(due - (base + Double(ms) / 1_000)) < 1e-9)
        }
        #expect(state.count == 5)
        #expect(state.takeDue(now: base).count == 1)
        #expect(state.takeDue(now: base + 0.06).count == 1)
        #expect(state.takeDue(now: base + 0.11).count == 1)
        #expect(state.takeDue(now: base + 0.21).count == 2)
        #expect(state.count == 0)
    }

    @Test("pacing state reanchors on timeline restart and drops stale queued samples")
    func pacingStateReanchors() {
        var state = HAPLegacyMediaPacingState()
        state.enqueue(sample(milliseconds: 0), mediaSeconds: 0, now: 100)
        state.enqueue(sample(milliseconds: 1_000), mediaSeconds: 1.0, now: 100.1)
        let newDue = state.enqueue(sample(milliseconds: 0), mediaSeconds: 0, now: 200)
        #expect(newDue == 200)
        #expect(state.count == 1)
        let ready = state.takeDue(now: 200)
        #expect(ready.count == 1)
    }

    @Test("pacer delivers samples in media order and stop finishes the stream")
    func pacerDeliversAndStops() async throws {
        let pacer = HAPLegacyMediaPacer()
        let collector = Task {
            var timestamps: [Double] = []
            for await sample in pacer.samples {
                if case .video(let unit) = sample {
                    timestamps.append(CMTimeGetSeconds(unit.timestamp))
                }
            }
            return timestamps
        }
        for ms in [0, 40, 80, 120] {
            pacer.enqueue(sample(milliseconds: ms))
        }
        try await Task.sleep(for: .milliseconds(400))
        pacer.stop()
        pacer.enqueue(sample(milliseconds: 160))
        let timestamps = await collector.value
        #expect(timestamps == timestamps.sorted())
        #expect(timestamps.count <= 4)
        #expect(timestamps.first == 0)
    }
}
