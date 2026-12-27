import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

private func hksvSelectedConfiguration(
    width: UInt16 = 640,
    height: UInt16 = 360,
    frameRate: UInt8 = 30,
    bitrateKbps: UInt32 = 800,
    iframeIntervalMs: UInt32 = 1000,
    prebufferMs: UInt32 = 1000,
    audioCodec: HKSVAudioCodecType = .aacLC,
    audioRate: HKSVAudioSampleRate = .khz16,
    audioChannels: UInt8 = 1,
    audioBitrateKbps: UInt32 = 64
) -> HKSVSelectedRecordingConfiguration {
    HKSVSelectedRecordingConfiguration(
        recording: .default(prebufferMs: prebufferMs, fragmentMs: iframeIntervalMs),
        video: HKSVVideoRecordingConfiguration(
            codecType: .h264,
            profiles: [2],
            levels: [2],
            bitrateKbps: bitrateKbps,
            iframeIntervalMs: iframeIntervalMs,
            attributes: [HKSVVideoAttributes(width: width, height: height, frameRate: frameRate)]
        ),
        audio: HKSVAudioRecordingConfiguration(
            codecType: audioCodec,
            channels: audioChannels,
            bitrateMode: .variable,
            sampleRates: [audioRate],
            maxAudioBitrateKbps: audioBitrateKbps
        )
    )
}

private func hksvPipelineConfiguration(
    selected: HKSVSelectedRecordingConfiguration,
    audioEnabled: Bool = true
) throws -> HKSVRecordingPipelineConfiguration {
    try #require(HKSVRecordingPipelineConfiguration(selected: selected, audioEnabled: audioEnabled))
}

/// Feeds `seconds` of synthetic 30 fps BGRA video and 16 kHz mono AAC-ready sine audio.
private func feedSynthetic(
    _ pipeline: HKSVRecordingPipeline,
    seconds: Double,
    sourceWidth: Int,
    sourceHeight: Int,
    audioSampleRate: Double = 16_000,
    videoStartTimestamp: CMTime = .zero,
    framesPerSecond: Int = 30
) async throws {
    let frameCount = Int((seconds * Double(framesPerSecond)).rounded())
    let audioFrameCount = Int(audioSampleRate / 50) // 20 ms
    let totalAudioChunks = Int((seconds * 50).rounded())
    var audioChunkIndex = 0
    for frameIndex in 0..<frameCount {
        let pixelBuffer = hksvMakePixelBuffer(width: sourceWidth, height: sourceHeight, frameIndex: frameIndex)
        var mediaTime = CMTime(value: CMTimeValue(frameIndex * (90_000 / framesPerSecond)), timescale: 90_000)
        mediaTime = CMTimeAdd(mediaTime, videoStartTimestamp)
        try await pipeline.ingest(pixelBuffer: pixelBuffer, timestamp: mediaTime)

        let frameEnd = Double(frameIndex + 1) / Double(framesPerSecond)
        while audioChunkIndex < totalAudioChunks,
              Double(audioChunkIndex + 1) * 0.02 <= frameEnd + 1e-9 {
            let chunk = hksvRecordingSineChunk(
                sampleIndex: audioChunkIndex * audioFrameCount,
                frameCount: audioFrameCount,
                sampleRate: audioSampleRate
            )
            let timestamp = CMTime(
                value: CMTimeValue(audioChunkIndex * audioFrameCount),
                timescale: CMTimeScale(audioSampleRate)
            )
            try await pipeline.ingest(audio: chunk, timestamp: timestamp)
            audioChunkIndex += 1
        }
    }
    while audioChunkIndex < totalAudioChunks {
        let chunk = hksvRecordingSineChunk(
            sampleIndex: audioChunkIndex * audioFrameCount,
            frameCount: audioFrameCount,
            sampleRate: audioSampleRate
        )
        let timestamp = CMTime(
            value: CMTimeValue(audioChunkIndex * audioFrameCount),
            timescale: CMTimeScale(audioSampleRate)
        )
        try await pipeline.ingest(audio: chunk, timestamp: timestamp)
        audioChunkIndex += 1
    }
}

private func concatenate(_ initialization: Data, _ segments: [HKSVMediaSegment]) -> Data {
    var data = initialization
    for segment in segments {
        data.append(segment.data)
    }
    return data
}

