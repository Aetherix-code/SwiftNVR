import CryptoKit
import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

// MARK: - Shared clip assertions

/// Opens the `com.apple.encrypted-datetime.timestamp` session data value from a multivariant
/// playlist and returns the decrypted ISO 8601 start timestamp.
func hksvRecordingOpenSealedDate(playlist: String, contentKey: HAPCMAFContentKey) throws -> String {
    let prefix = "#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.encrypted-datetime.timestamp\",VALUE=\""
    guard let range = playlist.range(of: prefix) else {
        throw HKSVClipError.validationFailed("missing sealed date line")
    }
    let rest = playlist[range.upperBound...]
    guard let endQuote = rest.firstIndex(of: "\"") else {
        throw HKSVClipError.validationFailed("unterminated sealed date line")
    }
    let value = String(rest[..<endQuote])
    guard let jsonData = Data(base64Encoded: value),
          let json = try JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
          let ivString = json["iv"] as? String, let iv = Data(base64Encoded: ivString),
          let ciphertextString = json["ciphertext"] as? String, let ciphertext = Data(base64Encoded: ciphertextString),
          let tagString = json["tag"] as? String, let tag = Data(base64Encoded: tagString) else {
        throw HKSVClipError.validationFailed("malformed sealed date JSON")
    }
    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: ciphertext, tag: tag)
    let plaintext = try AES.GCM.open(box, using: SymmetricKey(data: contentKey.deriveContentKey()))
    return String(decoding: plaintext, as: UTF8.self)
}

/// Parses `#EXT-X-STREAM-INF` attributes from a multivariant playlist.
func hksvRecordingStreamInfAttributes(playlist: String) -> (attributes: [String: String], uri: String?)? {
    let lines = playlist.components(separatedBy: "\n")
    guard let index = lines.firstIndex(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) else { return nil }
    let attributeText = String(lines[index].dropFirst("#EXT-X-STREAM-INF:".count))
    var attributes: [String: String] = [:]
    var current = ""
    var inQuotes = false
    var fields: [String] = []
    for character in attributeText {
        if character == "\"" { inQuotes.toggle() }
        if character == "," && !inQuotes {
            fields.append(current)
            current = ""
        } else {
            current.append(character)
        }
    }
    if !current.isEmpty { fields.append(current) }
    for field in fields {
        guard let equals = field.firstIndex(of: "=") else { continue }
        let key = String(field[..<equals])
        var value = String(field[field.index(after: equals)...])
        if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
            value = String(value.dropFirst().dropLast())
        }
        attributes[key] = value
    }
    let uri = index + 1 < lines.count ? lines[index + 1] : nil
    return (attributes, uri)
}

extension HKSVRecordingTests {
    // MARK: Configuration

