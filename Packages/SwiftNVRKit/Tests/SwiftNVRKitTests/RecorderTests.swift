import AVFoundation
import CoreMedia
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("StreamRecorder")
struct RecorderTests {
    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftNVRRecorderTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func mp4Files(in directory: URL, cameraID: String) -> [URL] {
        let cameraDirectory = directory.appendingPathComponent(cameraID, isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: cameraDirectory, includingPropertiesForKeys: nil)) ?? []
        return items
            .filter { $0.pathExtension.lowercased() == "mp4" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func frameTime(_ index: Int) -> CMTime {
        CMTime(value: CMTimeValue(index), timescale: 15)
    }

    private func makeStream() throws -> H264TestEncoder.Stream {
        try H264TestEncoder.makeStream(width: 640, height: 360, frameCount: 30)
    }

    private func feed(_ stream: H264TestEncoder.Stream, index: Int, into recorder: StreamRecorder) {
        let accessUnit = index == 0 ? [stream.sps, stream.pps] + stream.accessUnits[index] : stream.accessUnits[index]
        recorder.append(accessUnit: accessUnit, timestamp: frameTime(index))
    }

    private func loadAsset(from url: URL) async throws -> (hasVideoTrack: Bool, duration: TimeInterval) {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.load(.tracks)
        let duration = try await asset.load(.duration)
        return (tracks.contains { $0.mediaType == .video }, duration.seconds)
    }

    /// Opens the file with AVFoundation and decodes a frame, which fails if the clip does not
    /// start on a keyframe or its sample attachments are wrong (e.g. black/unplayable clips).
    private func decodesFrame(from url: URL) async throws -> Bool {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let time = CMTime(seconds: min(0.2, max(0, duration / 2)), preferredTimescale: 600)
        let image = try await generator.image(at: time).image
        return image.width > 0 && image.height > 0
    }

    @Test("off mode ignores access units and creates no files")
    func offModeWritesNothing() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let recorder = StreamRecorder(cameraID: "off-cam", mode: .off, directory: directory)
        for index in stream.accessUnits.indices {
            feed(stream, index: index, into: recorder)
        }
        recorder.setObjectsActive(true, at: frameTime(10))
        recorder.finish()

        #expect(mp4Files(in: directory, cameraID: "off-cam").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("off-cam").path))
        #expect(!recorder.isRecording)
    }

    @Test("continuous mode writes a valid playable mp4")
    func continuousModeWritesValidMP4() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let recorder = StreamRecorder(cameraID: "cont-cam", mode: .continuous, directory: directory, segmentDuration: 60)
        for index in stream.accessUnits.indices {
            feed(stream, index: index, into: recorder)
        }
        recorder.finish()
        #expect(!recorder.isRecording)

        let files = mp4Files(in: directory, cameraID: "cont-cam")
        #expect(!files.isEmpty)