extension HKSVRecordingTests {
    @Test func pipelineConfigurationDerivesFromSelectedConfiguration() throws {
        let selected = hksvSelectedConfiguration(
            width: 1920,
            height: 1080,
            bitrateKbps: 2000,
            iframeIntervalMs: 4000,
            prebufferMs: 4000
        )
        let configuration = try hksvPipelineConfiguration(selected: selected)
        #expect(configuration.videoWidth == 1920)
        #expect(configuration.videoHeight == 1080)
        #expect(configuration.framesPerSecond == 30)
        #expect(configuration.videoBitRate == 4_354_560)
        #expect(configuration.videoProfile == .high)
        #expect(configuration.fragmentDuration == 4)
        #expect(configuration.prebufferDuration == 4)
        #expect(configuration.retainedDuration == 12)
        #expect(configuration.audioEnabled)
        #expect(configuration.audioCodec == .aacLC)
        #expect(configuration.audioSampleRate == 16_000)
        #expect(configuration.audioChannels == 1)
        #expect(configuration.audioBitRate == 64_000)
        #expect(configuration.validationError == nil)
        #expect(configuration.h264Configuration.prioritizeEncodingSpeedOverQuality == false)

        // A hub-selected 16 kbps AAC-LC rate is raised to a clearer 64 kbps mono floor.
        let lowAudio = hksvSelectedConfiguration(
            width: 1920,
            height: 1080,
            bitrateKbps: 2000,
            iframeIntervalMs: 4000,
            prebufferMs: 4000,
            audioBitrateKbps: 16
        )
        #expect(try hksvPipelineConfiguration(selected: lowAudio).audioBitRate == 64_000)

        // Video-only configuration is allowed.
        let videoOnly = try hksvPipelineConfiguration(selected: selected, audioEnabled: false)
        #expect(videoOnly.audioEncoderConfiguration == nil)
        #expect(videoOnly.validationError == nil)

        // Non-H.264 codecs and odd dimensions are rejected.
        let hevc = HKSVSelectedRecordingConfiguration(
            recording: .default(),
            video: HKSVVideoRecordingConfiguration(
                codecType: .hevc,
                profiles: [0],
                levels: [0],
                bitrateKbps: 2000,
                iframeIntervalMs: 4000,
                attributes: [HKSVVideoAttributes(width: 1920, height: 1080, frameRate: 30)]
            ),
            audio: HKSVAudioRecordingConfiguration(codecType: .aacLC, channels: 1, bitrateMode: .variable, sampleRates: [.khz16])
        )
        #expect(HKSVRecordingPipelineConfiguration(selected: hevc) == nil)
        let odd = hksvSelectedConfiguration(width: 641, height: 360)
        #expect(HKSVRecordingPipelineConfiguration(selected: odd) == nil)
    }

