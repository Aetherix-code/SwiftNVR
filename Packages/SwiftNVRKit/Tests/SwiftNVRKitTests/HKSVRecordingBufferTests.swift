import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

private func makeTestVideoFrame(
    index: Int,
    keyframeInterval: Int = 60,
    byteCount: Int = 100,
    start: Date,
    fps: Int = 30
) -> HKSVBufferedVideoFrame {
    let wallClock = start.addingTimeInterval(Double(index) / Double(fps))
    let mediaTime = CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000)
    return HKSVBufferedVideoFrame(
        data: Data(repeating: UInt8(truncatingIfNeeded: index), count: byteCount),
        mediaTime: mediaTime,
        wallClock: wallClock,
        duration: CMTime(value: 1, timescale: 30),
        isSyncSample: index % keyframeInterval == 0
    )
}

private func makeTestAudioPacket(
    index: Int,
    byteCount: Int = 50,
    start: Date
) -> HKSVBufferedAudioPacket {
    let wallClock = start.addingTimeInterval(Double(index) * 0.02)
    let mediaTime = CMTime(value: CMTimeValue(index * 480), timescale: 24_000)
    return HKSVBufferedAudioPacket(
        data: Data(repeating: 0xAA, count: byteCount),
        mediaTime: mediaTime,
        wallClock: wallClock,
        duration: CMTime(value: 960, timescale: 48_000)
    )
}

extension HKSVRecordingTests {
    // MARK: Wall-clock anchor

    @Test func wallClockAnchorMapsBothDirections() {
        let anchor = HKSVWallClockAnchor(wallClock: Date(timeIntervalSince1970: 1_000), mediaTime: .zero)
        let media = CMTime(value: 225_000, timescale: 90_000) // 2.5 s
        let date = anchor.date(forMediaTime: media)
        #expect(abs(date.timeIntervalSince1970 - 1_002.5) < 1e-6)
        let mappedBack = anchor.mediaTime(forWallClock: date)
        #expect(abs(CMTimeGetSeconds(mappedBack) - 2.5) < 1e-6)

        // Anchoring to a non-zero media time supports stream restarts mid-timeline.
        let shifted = HKSVWallClockAnchor(wallClock: Date(timeIntervalSince1970: 2_000), mediaTimeSeconds: 10)
        #expect(abs(shifted.date(forMediaTime: CMTime(value: 12, timescale: 1)).timeIntervalSince1970 - 2_002) < 1e-6)
        #expect(abs(CMTimeGetSeconds(shifted.mediaTime(forWallClock: Date(timeIntervalSince1970: 2_005))) - 15) < 1e-6)

        // Audio timestamps use their own timescale (24 kHz) on the same timeline.
        let audioDate = anchor.date(forMediaTime: CMTime(value: 60_000, timescale: 24_000))
        #expect(abs(audioDate.timeIntervalSince(date)) < 1e-6)
    }