    @Test func pipelineConfigurationDefaultsAndValidation() throws {
        let configuration = HKSVRecordingConfiguration()
        #expect(configuration.videoWidth == 1280)
        #expect(configuration.videoHeight == 720)
        #expect(configuration.framesPerSecond == 30)
        #expect(configuration.videoBitRate == 2_000_000)
        #expect(configuration.keyFrameIntervalDuration == 2.0)
        #expect(configuration.audioSampleRate == 24_000)
        #expect(configuration.audioChannels == 1)
        #expect(configuration.audioBitRate == 24_000)
        #expect(configuration.retainDuration == 10.0)
        #expect(configuration.segmentDuration == 4.0)
        #expect(configuration.videoTrackName == "high")
        #expect(configuration.audioTrackName == "audio1")
        #expect(configuration.validateClipsWithAVFoundation)
        #expect(configuration.validationError == nil)

        // Derived encoder configurations: HEVC Main, no B-frames via reorder flag, ~2 s keyframes.
        let hevc = configuration.hevcConfiguration
        #expect(hevc.width == 1280 && hevc.height == 720)
        #expect(hevc.framesPerSecond == 30)
        #expect(hevc.averageBitRate == 2_000_000)
        #expect(hevc.resolvedKeyFrameInterval == 60)
        #expect(hevc.keyFrameIntervalDuration == 2.0)
        #expect(hevc.prependParameterSetsToKeyFrames)
        let audio = configuration.audioEncoderConfiguration
        #expect(audio.codec == .opus)
        #expect(audio.sampleRate == 24_000)
        #expect(audio.channels == 1)
        #expect(audio.frameSampleCount == 480)
        #expect(abs(audio.frameDuration - 0.02) < 1e-9)
        #expect(configuration.bufferConfiguration.retainedDuration == 10.0)
        #expect(configuration.bufferConfiguration.maximumByteCount == configuration.resolvedMaximumBufferBytes)
        #expect(configuration.resolvedMaximumBufferBytes >= 4 * 1024 * 1024)
        // 2 Mbps * 10 s * 1.5 + audio + 256 KiB ≈ 4.5 MB.
        #expect(configuration.resolvedMaximumBufferBytes < 5 * 1024 * 1024)
        #expect(configuration.clipConfiguration.videoTrackName == "high")
        #expect(configuration.clipConfiguration.audioTrackName == "audio1")

        // Validation catches bad configurations.
        #expect(HKSVRecordingConfiguration(videoWidth: 641).validationError != nil)
        #expect(HKSVRecordingConfiguration(framesPerSecond: 0).validationError != nil)
        #expect(HKSVRecordingConfiguration(videoBitRate: 0).validationError != nil)
        #expect(HKSVRecordingConfiguration(keyFrameIntervalDuration: 0).validationError != nil)
        #expect(HKSVRecordingConfiguration(audioSampleRate: 44_100).validationError != nil)
        #expect(HKSVRecordingConfiguration(audioChannels: 3).validationError != nil)
        #expect(HKSVRecordingConfiguration(retainDuration: 0.1).validationError != nil)
        #expect(HKSVRecordingConfiguration(videoTrackName: "audio1", audioTrackName: "audio1").validationError != nil)
        #expect(HKSVRecordingConfiguration(segmentDuration: 0.05).validationError != nil)
        #expect(throws: HKSVRecordingPipelineError.invalidConfiguration("width and height must be even for 4:2:0 HEVC encoding")) {
            _ = try HKSVRecordingPipeline(configuration: HKSVRecordingConfiguration(videoWidth: 641))
        }
        // 16 kHz Opus is supported too.
        #expect(HKSVRecordingConfiguration(audioSampleRate: 16_000).validationError == nil)
    }

    // MARK: Main encode + clip test

    @Test func pipelineEncodesHEVCAndOpusAndBuildsValidatedClip() async throws {
        let configuration = HKSVRecordingConfiguration(
            videoWidth: 640,
            videoHeight: 360,
            framesPerSecond: 30,
            videoBitRate: 600_000,
            keyFrameIntervalDuration: 2.0,
            audioSampleRate: 24_000,
            audioChannels: 1,
            audioBitRate: 24_000,
            retainDuration: 10.0,
            segmentDuration: 4.0
        )
        let pipeline = try hksvRecordingMakePipeline(configuration: configuration)
        let base = hksvRecordingBaseDate
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 9.0)
        await pipeline.stop()

        // MARK: Encoded HEVC frames
        let stats = await pipeline.bufferStatistics
        let parameterSets = try #require(await pipeline.hevcParameterSets)
        #expect(parameterSets.isValid)
        #expect(stats.hasParameterSets)
        #expect(stats.videoFrameCount == 270)
        #expect(stats.audioPacketCount >= 450)
        #expect(stats.audioPacketCount <= 452)
        #expect(await pipeline.encodedVideoFrameCount == 270)
        #expect(await pipeline.lastErrorDescription == nil)

        let videoFrames = await pipeline.bufferedVideoFrames()
        #expect(videoFrames.count == 270)
        #expect(videoFrames.first?.isSyncSample == true)
        #expect(videoFrames.first?.wallClock == base)
        #expect(videoFrames.first?.parameterSets == parameterSets)
        #expect(videoFrames[1].isSyncSample == false)

        // Every frame is valid 4-byte length-prefixed NAL units; keyframes are self-contained
        // (VPS 32 / SPS 33 / PPS 34 prepended), delta frames are not.
        var syncIndices: [Int] = []
        for (index, frame) in videoFrames.enumerated() {
            #expect(!frame.data.isEmpty)
            let units = try #require(MP4NALUnits.splitLengthPrefixed(frame.data))
            #expect(!units.isEmpty)
            let types = Set(units.compactMap { $0.first.map { Int(($0 >> 1) & 0x3F) } })
            if frame.isSyncSample {
                syncIndices.append(index)
                #expect(types.isSuperset(of: [32, 33, 34]))
                #expect(frame.data == MP4NALUnits.lengthPrefixedData(from: units))
            } else {
                #expect(types.isDisjoint(with: [32, 33, 34]))
            }
            // Timestamps advance by the 1/30 s frame duration on the camera timeline.
            let expectedMedia = CMTime(value: CMTimeValue(index * 3_000), timescale: 90_000)
            #expect(CMTimeCompare(frame.mediaTime, expectedMedia) == 0)
            #expect(abs(frame.wallClock.timeIntervalSince(base.addingTimeInterval(Double(index) / 30.0))) < 1e-6)
            let durationSeconds = CMTimeGetSeconds(frame.duration)
            #expect(abs(durationSeconds - 1.0 / 30.0) < 0.002)
        }
        // Keyframes roughly every 2 s (60 frames) and plenty of them.
        #expect(syncIndices.count >= 4)
        for (previous, next) in zip(syncIndices, syncIndices.dropFirst()) {
            #expect(next - previous >= 1)
            #expect(next - previous <= 62, "keyframe gap \(next - previous) frames exceeds ~2 s")
        }

        // MARK: Encoded Opus packets
        let audioPackets = await pipeline.bufferedAudioPackets()
        #expect(audioPackets.count == stats.audioPacketCount)
        #expect(audioPackets.allSatisfy { !$0.data.isEmpty })
        #expect(audioPackets.first?.wallClock == base)
        for (index, packet) in audioPackets.enumerated() {
            #expect(CMTimeCompare(packet.duration, CMTime(value: 960, timescale: 48_000)) == 0)
            #expect(packet.mediaTime == CMTime(value: CMTimeValue(index * 480), timescale: 24_000))
            #expect(abs(packet.wallClock.timeIntervalSince(base.addingTimeInterval(Double(index) * 0.02))) < 1e-6)
        }
        // 24 kbps VBR Opus packets stay compact.
        let averagePacketBytes = Double(audioPackets.reduce(0) { $0 + $1.byteCount }) / Double(audioPackets.count)
        #expect(averagePacketBytes > 10 && averagePacketBytes < 200)

        // MARK: Clip window [2.0 s, 7.0 s)
        let windowStart = base.addingTimeInterval(2.0)
        let windowEnd = base.addingTimeInterval(7.0)
        let selection = await pipeline.selection(from: windowStart, to: windowEnd)
        let firstVideoDate = try #require(selection.videoFrames.first?.wallClock)
        let firstAudioDate = try #require(selection.audioPackets.first?.wallClock)
        let origin = min(firstVideoDate, firstAudioDate)
        #expect(selection.videoFrames.first?.isSyncSample == true)
        #expect(firstVideoDate <= windowStart.addingTimeInterval(1e-6))
        #expect(windowStart.timeIntervalSince(firstVideoDate) < 2.1) // at most one GOP before start
        #expect(firstAudioDate <= windowStart.addingTimeInterval(1e-5))
        #expect(windowStart.timeIntervalSince(firstAudioDate) <= 0.0201) // 20 ms packet granularity
        #expect(selection.audioPackets.count == 250) // 5 s / 20 ms, aligned to the window start
        let lastVideoDate = try #require(selection.videoFrames.last?.wallClock)
        #expect(lastVideoDate < windowEnd)
        #expect(windowEnd.timeIntervalSince(lastVideoDate) <= 1.0 / 30.0 + 0.001)

        let contentKey = hksvRecordingContentKey()
        let result = try await pipeline.makeClipResult(
            from: windowStart,
            to: windowEnd,
            contentKey: contentKey,
            sessionFolder: 7,
            sensorUUID: UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283"),
            validate: true
        )
        let clip = result.clip
        #expect(clip.sessionFolder == 7)
        #expect(clip.contentKey == contentKey)
        #expect(clip.mediaSequence == 1001)
        #expect(clip.sealInitializationSegments)
        #expect(result.startDate == origin)
        #expect(result.requestedEndDate <= windowEnd.addingTimeInterval(0.04))

        // Tracks: one HEVC video track named `high` and one Opus audio track named `audio1`.
        #expect(clip.tracks.map(\.name) == ["high", "audio1"])
        #expect(clip.tracks.map(\.kind) == [.video, .audio])
        let videoTrack = clip.tracks[0]
        let audioTrack = clip.tracks[1]

        // Box structure of initialization and media segments.
        #expect(HKSVFMP4.parseBoxes(in: videoTrack.initializationSegment).map(\.type) == ["ftyp", "moov"])
        #expect(HKSVFMP4.parseBoxes(in: audioTrack.initializationSegment).map(\.type) == ["ftyp", "moov"])
        for (track, expectedSegmentCount) in [(videoTrack, 2), (audioTrack, 2)] {
            #expect(track.segments.count == expectedSegmentCount)
            #expect(track.segments.map(\.sequence) == [1001, 1002])
            for segment in track.segments {
                let data = try #require(segment.data)
                #expect(HKSVFMP4.parseBoxes(in: data).map(\.type) == ["styp", "moof", "mdat"])
                #expect(segment.duration > 0 && segment.duration <= 4.0 + 0.2)
            }
            #expect(track.segments[0].duration > 3.8 && track.segments[0].duration <= 4.2)
            let total = track.segments.reduce(0.0) { $0 + $1.duration }
            let expectedTotal = windowEnd.timeIntervalSince(origin)
            #expect(abs(total - expectedTotal) < 0.15, "track \(track.name) durations \(track.segments.map(\.duration)) sum \(total) vs \(expectedTotal)")
        }
        // The final video segment is a shorter partial segment ending at the window end.
        #expect(videoTrack.segments[1].duration < 4.0)
        #expect(audioTrack.segments[1].duration > 0.5 && audioTrack.segments[1].duration < 1.3)

        // Target duration covers the longest segment.
        let longestSegment = clip.tracks.flatMap(\.segments).map(\.duration).max() ?? 0
        #expect(clip.targetDuration == max(1, Int((longestSegment - 1e-6).rounded(.up))))
        #expect(clip.targetDuration >= 4 && clip.targetDuration <= 5)

        // MARK: Multivariant playlist
        let playlist = clip.multivariantPlaylist
        #expect(playlist.hasPrefix("#EXTM3U\n#EXT-X-VERSION:11\n#EXT-X-INDEPENDENT-SEGMENTS\n"))
        #expect(playlist.contains("#EXT-X-SESSION-KEY:METHOD=AES-256-GCM,URI=\"\(contentKey.keyURI)\"\n"))
        #expect(playlist.contains("#EXT-X-SESSION-DATA:DATA-ID=\"com.apple.homekit.sensor-id\",VALUE=\"A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283\"\n"))
        #expect(playlist.contains(
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"Camera Audio\",DEFAULT=YES,CHANNELS=\"1\",URI=\"audio1/index.m3u8\"\n"
        ))
        // The sealed date line decrypts to the clip origin timestamp.
        #expect(HAPCMAFTimestamp.iso8601Milliseconds(origin) == "2027-01-15T08:00:02.000Z")
        let sealedDate = try hksvRecordingOpenSealedDate(playlist: playlist, contentKey: contentKey)
        #expect(sealedDate == HAPCMAFTimestamp.iso8601Milliseconds(origin))

        let streamInf = try #require(hksvRecordingStreamInfAttributes(playlist: playlist))
        #expect(streamInf.uri == "high/index.m3u8")
        #expect(streamInf.attributes["RESOLUTION"] == "640x360")
        #expect(streamInf.attributes["AUDIO"] == "aud")
        let codecs = try #require(streamInf.attributes["CODECS"])
        #expect(codecs == "\(result.videoCodecString),Opus")
        #expect(result.videoCodecString.hasPrefix("hvc1.1.6.L"))
        #expect(result.videoCodecString.hasSuffix(".b0"))
        let bandwidth = try #require(streamInf.attributes["BANDWIDTH"].flatMap(Int.init))
        let averageBandwidth = try #require(streamInf.attributes["AVERAGE-BANDWIDTH"].flatMap(Int.init))
        #expect(bandwidth == result.bandwidth)
        #expect(averageBandwidth == result.averageBandwidth)
        #expect(bandwidth >= averageBandwidth)
        #expect(averageBandwidth > 0)
        // Bandwidth includes the stated audio bitrate (24 kbps) on top of the video bitrate.
        #expect(Double(averageBandwidth) > Double(configuration.audioBitRate))
        #expect(playlist.hasSuffix("high/index.m3u8\n"))

        // MARK: AVFoundation validation report
        let validation = try #require(result.validation)
        #expect(validation.segmentCount == 4)
        let videoValidation = try #require(validation.video)
        #expect(videoValidation.trackName == "high")
        #expect(videoValidation.sampleCount == selection.videoFrames.count)
        #expect(videoValidation.codecFourCC == "hvc1")
        #expect(videoValidation.naturalWidth == 640)
        #expect(videoValidation.naturalHeight == 360)
        #expect(videoValidation.presentationTimesMonotonic)
        #expect(abs(videoValidation.firstPresentationTime - firstVideoDate.timeIntervalSince(origin)) < 0.002)
        #expect(abs(videoValidation.endPresentationTime - lastVideoDate.addingTimeInterval(1.0 / 30.0).timeIntervalSince(origin)) < 0.02)
        let audioValidation = try #require(validation.audio)
        #expect(audioValidation.trackName == "audio1")
        #expect(audioValidation.codecFourCC == "opus")
        #expect(audioValidation.presentationTimesMonotonic)
        #expect(audioValidation.decodedAudioFrameCount > 0)
        #expect(audioValidation.sampleCount == audioValidation.decodedAudioFrameCount)
        let expectedAudioFrames = selection.audioPackets.count * 960
        #expect(audioValidation.decodedAudioFrameCount >= expectedAudioFrames - 4096)
        #expect(audioValidation.decodedAudioFrameCount <= expectedAudioFrames + 1)
        #expect(abs(audioValidation.firstPresentationTime - firstAudioDate.timeIntervalSince(origin)) < 0.002)
        #expect(abs(audioValidation.endPresentationTime - windowEnd.timeIntervalSince(origin)) < 0.05)
        #expect(validation.totalDuration <= 5.05 + 0.02)
        #expect(validation.totalDuration >= 4.9)

        // The standalone validator produces the same report, and `makeClip` returns the same clip.
        let secondReport = try await HKSVClipValidator.validate(clip)
        #expect(secondReport == validation)
        let plainClip = try await pipeline.makeClip(
            from: windowStart,
            to: windowEnd,
            contentKey: contentKey,
            sessionFolder: 7,
            sensorUUID: UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283"),
            validate: false
        )
        #expect(plainClip.tracks.map(\.name) == clip.tracks.map(\.name))
        #expect(plainClip.tracks.map { $0.segments.map(\.sequence) } == clip.tracks.map { $0.segments.map(\.sequence) })

        // NTP window API converts the same window.
        let ntpClip = try await pipeline.makeClip(
            ntpStart: HKSVFMP4.ntpTimestamp(from: windowStart),
            ntpStop: HKSVFMP4.ntpTimestamp(from: windowEnd),
            contentKey: contentKey,
            sessionFolder: 8,
            validate: false
        )
        #expect(ntpClip.sessionFolder == 8)
        #expect(ntpClip.tracks.count == 2)

        // Invalid and empty windows throw.
        await #expect(throws: HKSVClipError.invalidWindow) {
            _ = try await pipeline.makeClip(from: windowEnd, to: windowStart, contentKey: contentKey, sessionFolder: 9)
        }
        await #expect(throws: HKSVClipError.emptyClip) {
            _ = try await pipeline.makeClip(
                from: base.addingTimeInterval(100),
                to: base.addingTimeInterval(110),
                contentKey: contentKey,
                sessionFolder: 9
            )
        }
    }

    // MARK: Default 1280x720 configuration with 4:3 source

    @Test func pipelineDefaultConfigurationEncodes720pFromFourByThreeCamera() async throws {
        let configuration = HKSVRecordingConfiguration()
        #expect(configuration.validationError == nil)
        let pipeline = try hksvRecordingMakePipeline(configuration: configuration)
        try await hksvRecordingFeedSynthetic(
            pipeline,
            seconds: 2.5,
            sourceWidth: 640,
            sourceHeight: 480
        )
        await pipeline.stop()

        let stats = await pipeline.bufferStatistics
        #expect(stats.videoFrameCount == 75)
        #expect(stats.audioPacketCount >= 125)
        #expect(stats.audioPacketCount <= 127)
        let frames = await pipeline.bufferedVideoFrames()
        #expect(frames.first?.wallClock == hksvRecordingBaseDate)
        #expect(frames.first?.isSyncSample == true)

        let result = try await pipeline.makeClipResult(
            from: hksvRecordingBaseDate,
            to: hksvRecordingBaseDate.addingTimeInterval(2.5),
            contentKey: hksvRecordingContentKey(),
            sessionFolder: 1,
            validate: true
        )
        let validation = try #require(result.validation)
        let video = try #require(validation.video)
        #expect(video.naturalWidth == 1280)
        #expect(video.naturalHeight == 720)
        #expect(video.sampleCount == 75)
        #expect(abs(video.endPresentationTime - 2.5) < 0.01)
        let audio = try #require(validation.audio)
        #expect(audio.decodedAudioFrameCount >= 125 * 960 - 4096)
        #expect(result.clip.tracks.map(\.name) == ["high", "audio1"])
        // 2.5 s of video -> one partial 4 s segment of 2.5 s.
        #expect(result.videoSegmentCount == 1)
        #expect(result.audioSegmentCount == 1)
        #expect(abs((result.videoSegmentDurations.first ?? 0) - 2.5) < 0.05)
        // Default 1280x720 2 Mbps + 24 kbps audio: average bitrate is in a plausible range.
        #expect(result.averageBandwidth > 100_000)
        #expect(result.bandwidth >= result.averageBandwidth)
        #expect(result.videoCodecString.hasPrefix("hvc1.1."))
        let streamInf = try #require(hksvRecordingStreamInfAttributes(playlist: result.clip.multivariantPlaylist))
        #expect(streamInf.attributes["RESOLUTION"] == "1280x720")
    }

    // MARK: Bounded memory over a longer run

    @Test func pipelineRingBufferStaysBoundedOverLongerRun() async throws {
        let configuration = HKSVRecordingConfiguration(
            videoWidth: 320,
            videoHeight: 180,
            framesPerSecond: 30,
            videoBitRate: 250_000,
            keyFrameIntervalDuration: 2.0,
            audioBitRate: 24_000,
            retainDuration: 3.0,
            maximumBufferBytes: 500_000,
            segmentDuration: 4.0
        )
        let pipeline = try hksvRecordingMakePipeline(configuration: configuration)
        let base = hksvRecordingBaseDate
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 15.0, sourceWidth: 640, sourceHeight: 360)

        // Still bounded while running, not only after stop.
        let midRun = await pipeline.bufferStatistics
        #expect(midRun.totalByteCount <= 500_000)
        #expect(midRun.bufferedDuration <= 3.0 + 0.05)

        await pipeline.stop()
        let stats = await pipeline.bufferStatistics
        #expect(await pipeline.encodedVideoFrameCount == 450)
        #expect(await pipeline.encodedAudioPacketCount >= 750)

        // 3 s retention at 30 fps with 2 s GOPs keeps at most ~3 s of video (aligned to a keyframe).
        #expect(stats.videoFrameCount <= 91)
        #expect(stats.videoFrameCount >= 60)
        #expect(stats.audioPacketCount <= 152)
        #expect(stats.audioPacketCount >= 148)
        #expect(stats.bufferedDuration <= 3.0 + 0.05)
        #expect(stats.videoBufferedDuration <= 3.0 + 0.02)
        #expect(stats.audioBufferedDuration <= 3.0 + 0.05)
        #expect(stats.totalByteCount <= 500_000)
        #expect(stats.totalByteCount == stats.videoByteCount + stats.audioByteCount)
        #expect(stats.droppedVideoFrameCount >= 450 - 91)
        #expect(stats.droppedAudioPacketCount >= 750 - 152)

        let frames = await pipeline.bufferedVideoFrames()
        #expect(frames.first?.isSyncSample == true)
        #expect(frames.last.map { $0.wallClock <= base.addingTimeInterval(15.0) } == true)
        #expect(frames.first.map { $0.wallClock >= base.addingTimeInterval(15.0 - 3.0 - 0.05) } == true)

        // A clip for the last 3 seconds still builds and validates.
        let result = try await pipeline.makeClipResult(
            from: base.addingTimeInterval(12.2),
            to: base.addingTimeInterval(14.9),
            contentKey: hksvRecordingContentKey(),
            sessionFolder: 1,
            validate: true
        )
        let clippedVideo = try #require(result.validation?.video)
        let clippedAudio = try #require(result.validation?.audio)
        #expect(clippedVideo.sampleCount > 0 && clippedVideo.presentationTimesMonotonic)
        #expect(clippedAudio.decodedAudioFrameCount > 0)
        #expect(result.startDate <= base.addingTimeInterval(12.2 + 1e-6))
        #expect(result.startDate >= base.addingTimeInterval(12.2 - 2.05))
    }

    // MARK: Anchor updates / stream restart

    @Test func pipelineUpdatesAnchorOnStreamRestart() async throws {
        let configuration = HKSVRecordingConfiguration(
            videoWidth: 320,
            videoHeight: 180,
            videoBitRate: 250_000,
            retainDuration: 10.0
        )
        let pipeline = try hksvRecordingMakePipeline(configuration: configuration)
        let base = hksvRecordingBaseDate
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 2.0, sourceWidth: 640, sourceHeight: 360)

        // Camera reconnects: timeline restarts at zero, wall clock is 5 s later.
        let restartDate = base.addingTimeInterval(5.0)
        await pipeline.updateWallClockAnchor(HKSVWallClockAnchor(wallClock: restartDate, mediaTime: .zero))
        #expect(await pipeline.wallClockAnchor == HKSVWallClockAnchor(wallClock: restartDate, mediaTime: .zero))
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 2.0, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()

        let frames = await pipeline.bufferedVideoFrames()
        let packets = await pipeline.bufferedAudioPackets()
        #expect(frames.count == 120)
        #expect(packets.count >= 197)
        #expect(packets.count <= 204)

        // First stream: base .. < base + 2 s. Second stream: base + 5 .. < base + 7 s.
        let firstStream = frames.filter { $0.wallClock < restartDate }
        let secondStream = frames.filter { $0.wallClock >= restartDate }
        #expect(firstStream.count == 60)
        #expect(secondStream.count == 60)
        #expect(firstStream.last!.wallClock < base.addingTimeInterval(2.0))
        #expect(secondStream.first!.wallClock == restartDate)
        #expect(secondStream.first!.isSyncSample == true) // forced keyframe after anchor update
        // Each stream's own media timeline restarts at zero.
        #expect(CMTimeCompare(secondStream.first!.mediaTime, .zero) == 0)
        #expect(CMTimeCompare(firstStream.first!.mediaTime, .zero) == 0)
        #expect(secondStream.first!.mediaTime == firstStream.first!.mediaTime)
        // Wall-clock mapping differs for identical media timestamps before/after the restart.
        #expect(secondStream.first!.wallClock.timeIntervalSince(firstStream.first!.wallClock) == 5.0)

        let secondAudio = packets.filter { $0.wallClock >= restartDate }
        #expect(secondAudio.count >= 99)
        #expect(secondAudio.first!.wallClock.timeIntervalSince(restartDate) < 0.021)
        // Audio timestamps re-anchor to the new chunk timeline as well.
        let firstAudioAfterUpdate = secondAudio.first!
        #expect(abs(firstAudioAfterUpdate.wallClock.timeIntervalSince(restartDate)) <= 1e-6)

        let stats = await pipeline.bufferStatistics
        #expect(abs(stats.bufferedDuration - 7.0) < 0.06)

        // Clips can be built independently from both sides of the restart.
        let firstClip = try await pipeline.makeClipResult(
            from: base.addingTimeInterval(0.2),
            to: base.addingTimeInterval(1.8),
            contentKey: hksvRecordingContentKey(),
            sessionFolder: 1,
            validate: true
        )
        #expect(firstClip.startDate == base) // keyframe at the start of stream one
        let firstVideo = try #require(firstClip.validation?.video)
        #expect(firstVideo.sampleCount == 54) // 0.0 ..< 1.8 s
        #expect(abs(firstVideo.endPresentationTime - 1.8) < 0.01)
        let firstAudioValidation = try #require(firstClip.validation?.audio)
        #expect(firstAudioValidation.decodedAudioFrameCount > 0)
        // Cross-track alignment lives in the container: video starts at the clip origin (tfdt 0)
        // while audio starts 0.2 s into the clip (9600 ticks at 48 kHz).
        let firstVideoData = try #require(firstClip.clip.tracks[0].segments[0].data)
        let firstAudioData = try #require(firstClip.clip.tracks[1].segments[0].data)
        #expect(hksvRecordingFirstTFDTTicks(in: firstVideoData) == 0)
        #expect(hksvRecordingFirstTFDTTicks(in: firstAudioData) == 9_600)
        // AVAssetReader rebases decoded audio output, so check its duration: 80 packets = 1.6 s.
        #expect(abs(firstAudioValidation.duration - 1.6) < 0.05)

        let secondClip = try await pipeline.makeClipResult(
            from: base.addingTimeInterval(5.2),
            to: base.addingTimeInterval(6.8),
            contentKey: hksvRecordingContentKey(),
            sessionFolder: 2,
            validate: true
        )
        #expect(secondClip.startDate == restartDate) // keyframe at the restart
        let secondVideo = try #require(secondClip.validation?.video)
        #expect(secondVideo.sampleCount == 54)
        #expect(secondVideo.firstPresentationTime == 0)
        #expect(abs(secondVideo.endPresentationTime - 1.8) < 0.01)
        let secondAudioValidation = try #require(secondClip.validation?.audio)
        #expect(secondAudioValidation.decodedAudioFrameCount > 0)
        let secondVideoData = try #require(secondClip.clip.tracks[0].segments[0].data)
        let secondAudioData = try #require(secondClip.clip.tracks[1].segments[0].data)
        #expect(hksvRecordingFirstTFDTTicks(in: secondVideoData) == 0)
        #expect(hksvRecordingFirstTFDTTicks(in: secondAudioData) == 9_600)
        #expect(abs(secondAudioValidation.duration - 1.6) < 0.05)
        // The second clip contains no samples from the first stream.
        #expect(secondClip.requestedEndDate <= base.addingTimeInterval(6.9))

        // A clip spanning the gap has video only on both sides of the gap and still validates.
        let spanning = try await pipeline.makeClipResult(
            from: base.addingTimeInterval(1.0),
            to: base.addingTimeInterval(6.0),
            contentKey: hksvRecordingContentKey(),
            sessionFolder: 3,
            validate: true
        )
        let spanningVideo = try #require(spanning.validation?.video)
        let spanningAudioValidation = try #require(spanning.validation?.audio)
        #expect(spanningVideo.sampleCount == 90) // 60 frames (0..<2 s) + 30 frames (5..<6 s)
        #expect(spanningVideo.presentationTimesMonotonic)
        // The muxer stores samples by duration (no empty gap samples), so the 3 s stream outage
        // is compressed: 90 frames at 1/30 s play for 3.0 s.
        #expect(abs(spanningVideo.duration - 3.0) < 0.02)
        #expect(spanningAudioValidation.decodedAudioFrameCount > 0)
        #expect(abs(spanningAudioValidation.duration - 2.0) < 0.05)
        // The spanning clip starts at the first keyframe (t=0), so video tfdt is 0 and the first
        // audio packet (t=1.0 s) is aligned at 48000 ticks on the 48 kHz audio timescale.
        let spanningVideoData = try #require(spanning.clip.tracks[0].segments[0].data)
        let spanningAudioData = try #require(spanning.clip.tracks[1].segments[0].data)
        #expect(hksvRecordingFirstTFDTTicks(in: spanningVideoData) == 0)
        #expect(hksvRecordingFirstTFDTTicks(in: spanningAudioData) == 48_000)
    }

    // MARK: Stop / start / reset

    @Test func pipelineStopStartAndResetLifecycle() async throws {
        let configuration = HKSVRecordingConfiguration(videoWidth: 320, videoHeight: 180, videoBitRate: 250_000)
        let pipeline = try hksvRecordingMakePipeline(configuration: configuration)
        let base = hksvRecordingBaseDate
        #expect(await pipeline.state == .running)
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 1.0, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()
        #expect(await pipeline.state == .stopped)
        let afterStop = await pipeline.bufferStatistics
        #expect(afterStop.videoFrameCount == 30)
        #expect(afterStop.audioPacketCount >= 50)

        // Ingestion is rejected while stopped.
        await #expect(throws: HKSVRecordingPipelineError.notRunning) {
            try await pipeline.ingest(
                pixelBuffer: hksvMakePixelBuffer(width: 640, height: 360, frameIndex: 99),
                timestamp: CMTime(value: 900_000, timescale: 90_000)
            )
        }
        await #expect(throws: HKSVRecordingPipelineError.notRunning) {
            try await pipeline.ingest(audio: hksvRecordingSineChunk(sampleIndex: 0), timestamp: .zero)
        }
        // Nonisolated feed is silently ignored while stopped.
        pipeline.feed(pixelBuffer: hksvMakePixelBuffer(width: 640, height: 360, frameIndex: 100), timestamp: .zero)
        pipeline.feed(audio: hksvRecordingSineChunk(sampleIndex: 0), timestamp: .zero)
        #expect(await pipeline.bufferStatistics.videoFrameCount == 30)

        // Resume with a new anchor 3 s later; buffered samples from before stop stay available.
        let resumeDate = base.addingTimeInterval(3.0)
        try await pipeline.start(anchor: HKSVWallClockAnchor(wallClock: resumeDate, mediaTime: .zero))
        #expect(await pipeline.state == .running)
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 1.0, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()
        let afterResume = await pipeline.bufferStatistics
        #expect(afterResume.videoFrameCount == 60)
        #expect(abs(afterResume.bufferedDuration - 4.0) < 0.06)
        let resumedFrames = await pipeline.bufferedVideoFrames().filter { $0.wallClock >= resumeDate }
        #expect(resumedFrames.count == 30)
        #expect(resumedFrames.first?.isSyncSample == true)

        // Starting a stopped pipeline without an anchor resumes with the existing anchor;
        // starting an already running pipeline is a no-op; passing an anchor updates it.
        try await pipeline.start()
        #expect(await pipeline.state == .running)
        try await pipeline.start()
        #expect(await pipeline.state == .running)
        try await pipeline.start(anchor: HKSVWallClockAnchor(wallClock: base.addingTimeInterval(9.0), mediaTime: .zero))
        #expect(await pipeline.state == .running)
        #expect(await pipeline.wallClockAnchor.wallClock == base.addingTimeInterval(9.0))
        // Reset clears samples, counters and encoder state.
        await pipeline.reset()
        let afterReset = await pipeline.bufferStatistics
        #expect(afterReset.videoFrameCount == 0)
        #expect(afterReset.audioPacketCount == 0)
        #expect(afterReset.totalByteCount == 0)
        #expect(afterReset.hasParameterSets == false)
        #expect(await pipeline.encodedVideoFrameCount == 0)
        #expect(await pipeline.encodedAudioPacketCount == 0)
        #expect(await pipeline.state == .running)

        // The pipeline keeps encoding after reset.
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 1.0, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()
        let afterSecondRun = await pipeline.bufferStatistics
        #expect(afterSecondRun.videoFrameCount == 30)
        let frames = await pipeline.bufferedVideoFrames()
        #expect(frames.first?.isSyncSample == true)
        #expect(frames.first?.wallClock == base.addingTimeInterval(9.0))
    }

    // MARK: Camera tap ingress queue

    @Test func pipelineFeedMethodsEncodeQueuedTapItems() async throws {
        let configuration = HKSVRecordingConfiguration(videoWidth: 320, videoHeight: 180, videoBitRate: 250_000)
        let pipeline = try hksvRecordingMakePipeline(configuration: configuration)
        let base = hksvRecordingBaseDate

        // Same path as CameraPipeline's decoded-frame / audio taps: nonisolated, synchronous.
        let decodedTap = pipeline.cameraDecodedFrameTap()
        let audioTap = pipeline.cameraAudioTap()
        for frameIndex in 0..<30 {
            let buffer = hksvMakePixelBuffer(width: 640, height: 360, frameIndex: frameIndex)
            decodedTap(buffer, CMTime(value: CMTimeValue(frameIndex * 3_000), timescale: 90_000))
        }
        for chunkIndex in 0..<50 {
            let chunk = hksvRecordingSineChunk(sampleIndex: chunkIndex * 480)
            audioTap(AudioTapChunk(
                chunk: chunk,
                timestamp: CMTime(value: CMTimeValue(chunkIndex * 480), timescale: 24_000)
            ))
        }
        // stop() drains everything still queued in the ingress queue before flushing encoders.
        await pipeline.stop()
        let stats = await pipeline.bufferStatistics
        #expect(stats.videoFrameCount == 30)
        #expect(stats.audioPacketCount >= 50)
        #expect(stats.audioPacketCount <= 52)
        #expect(stats.bufferedDuration > 0.9 && stats.bufferedDuration < 1.1)
        #expect(await pipeline.droppedIngressCounts.video == 0)
        #expect(await pipeline.droppedIngressCounts.audio == 0)
        let frames = await pipeline.bufferedVideoFrames()
        #expect(frames.first?.wallClock == base)
        #expect(frames.last.map { abs($0.wallClock.timeIntervalSince(base) - 29.0 / 30.0) < 1e-5 } == true)
    }
}