    @Test func pipelineProducesPlayableFragmentedMP4WithAACAudio() async throws {
        let selected = hksvSelectedConfiguration(
            width: 640,
            height: 360,
            bitrateKbps: 800,
            iframeIntervalMs: 1000,
            prebufferMs: 1000
        )
        let configuration = try hksvPipelineConfiguration(selected: selected)
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)
        try await feedSynthetic(pipeline, seconds: 3.4, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()

        let initialization = try #require(await pipeline.initializationSegment)
        let segments = await pipeline.segments
        #expect(segments.count >= 3)
        #expect(await pipeline.state == .stopped)
        #expect(await pipeline.lastErrorDescription == nil)

        // Every emitted fragment starts with a keyframe (the only sync video sample in the fragment).
        for segment in segments {
            let video = try #require(segment.trackFragments.first(where: { $0.isVideo }))
            #expect(video.sampleCount > 0)
            #expect(video.syncSampleCount >= 1)
            let type = String(decoding: segment.data.dropFirst(4).prefix(4), as: UTF8.self)
            #expect(type == "moof")
        }
        #expect(segments.contains(where: { $0.containsAudio }))
        #expect(segments.map(\.sequenceNumber) == segments.indices.map { UInt32($0 + 1) })

        // Init segment contains ftyp + moov with avc1 and mp4a sample entries.
        let initText = String(decoding: initialization, as: UTF8.self)
        #expect(initText.contains("ftyp"))
        #expect(initText.contains("moov"))
        #expect(initText.contains("avc1"))
        #expect(initText.contains("mp4a"))

        // The concatenated init + fragments plays and decodes through AVFoundation.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hksv-pipeline-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try concatenate(initialization, segments).write(to: url)

        let asset = AVURLAsset(url: url)
        let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let audioTrack = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let naturalSize = try await videoTrack.load(.naturalSize)
        #expect(Int(naturalSize.width) == 640)
        #expect(Int(naturalSize.height) == 360)
        let duration = try await asset.load(.duration)
        #expect(CMTimeGetSeconds(duration) > 2.5)
        let audioFormats = try await audioTrack.load(.formatDescriptions)
        let audioFormat = try #require(audioFormats.first)
        #expect(CMFormatDescriptionGetMediaSubType(audioFormat) == kAudioFormatMPEG4AAC)

        let videoReader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoReader.add(videoOutput)
        #expect(videoReader.startReading())
        var decodedVideo = 0
        while videoReader.status == .reading {
            if let sample = videoOutput.copyNextSampleBuffer() {
                if CMSampleBufferGetImageBuffer(sample) != nil { decodedVideo += 1 }
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        #expect(videoReader.status == .completed)

        let audioReader = try AVAssetReader(asset: asset)
        let audioOutput = AVAssetReaderTrackOutput(
            track: audioTrack,
            outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM]
        )
        audioReader.add(audioOutput)
        #expect(audioReader.startReading())
        var decodedAudio = 0
        while audioReader.status == .reading {
            if let sample = audioOutput.copyNextSampleBuffer() {
                let frames = CMSampleBufferGetNumSamples(sample)
                if frames > 0 { decodedAudio += frames }
            } else {
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        #expect(audioReader.status == .completed)
        #expect(decodedVideo >= 90)
        #expect(decodedAudio >= 40_000)
    }

    @Test func pipeline1080pSelectedConfigurationProduces1080pVideo() async throws {
        let selected = hksvSelectedConfiguration(
            width: 1920,
            height: 1080,
            bitrateKbps: 2000,
            iframeIntervalMs: 1000,
            prebufferMs: 1000,
            audioRate: .khz16
        )
        let configuration = try hksvPipelineConfiguration(selected: selected)
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)
        // 1280x720 source scaled up to the hub-selected 1080p output (e.g. a 720p camera).
        try await feedSynthetic(pipeline, seconds: 1.1, sourceWidth: 1280, sourceHeight: 720)
        await pipeline.stop()
        let initialization = try #require(await pipeline.initializationSegment)
        let segments = await pipeline.segments
        #expect(!segments.isEmpty)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hksv-pipeline-1080-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try concatenate(initialization, segments).write(to: url)
        let asset = AVURLAsset(url: url)
        let videoTrack = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await videoTrack.load(.naturalSize)
        #expect(Int(size.width) == 1920)
        #expect(Int(size.height) == 1080)
        let formats = try await videoTrack.load(.formatDescriptions)
        let format = try #require(formats.first)
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        #expect(dimensions.width == 1920)
        #expect(dimensions.height == 1080)
    }

    @Test func pipelineAttachReturnsInitializationPrebufferAndLiveSegments() async throws {
        let selected = hksvSelectedConfiguration(
            width: 640,
            height: 360,
            iframeIntervalMs: 1000,
            prebufferMs: 1000
        )
        let configuration = try hksvPipelineConfiguration(selected: selected)
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)

        // Attach before any media exists: the stream receives initialization then segments.
        let early = await pipeline.attachStream()
        #expect(early.initializationSegment == nil)
        #expect(early.bufferedSegments.isEmpty)
        let earlyEvents = Task { () -> [HKSVRecordingEvent] in
            var events: [HKSVRecordingEvent] = []
            for await event in early.events {
                events.append(event)
                if events.count >= 2 { break }
            }
            return events
        }
        try await feedSynthetic(pipeline, seconds: 1.4, sourceWidth: 640, sourceHeight: 360)
        let earlyCollected = await earlyEvents.value
        #expect(earlyCollected.count == 2)
        if case .initialization(let data) = earlyCollected[0] {
            #expect(!data.isEmpty)
        } else {
            Issue.record("first event was not initialization")
        }
        if case .segment(let segment) = earlyCollected[1] {
            #expect(segment.containsVideo)
        } else {
            Issue.record("second event was not a segment")
        }
        await pipeline.detachStream(id: early.id)

        // A hub opening later receives the initialization segment plus prebuffer fragments.
        let late = await pipeline.attachStream()
        #expect(late.initializationSegment != nil)
        #expect(!late.bufferedSegments.isEmpty)
        #expect(late.bufferedSegments.count <= 2)
        // Live segments continue after the buffered ones.
        let liveTask = Task { () -> HKSVRecordingEvent? in
            for await event in late.events {
                if case .segment = event { return event }
            }
            return nil
        }
        try await feedSynthetic(
            pipeline,
            seconds: 1.2,
            sourceWidth: 640,
            sourceHeight: 360,
            videoStartTimestamp: CMTime(value: 1_400 * 3_000, timescale: 90_000)
        )
        let liveEvent = await liveTask.value
        if case .segment(let segment)? = liveEvent {
            #expect(segment.containsVideo)
        } else {
            Issue.record("no live segment event delivered")
        }
        await pipeline.stop()
    }

    @Test func pipelineAudioDisabledProducesVideoOnlyFragments() async throws {
        let selected = hksvSelectedConfiguration(iframeIntervalMs: 1000, prebufferMs: 0)
        let configuration = try hksvPipelineConfiguration(selected: selected, audioEnabled: false)
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)
        try await feedSynthetic(pipeline, seconds: 1.4, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()
        let segments = await pipeline.segments
        #expect(!segments.isEmpty)
        #expect(segments.allSatisfy { $0.containsVideo && !$0.containsAudio })
        #expect(await pipeline.encodedAudioPacketCount == 0)
        let initialization = try #require(await pipeline.initializationSegment)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hksv-pipeline-noaudio-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try concatenate(initialization, segments).write(to: url)
        let asset = AVURLAsset(url: url)
        #expect(try await asset.loadTracks(withMediaType: .video).count == 1)
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
    }

    @Test func pipelineMatchesFragmentTimingToSourceFrameCadence() async throws {
        let selected = hksvSelectedConfiguration(
            width: 640,
            height: 360,
            bitrateKbps: 600,
            iframeIntervalMs: 1000,
            prebufferMs: 1000
        )
        let configuration = try hksvPipelineConfiguration(selected: selected)
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)
        // A 25 fps camera feeding a 30 fps recording configuration: sample durations must match
        // the camera's real 40 ms cadence, with no gap between consecutive fragments.
        try await feedSynthetic(
            pipeline,
            seconds: 2.8,
            sourceWidth: 640,
            sourceHeight: 360,
            framesPerSecond: 25
        )
        await pipeline.stop()

        let segments = await pipeline.segments
        let videoFragments = segments.compactMap { $0.trackFragments.first(where: \.isVideo) }
        #expect(videoFragments.count >= 3)
        for fragment in videoFragments {
            let durationTicks = CMTimeConvertScale(fragment.duration, timescale: 90_000, method: .roundTowardZero).value
            #expect(durationTicks == Int64(fragment.sampleCount) * 3_600)
        }
        for (previous, next) in zip(videoFragments, videoFragments.dropFirst()) {
            let durationTicks = UInt64(CMTimeConvertScale(previous.duration, timescale: 90_000, method: .roundTowardZero).value)
            #expect(previous.baseMediaDecodeTime + durationTicks == next.baseMediaDecodeTime)
        }
        let initialization = try #require(await pipeline.initializationSegment)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hksv-pipeline-25fps-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try concatenate(initialization, segments).write(to: url)
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        #expect(abs(CMTimeGetSeconds(duration) - 2.8) < 0.2)
    }