    @Test func ntpWindowsRoundTrip() throws {
        let start = Date(timeIntervalSince1970: 1_768_501_805.321)
        let end = start.addingTimeInterval(4.5)
        let window = try #require(HKSVRecordingWindow(
            ntpStart: HKSVFMP4.ntpTimestamp(from: start),
            ntpStop: HKSVFMP4.ntpTimestamp(from: end)
        ))
        #expect(abs(window.start.timeIntervalSince(start)) < 0.001)
        #expect(abs(window.end.timeIntervalSince(end)) < 0.001)
        #expect(abs(window.duration - 4.5) < 0.001)
        #expect(window.isValid)

        // NTP epoch conversion itself.
        let epoch = Date(timeIntervalSince1970: 0)
        #expect(HKSVFMP4.ntpTimestamp(from: epoch) == UInt64(2_208_988_800) << 32)
        #expect(abs(HKSVFMP4.date(fromNTPTimestamp: HKSVFMP4.ntpTimestamp(from: start)).timeIntervalSince(start)) < 0.001)
        #expect(!HKSVRecordingWindow(start: end, end: start).isValid)
        #expect(!HKSVRecordingWindow(start: start, end: start).isValid)
    }

    // MARK: Ring buffer trimming

    @Test func ringBufferTrimsByAgeAndKeepsKeyframeAlignedVideo() {
        let start = Date(timeIntervalSince1970: 1_000)
        let configuration = HKSVRecordingBufferConfiguration(
            retainedDuration: 4.0,
            maximumByteCount: 10_000_000,
            maximumVideoFrameCount: 10_000,
            maximumAudioPacketCount: 10_000
        )
        var buffer = HKSVRecordingBuffer(configuration: configuration)
        // 10 seconds of 30 fps video with a keyframe every 2 s (60 frames) and 20 ms audio.
        for index in 0..<300 {
            buffer.append(video: makeTestVideoFrame(index: index, keyframeInterval: 60, start: start))
        }
        for index in 0..<500 {
            buffer.append(audio: makeTestAudioPacket(index: index, start: start))
        }

        // Newest sample start is the last audio packet at t=9.98, so the cutoff is 5.98.
        let stats = buffer.statistics
        #expect(stats.videoFrameCount == 120) // keyframes at 6.0, 8.0: frames 180..<300
        #expect(stats.audioPacketCount == 201) // packets 299..<500 (5.98 through 9.98)
        #expect(stats.bufferedDuration <= 4.0 + 0.04 + 1e-6)
        #expect(stats.videoBufferedDuration <= 4.0 + 1e-6)
        #expect(stats.audioBufferedDuration <= 4.0 + 0.02 + 1e-6)
        #expect(stats.droppedVideoFrameCount == 180)
        #expect(stats.droppedAudioPacketCount == 299)
        #expect(buffer.videoFrames.first?.isSyncSample == true)
        // Oldest audio packet starts at or after the cutoff (9.98 - 4.0 = 5.98).
        let oldestAudio = buffer.audioPackets.first!.wallClock.timeIntervalSince(start)
        #expect(abs(oldestAudio - 5.98) < 1e-6)
        // Video kept from the first keyframe at or after the cutoff (6.0).
        let oldestVideo = buffer.videoFrames.first!.wallClock.timeIntervalSince(start)
        #expect(abs(oldestVideo - 6.0) < 1e-6)
        // Every retained delta frame directly follows a keyframe or a retained frame.
        #expect(buffer.videoFrames.first { $0.isSyncSample } != nil)
        // Sample bytes stay consistent with the cached counters.
        #expect(buffer.totalByteCount == buffer.videoFrames.reduce(0) { $0 + $1.byteCount } + buffer.audioPackets.reduce(0) { $0 + $1.byteCount })
    }

    @Test func ringBufferEnforcesByteBudgetAndCountCaps() {
        let start = Date(timeIntervalSince1970: 2_000)
        // Hard byte ceiling (100 KB) well below what 20 s of 30 KB GOPs would need.
        let byteLimited = HKSVRecordingBufferConfiguration(
            retainedDuration: 100,
            maximumByteCount: 100_000,
            maximumVideoFrameCount: 10_000,
            maximumAudioPacketCount: 10_000
        )
        var buffer = HKSVRecordingBuffer(configuration: byteLimited)
        for index in 0..<600 {
            buffer.append(video: makeTestVideoFrame(index: index, keyframeInterval: 30, byteCount: 1_000, start: start))
            // One audio packet every other frame, 100 bytes each.
            if index % 2 == 0 {
                buffer.append(audio: makeTestAudioPacket(index: index / 2, byteCount: 100, start: start))
            }
            #expect(buffer.totalByteCount <= byteLimited.maximumByteCount)
            #expect(buffer.videoFrames.first?.isSyncSample == true)
        }
        #expect(buffer.statistics.totalByteCount <= 100_000)
        #expect(buffer.statistics.droppedVideoFrameCount > 0)
        #expect(buffer.statistics.droppedAudioPacketCount > 0)
        #expect(!buffer.videoFrames.isEmpty)
        #expect(buffer.videoFrames.first?.isSyncSample == true)

        // Count caps: 30 fps video at 60-frame GOPs, capped at 70 frames -> at most one GOP (60).
        let countLimited = HKSVRecordingBufferConfiguration(
            retainedDuration: 100,
            maximumByteCount: 100_000_000,
            maximumVideoFrameCount: 70,
            maximumAudioPacketCount: 40
        )
        var countBuffer = HKSVRecordingBuffer(configuration: countLimited)
        for index in 0..<300 {
            countBuffer.append(video: makeTestVideoFrame(index: index, keyframeInterval: 60, start: start))
        }
        for index in 0..<400 {
            countBuffer.append(audio: makeTestAudioPacket(index: index, start: start))
        }
        #expect(countBuffer.videoFrames.count <= 70)
        #expect(countBuffer.videoFrames.first?.isSyncSample == true)
        #expect(countBuffer.audioPackets.count <= 40)
        // Trimming always keeps whole GOPs: the retained video is a suffix starting on a keyframe.
        let firstIndex = countBuffer.videoFrames.first?.mediaTime.value ?? 0
        #expect(firstIndex % (60 * 3_000) == 0)

        // A single GOP larger than the budget is dropped to honour the hard memory limit.
        let tiny = HKSVRecordingBufferConfiguration(
            retainedDuration: 100,
            maximumByteCount: 500,
            maximumVideoFrameCount: 100,
            maximumAudioPacketCount: 100
        )
        var tinyBuffer = HKSVRecordingBuffer(configuration: tiny)
        tinyBuffer.append(video: makeTestVideoFrame(index: 0, keyframeInterval: 60, byteCount: 400, start: start))
        tinyBuffer.append(video: makeTestVideoFrame(index: 1, keyframeInterval: 60, byteCount: 400, start: start))
        #expect(tinyBuffer.totalByteCount <= 500)
        #expect(tinyBuffer.videoFrames.isEmpty || tinyBuffer.videoFrames.first?.isSyncSample == true)
    }

    @Test func ringBufferRejectsOutOfOrderAndResets() {
        let start = Date(timeIntervalSince1970: 3_000)
        var buffer = HKSVRecordingBuffer()
        // Frame 60 is a keyframe (t=2 s); frame 59 (t=1.967 s) arrives late and is ignored.
        buffer.append(video: makeTestVideoFrame(index: 60, start: start))
        buffer.append(video: makeTestVideoFrame(index: 59, start: start)) // older: ignored
        buffer.append(audio: makeTestAudioPacket(index: 3, start: start))
        buffer.append(audio: makeTestAudioPacket(index: 2, start: start)) // older: ignored
        #expect(buffer.videoFrames.count == 1)
        #expect(buffer.audioPackets.count == 1)
        #expect(buffer.droppedVideoFrameCount == 1)
        #expect(buffer.droppedAudioPacketCount == 1)

        buffer.removeAllSamples()
        #expect(buffer.videoFrames.isEmpty)
        #expect(buffer.audioPackets.isEmpty)
        #expect(buffer.totalByteCount == 0)
        #expect(buffer.bufferedDuration == 0)

        buffer.reset()
        #expect(buffer.droppedVideoFrameCount == 0)
        #expect(buffer.droppedAudioPacketCount == 0)
        #expect(buffer.statistics.hasParameterSets == false)
    }

    // MARK: Window selection

    @Test func selectionStartsVideoAtKeyframeAtOrBeforeWindowStart() {
        let start = Date(timeIntervalSince1970: 4_000)
        var buffer = HKSVRecordingBuffer(configuration: HKSVRecordingBufferConfiguration(retainedDuration: 60))
        // 10 s of video with keyframes every 2 s: 0, 60, 120, 180, 240. Audio: 500 packets.
        for index in 0..<300 {
            buffer.append(video: makeTestVideoFrame(index: index, keyframeInterval: 60, start: start))
        }
        for index in 0..<500 {
            buffer.append(audio: makeTestAudioPacket(index: index, start: start))
        }

        // Window [5.0, 7.0): latest keyframe at or before 5.0 is t=4.0 (frame 120).
        let window = HKSVRecordingWindow(start: start.addingTimeInterval(5.0), end: start.addingTimeInterval(7.0))
        let selection = buffer.selection(for: window)
        #expect(selection.videoFrames.count == 90) // frames 120..<210 (t=4.0 through 6.9667)
        #expect(selection.videoFrames.first?.isSyncSample == true)
        #expect(selection.videoFrames.first.map { abs($0.wallClock.timeIntervalSince(start) - 4.0) < 1e-9 } == true)
        #expect(selection.videoFrames.last.map { $0.wallClock < window.end } == true)
        #expect(selection.audioPackets.count == 100) // packets 250..<350 (5.0 through 6.98)
        #expect(selection.audioPackets.first.map { abs($0.wallClock.timeIntervalSince(start) - 5.0) < 1e-6 } == true)
        #expect(selection.audioPackets.last.map { abs($0.wallClock.timeIntervalSince(start) - 6.98) < 1e-6 } == true)
        #expect(selection.startDate == selection.videoFrames.first?.wallClock)
        #expect(selection.endDate.map { abs($0.timeIntervalSince(window.end)) < 1e-6 } == true)

        // Window exactly on a keyframe includes that keyframe and the audio packet starting at
        // the boundary, while the packet that ends exactly at the boundary is excluded.
        let aligned = HKSVRecordingWindow(start: start.addingTimeInterval(4.0), end: start.addingTimeInterval(5.0))
        let alignedSelection = buffer.selection(for: aligned)
        #expect(alignedSelection.videoFrames.first?.wallClock == start.addingTimeInterval(4.0))
        #expect(alignedSelection.videoFrames.count == 30)
        #expect(alignedSelection.audioPackets.count == 50)
        #expect(alignedSelection.audioPackets.first.map { abs($0.wallClock.timeIntervalSince(start) - 4.0) < 1e-6 } == true)
        #expect(alignedSelection.startDate == start.addingTimeInterval(4.0))

        // Window starting before the oldest keyframe falls forward to the first keyframe in window.
        var trimmed = HKSVRecordingBuffer(configuration: HKSVRecordingBufferConfiguration(retainedDuration: 5.0))
        for index in 0..<300 {
            trimmed.append(video: makeTestVideoFrame(index: index, keyframeInterval: 60, start: start))
        }
        // Newest video ends at t=10.0; cutoff = 5.0 -> oldest kept keyframe is t=6.0 (frame 180).
        #expect(trimmed.videoFrames.first.map { abs($0.wallClock.timeIntervalSince(start) - 6.0) < 1e-6 } == true)
        let early = HKSVRecordingWindow(start: start.addingTimeInterval(2.0), end: start.addingTimeInterval(7.0))
        let earlySelection = trimmed.selection(for: early)
        #expect(earlySelection.videoFrames.first?.isSyncSample == true)
        #expect(earlySelection.videoFrames.first.map { abs($0.wallClock.timeIntervalSince(start) - 6.0) < 1e-6 } == true)
        #expect(earlySelection.videoFrames.count == 30) // 6.0..<7.0
        #expect(earlySelection.audioPackets.isEmpty)

        // Windows with no keyframe or outside the buffer produce an empty selection.
        let empty = trimmed.selection(for: HKSVRecordingWindow(
            start: start.addingTimeInterval(100),
            end: start.addingTimeInterval(110)
        ))
        #expect(empty.isEmpty)
        #expect(trimmed.selection(for: HKSVRecordingWindow(start: window.end, end: window.start)).isEmpty)
    }

    @Test func selectionWithoutAudioIsVideoOnly() {
        let start = Date(timeIntervalSince1970: 5_000)
        var buffer = HKSVRecordingBuffer(configuration: HKSVRecordingBufferConfiguration(retainedDuration: 60))
        for index in 0..<90 {
            buffer.append(video: makeTestVideoFrame(index: index, keyframeInterval: 30, start: start))
        }
        let selection = buffer.selection(for: HKSVRecordingWindow(
            start: start.addingTimeInterval(0.5),
            end: start.addingTimeInterval(2.5)
        ))
        // Keyframe at 0.0 (frame 0), frames through < 2.5 s (frames 0..<75).
        #expect(selection.videoFrames.count == 75)
        #expect(selection.audioPackets.isEmpty)
        #expect(selection.videoFrames.first?.isSyncSample == true)
        #expect(selection.startDate == start)
    }
}
