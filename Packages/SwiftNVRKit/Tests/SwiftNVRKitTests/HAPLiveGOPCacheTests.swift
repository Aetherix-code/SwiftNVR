import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("Live GOP cache")
struct HAPLiveGOPCacheTests {
    private func frame(_ milliseconds: Int64, keyframe: Bool = false) -> HAPLegacyVideoAccessUnit {
        HAPLegacyVideoAccessUnit(
            nalUnits: [Data([keyframe ? 0x65 : 0x41])],
            timestamp: CMTime(value: milliseconds * 90, timescale: 90_000),
            isKeyframe: keyframe
        )
    }

    private func milliseconds(_ frames: [HAPLegacyVideoAccessUnit]) -> [Int] {
        frames.map { Int((CMTimeGetSeconds($0.timestamp) * 1000).rounded()) }
    }

    @Test("replays from the latest keyframe with timestamps ending at the live edge")
    func replaysCurrentGOP() {
        var cache = HAPLiveGOPCache()
        cache.append(frame(0), now: 0)
        #expect(cache.replayFrames(now: 0).isEmpty)
        for (time, keyframe) in [(1000, true), (1040, false), (3000, true), (3040, false), (3080, false)] {
            cache.append(frame(Int64(time), keyframe: keyframe), now: 0)
        }
        let replay = cache.replayFrames(now: 0.5)
        #expect(replay.first?.isKeyframe == true)
        #expect(milliseconds(replay) == [3078, 3079, 3080])
        #expect(cache.replayFrames(now: 1.5).isEmpty)
    }

    @Test("live frames are sent after the whole replay, in order")
    func liveFollowsReplay() {
        var cache = HAPLiveGOPCache()
        for index in 0..<50 {
            cache.append(frame(Int64(index * 40), keyframe: index == 0), now: 0)
        }
        var state = HAPLegacyMediaPacingState(playoutDelay: 0.12)
        state.enqueueBacklog(cache.replayFrames(now: 0), spacing: 0.004, now: 10)
        let liveDue = state.enqueue(.video(frame(2000)), mediaSeconds: 2, now: 10.04)
        #expect(liveDue >= 10.2)
        #expect(liveDue < 10.35)
        let sent = state.takeDue(now: 11).compactMap { sample -> HAPLegacyVideoAccessUnit? in
            if case .video(let unit) = sample { return unit }
            return nil
        }
        #expect(sent.count == 51)
        #expect(milliseconds(sent) == milliseconds(sent).sorted())
        #expect(milliseconds(sent).last == 2000)
    }
}