        var sawValidFile = false
        for file in files {
            let asset = try await loadAsset(from: file)
            if asset.hasVideoTrack && asset.duration > 0.5 {
                sawValidFile = true
                #expect(try await decodesFrame(from: file))
            }
        }
        #expect(sawValidFile)
    }

    @Test("continuous mode records a playable AAC audio track")
    func continuousModeRecordsAudio() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let recorder = StreamRecorder(cameraID: "audio-cam", mode: .continuous, directory: directory, segmentDuration: 60)
        recorder.configureAudio(sampleRate: 16000, channels: 1)

        // 40 AAC-sized PCM chunks of 1024 samples each (~2.56 s at 16 kHz).
        let frames = 1024
        var tone = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            tone[i] = Float(sin(Double(i) * 2 * Double.pi * 440 / 16000)) * 0.2
        }
        let toneData = tone.withUnsafeBufferPointer { Data(buffer: $0) }
        for chunkIndex in 0..<40 {
            let timestamp = CMTime(value: CMTimeValue(chunkIndex * frames), timescale: 16000)
            recorder.appendAudio(AudioChunk(sampleRate: 16000, channels: [toneData], frameCount: frames), timestamp: timestamp)
            if chunkIndex % 3 == 0, chunkIndex / 3 < stream.accessUnits.count {
                feed(stream, index: chunkIndex / 3, into: recorder)
            }
        }
        recorder.finish()

        let files = mp4Files(in: directory, cameraID: "audio-cam")
        #expect(files.count == 1)
        let file = try #require(files.first)
        let asset = AVURLAsset(url: file)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        #expect(!videoTracks.isEmpty)
        #expect(!audioTracks.isEmpty)
        #expect(duration.seconds > 1.5)

        // Decode the AAC track to confirm the audio is actually usable.
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: try #require(audioTracks.first),
            outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM]
        )
        reader.add(output)
        #expect(reader.startReading())
        var audioFrames = 0
        while let sample = output.copyNextSampleBuffer() {
            audioFrames += CMSampleBufferGetNumSamples(sample)
        }
        #expect(audioFrames > 1000)
    }

    @Test("continuous mode skips leading inter frames until a keyframe")
    func continuousModeStartsOnKeyframe() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let keyframeUnit = stream.accessUnits[0]
        let nonKeyframeUnit = stream.accessUnits[1]
        let recorder = StreamRecorder(cameraID: "key-cam", mode: .continuous, directory: directory, segmentDuration: 60)

        // Feed inter frames (not starting with a keyframe) before the first keyframe.
        for index in 0..<4 {
            recorder.append(accessUnit: nonKeyframeUnit, timestamp: frameTime(index))
        }
        recorder.append(accessUnit: [stream.sps, stream.pps] + keyframeUnit, timestamp: frameTime(4))
        for index in 5..<min(12, stream.accessUnits.count) {
            recorder.append(accessUnit: stream.accessUnits[index], timestamp: frameTime(index))
        }
        recorder.finish()

        let files = mp4Files(in: directory, cameraID: "key-cam")
        #expect(files.count == 1)
        if let file = files.first {
            #expect(try await decodesFrame(from: file))
        }
    }

    @Test("continuous mode rotates files at the segment duration")
    func continuousModeRotatesSegments() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let recorder = StreamRecorder(cameraID: "rot-cam", mode: .continuous, directory: directory, segmentDuration: 0.6)
        for index in stream.accessUnits.indices {
            feed(stream, index: index, into: recorder)
        }
        recorder.finish()

        let files = mp4Files(in: directory, cameraID: "rot-cam")
        #expect(files.count >= 2)
        for file in files {
            let asset = try await loadAsset(from: file)
            #expect(asset.hasVideoTrack)
            #expect(asset.duration > 0)
        }
    }

    @Test("events mode records pre-roll, active time and post-roll")
    func eventsModeRecordsPreAndPostRoll() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let cameraID = "event-cam"
        let recorder = StreamRecorder(
            cameraID: cameraID,
            mode: .events,
            directory: directory,
            segmentDuration: 10,
            preRoll: 0.5,
            postRoll: 0.5
        )

        // Frames 0...8 (0 ... 0.533 s) arrive before any activation.
        for index in 0..<9 {
            feed(stream, index: index, into: recorder)
        }
        #expect(mp4Files(in: directory, cameraID: cameraID).isEmpty)
        #expect(!recorder.isRecording)

        // Activate at frame 9 (0.6 s): pre-roll window starts at 0.1 s (frame 2).
        recorder.setObjectsActive(true, at: frameTime(9))
        #expect(recorder.isRecording)

        for index in 9..<stream.accessUnits.count {
            if index == 15 {
                // Deactivate at frame 15 (1.0 s): recording continues until 1.5 s (frame 22).
                recorder.setObjectsActive(false, at: frameTime(index))
            }
            feed(stream, index: index, into: recorder)
        }
        recorder.finish()
        #expect(!recorder.isRecording)

        let files = mp4Files(in: directory, cameraID: cameraID)
        #expect(files.count >= 1)

        var totalDuration: TimeInterval = 0
        for file in files {
            let asset = try await loadAsset(from: file)
            #expect(asset.hasVideoTrack)
            totalDuration += asset.duration
        }
        // Expected: frames 2...22 = 21 frames at 15 fps = 1.4 s. Use loose bounds.
        #expect(totalDuration > 0.8)
        #expect(totalDuration < 2.0)
    }

    @Test("events mode stops after post-roll when inactive is reported repeatedly")
    func eventsModeRepeatedInactiveDoesNotExtendPostRoll() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let cameraID = "repeat-inactive-cam"
        let recorder = StreamRecorder(
            cameraID: cameraID,
            mode: .events,
            directory: directory,
            segmentDuration: 10,
            preRoll: 0.5,
            postRoll: 0.5
        )
        for index in 0..<9 {
            feed(stream, index: index, into: recorder)
        }
        recorder.setObjectsActive(true, at: frameTime(9))
        #expect(recorder.isRecording)

        for index in 9..<stream.accessUnits.count {
            if index >= 15 {
                // Mimic the pipeline reporting the current inactive state on every frame.
                recorder.setObjectsActive(false, at: frameTime(index))
            }
            feed(stream, index: index, into: recorder)
        }

        // Deactivated at frame 15 (1.0 s) with 0.5 s post-roll => writer must finish at frame 22.
        #expect(!recorder.isRecording)
        recorder.finish()

        let files = mp4Files(in: directory, cameraID: cameraID)
        #expect(files.count == 1)
        if let file = files.first {
            let asset = try await loadAsset(from: file)
            // ~frames 2...22 = 1.4 s, not the full 2.0 s stream.
            #expect(asset.duration > 0.8)
            #expect(asset.duration < 1.8)
        }
    }

    @Test("events mode with no activation ever writes no files")
    func eventsModeWithoutActivityWritesNothing() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try makeStream()
        let recorder = StreamRecorder(cameraID: "idle-cam", mode: .events, directory: directory, segmentDuration: 10, preRoll: 0.5, postRoll: 0.5)
        for index in stream.accessUnits.indices {
            feed(stream, index: index, into: recorder)
        }
        recorder.finish()

        #expect(mp4Files(in: directory, cameraID: "idle-cam").isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("idle-cam").path))
    }

    @Test("continuous mode writes a valid playable H.265 mp4 in pass-through mode")
    func continuousModeWritesValidHEVCMP4() async throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let stream = try H265TestEncoder.makeStream(width: 640, height: 360, frameCount: 20)
        let recorder = StreamRecorder(cameraID: "hevc-cam", mode: .continuous, directory: directory, segmentDuration: 60)
        recorder.configureVideo(codec: .h265)
        for index in stream.accessUnits.indices {
            let accessUnit = index == 0 ? [stream.vps, stream.sps, stream.pps] + stream.accessUnits[index] : stream.accessUnits[index]
            recorder.append(accessUnit: accessUnit, timestamp: frameTime(index))
        }
        recorder.finish()

        let files = mp4Files(in: directory, cameraID: "hevc-cam")
        #expect(files.count == 1)
        let file = try #require(files.first)
        let asset = AVURLAsset(url: file)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        let track = try #require(videoTracks.first)
        let descriptions = try await track.load(.formatDescriptions)
        let format = try #require(descriptions.first)
        #expect(CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC)
        let size = CMVideoFormatDescriptionGetDimensions(format)
        #expect(size.width == 640)
        #expect(size.height == 360)
        #expect(try await decodesFrame(from: file))
    }

    @Test("events mode clears stale pre-roll when HEVC parameter sets change")
    func eventsModeClearsPreRollOnHEVCParameterSetChange() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let streamA = try H265TestEncoder.makeStream(width: 640, height: 360, frameCount: 5)
        let streamB = try H265TestEncoder.makeStream(width: 320, height: 180, frameCount: 3)
        let recorder = StreamRecorder(
            cameraID: "hevc-fmt-cam",
            mode: .events,
            directory: directory,
            segmentDuration: 10,
            preRoll: 5,
            postRoll: 1
        )
        recorder.configureVideo(codec: .h265)
        for index in streamA.accessUnits.indices {
            let unit = index == 0 ? [streamA.vps, streamA.sps, streamA.pps] + streamA.accessUnits[index] : streamA.accessUnits[index]
            recorder.append(accessUnit: unit, timestamp: frameTime(index))
        }
        // New resolution parameter-set update must drop old-format pre-roll so activation
        // before a new keyframe does not write 640x360 samples under a 320x180 header.
        recorder.append(accessUnit: [streamB.vps, streamB.sps, streamB.pps], timestamp: frameTime(6))
        recorder.setObjectsActive(true, at: frameTime(6))
        #expect(!recorder.isRecording)
        recorder.finish()
        #expect(mp4Files(in: directory, cameraID: "hevc-fmt-cam").isEmpty)
    }
}
