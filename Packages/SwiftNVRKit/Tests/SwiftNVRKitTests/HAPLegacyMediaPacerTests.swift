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

    @Test("pacing still spaces frames after the first minute")
    func pacingStateSpacesLateBurst() {
        var state = HAPLegacyMediaPacingState()
        let start: TimeInterval = 1_000
        for second in 0...60 {
            let now = start + Double(second)
            state.enqueue(sample(milliseconds: second * 1_000), mediaSeconds: Double(second), now: now)
            _ = state.takeDue(now: now)
        }

        let burstArrival = start + 61
        state.enqueue(sample(milliseconds: 61_000), mediaSeconds: 61, now: burstArrival)
        state.enqueue(sample(milliseconds: 61_050), mediaSeconds: 61.05, now: burstArrival)
        #expect(state.takeDue(now: burstArrival).count == 1)
        #expect(state.takeDue(now: burstArrival + 0.049).isEmpty)
        #expect(state.takeDue(now: burstArrival + 0.051).count == 1)
    }

    @Test("late audio does not discard queued video or reset the shared clock")
    func pacingStateKeepsInterleavedTracks() {
        var state = HAPLegacyMediaPacingState()
        let start: TimeInterval = 100
        state.enqueue(sample(milliseconds: 0), mediaSeconds: 0, now: start)
        state.enqueue(sample(milliseconds: 500), mediaSeconds: 0.5, now: start)

        let audio = HAPLegacyMediaSample.audio(HAPLegacyAudioFrame(
            opusFrame: Data([0]), timestamp: CMTime(value: 1, timescale: 10)
        ))
        let audioDue = state.enqueue(audio, mediaSeconds: 0.1, now: start + 0.05)
        #expect(audioDue == start + 0.1)
        #expect(state.count == 3)
        #expect(state.takeDue(now: start + 0.2).count == 2)
        #expect(state.takeDue(now: start + 0.5).count == 1)
    }

    @Test("audio running ahead of video does not starve either track")
    func pacingStateSurvivesDriftedClocks() {
        var state = HAPLegacyMediaPacingState()
        var videoSent = 0
        var audioSent = 0
        for index in 0..<500 {
            let elapsed = Double(index) * 0.02
            let now = 100 + elapsed
            state.enqueue(sample(milliseconds: index * 20), mediaSeconds: elapsed, now: now)
            let audio = HAPLegacyMediaSample.audio(HAPLegacyAudioFrame(
                opusFrame: Data([0]), timestamp: CMTime(seconds: elapsed + 25, preferredTimescale: 1_000)
            ))
            state.enqueue(audio, mediaSeconds: elapsed + 25, now: now)
            for ready in state.takeDue(now: now) {
                if case .video = ready { videoSent += 1 } else { audioSent += 1 }
            }
        }
        #expect(videoSent >= 498)
        #expect(audioSent >= 498)
    }

    @Test("playout delay preserves spacing across a late video burst")
    func pacingStateAbsorbsLateBurst() {
        var state = HAPLegacyMediaPacingState(playoutDelay: 0.12)
        let start: TimeInterval = 100
        state.enqueue(sample(milliseconds: 0), mediaSeconds: 0, now: start)
        #expect(state.takeDue(now: start + 0.11).isEmpty)
        #expect(state.takeDue(now: start + 0.13).count == 1)

        state.enqueue(sample(milliseconds: 50), mediaSeconds: 0.05, now: start + 0.15)
        state.enqueue(sample(milliseconds: 100), mediaSeconds: 0.1, now: start + 0.15)
        #expect(state.takeDue(now: start + 0.18).count == 1)
        #expect(state.takeDue(now: start + 0.21).isEmpty)
        #expect(state.takeDue(now: start + 0.23).count == 1)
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