    @Test func pipelineSignalsFailureAndRestartsOnTimestampRegression() async throws {
        let selected = hksvSelectedConfiguration(iframeIntervalMs: 1000, prebufferMs: 1000)
        let configuration = try hksvPipelineConfiguration(selected: selected)
        let pipeline = try HKSVRecordingPipeline(configuration: configuration)
        let attachment = await pipeline.attachStream()
        let failureTask = Task { () -> HKSVRecordingEvent? in
            for await event in attachment.events {
                if case .failed = event { return event }
            }
            return nil
        }
        try await feedSynthetic(pipeline, seconds: 1.1, sourceWidth: 640, sourceHeight: 360)
        // Camera reconnect: presentation timestamps restart at zero.
        try await feedSynthetic(pipeline, seconds: 1.2, sourceWidth: 640, sourceHeight: 360)
        let failure = await failureTask.value
        if case .failed? = failure {
            // expected
        } else {
            Issue.record("pipeline did not signal failure on timestamp regression")
        }
        // The restarted pipeline produces a fresh initialization segment and keyframe-aligned fragments.
        let restartedInit = try #require(await pipeline.initializationSegment)
        #expect(!restartedInit.isEmpty)
        #expect(await pipeline.segments.count >= 1)
        await pipeline.stop()
    }
}
