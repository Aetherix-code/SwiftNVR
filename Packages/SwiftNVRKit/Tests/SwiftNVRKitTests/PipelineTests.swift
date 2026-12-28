import AudioToolbox
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreAudioTypes
import Foundation
import Network
import Testing
@testable import SwiftNVRKit

/// Thread-safe collector for tap callbacks (taps run on the pipeline's reader task).
private final class LockedValues<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Value] = []

    func append(_ value: Value) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// Produces raw AAC-LC frames with AVAudioConverter so the AAC audio path can be exercised
/// without camera fixtures.
private enum AACTestEncoder {
    static func makeFrames(
        sampleRate: Double,
        channels: AVAudioChannelCount,
        frameCount: Int
    ) throws -> (config: Data, frames: [Data]) {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: channels,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let inputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: channels,
            interleaved: false
        ),
            let outputFormat = AVAudioFormat(streamDescription: &asbd),
            let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
            let pcm = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(frameCount)),
            let channelData = pcm.floatChannelData else {
            throw NSError(domain: "AACTestEncoder", code: 1)
        }
        pcm.frameLength = AVAudioFrameCount(frameCount)
        for channel in 0..<Int(channels) {
            for index in 0..<frameCount {
                channelData[channel][index] = 0.2 * Float(sin(Double(index) * 2 * .pi * 440 / sampleRate))
            }
        }
        let compressed = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: 32, maximumPacketSize: 2048)
        var supplied = false
        let status = converter.convert(to: compressed, error: nil) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return pcm
        }
        guard status == .haveData || status == .inputRanDry || status == .endOfStream,
              let descriptions = compressed.packetDescriptions else {
            throw NSError(domain: "AACTestEncoder", code: 2)
        }
        let base = compressed.data.assumingMemoryBound(to: UInt8.self)
        var frames: [Data] = []
        for index in 0..<Int(compressed.packetCount) {
            let description = descriptions[index]
            frames.append(Data(bytes: base + Int(description.mStartOffset), count: Int(description.mDataByteSize)))
        }
        return (converter.magicCookie ?? Data(), frames)
    }
}

@Suite("Pipeline")
struct PipelineTests {
    private func makePackets(for stream: H264TestEncoder.Stream) -> [Data] {
        var sequence: UInt16 = 1
        var timestamp: UInt32 = 90000
        var packets: [Data] = []
        for (index, accessUnit) in stream.accessUnits.enumerated() {
            let nals = index == 0 ? [stream.sps, stream.pps] + accessUnit : accessUnit
            packets += RTPTestPacketizer.packets(for: nals, timestamp: timestamp, sequenceStart: &sequence)
            timestamp += 3000
        }
        return packets
    }

    @Test("tracker confirms, matches and ages out tracks")
    func trackerLifecycle() {
        var tracker = ObjectTracker(iouThreshold: 0.3, maxMissedFrames: 2, minFramesToConfirm: 2)
        let box = CGRect(x: 0.2, y: 0.2, width: 0.2, height: 0.4)
        let person = Detection(objectClass: .person, confidence: 0.9, boundingBox: box)

        // Frame 1: a single sighting is not confirmed yet.
        var output = tracker.update(detections: [person])
        #expect(output.events.isEmpty)
        #expect(output.active.isEmpty)

        // Frame 2: confirmed and started.
        output = tracker.update(detections: [person])
        #expect(output.events.map(\.kind) == [.started])
        let trackID = try! #require(output.active.first?.id)

        // A detection of another class never matches the person track.
        let animal = Detection(objectClass: .animal, confidence: 0.8, boundingBox: box)
        output = tracker.update(detections: [animal])
        #expect(output.active.map(\.id) == [trackID])

        // Two more frames without the person end the track (maxMissedFrames = 2).
        var ended: [TrackerEvent] = []
        for _ in 0..<3 {
            ended += tracker.update(detections: []).events.filter { $0.kind == .ended }
        }
        #expect(ended.contains { $0.track.id == trackID })
        #expect(tracker.activeTracks.isEmpty)
    }

    @Test("tracker keeps a person and an animal in the same frame as separate tracks")
    func trackerTracksMultipleClasses() {
        var tracker = ObjectTracker(iouThreshold: 0.3, maxMissedFrames: 2, minFramesToConfirm: 2)
        let personBox = CGRect(x: 0.1, y: 0.2, width: 0.2, height: 0.4)
        let animalBox = CGRect(x: 0.55, y: 0.5, width: 0.15, height: 0.2)
        let person = Detection(objectClass: .person, confidence: 0.94, boundingBox: personBox, tags: ["face"])
        let animal = Detection(objectClass: .animal, confidence: 0.81, boundingBox: animalBox)

        // Frame 1: unconfirmed.
        var output = tracker.update(detections: [person, animal])
        #expect(output.active.isEmpty)

        // Frame 2: both confirmed, each with its own id and class.
        output = tracker.update(detections: [person, animal])
        #expect(output.events.map(\.kind) == [.started, .started])
        #expect(output.active.count == 2)
        #expect(Set(output.active.map(\.objectClass)) == [.person, .animal])
        #expect(output.active.count == Set(output.active.map(\.id)).count)
        #expect(output.active.first(where: { $0.objectClass == .person })?.tags == ["face"])

        // The animal leaves: it stays active for maxMissedFrames, then drops out
        // while the person keeps tracking alone.
        for _ in 0..<3 {
            output = tracker.update(detections: [person])
        }
        #expect(output.active.map(\.objectClass) == [.person])
    }

    @Test("tracker never confirms a parked vehicle")
    func trackerIgnoresParkedVehicle() {
        var tracker = ObjectTracker(iouThreshold: 0.3, maxMissedFrames: 2, minFramesToConfirm: 2, staticVehicleFrames: 5)
        let box = CGRect(x: 0.3, y: 0.4, width: 0.3, height: 0.2)
        let vehicle = Detection(objectClass: .vehicle, confidence: 0.9, boundingBox: box)

        // Many frames of the exact same box: no start, no active track.
        for _ in 0..<20 {
            let output = tracker.update(detections: [vehicle])
            #expect(output.events.isEmpty)
            #expect(output.active.isEmpty)
        }
    }

    @Test("tracker confirms a moving vehicle and ends it when it stops")
    func trackerVehicleMoveThenStop() {
        var tracker = ObjectTracker(iouThreshold: 0.3, maxMissedFrames: 2, minFramesToConfirm: 2, staticVehicleFrames: 3)
        func vehicle(at x: Double) -> Detection {
            Detection(objectClass: .vehicle, confidence: 0.9, boundingBox: CGRect(x: x, y: 0.4, width: 0.3, height: 0.2))
        }

        // First sighting is unconfirmed; moving into the second frame confirms it.
        var output = tracker.update(detections: [vehicle(at: 0.1)])
        #expect(output.events.isEmpty)
        output = tracker.update(detections: [vehicle(at: 0.2)])
        #expect(output.events.map(\.kind) == [.started])
        #expect(output.active.count == 1)

        // Keeps updating while it moves.
        output = tracker.update(detections: [vehicle(at: 0.3)])
        #expect(output.events.map(\.kind) == [.updated])

        // Parked: ends after staticVehicleFrames still frames, then stays suppressed
        // instead of starting a new track every frame.
        var kinds: [TrackerEventKind] = []
        for _ in 0..<10 {
            kinds += tracker.update(detections: [vehicle(at: 0.3)]).events.map(\.kind)
        }
        #expect(kinds.filter { $0 == .ended }.count == 1)
        #expect(kinds.last == .ended)
        #expect(tracker.activeTracks.isEmpty)

        // Driving off again clears the suppression and confirms a fresh track.
        _ = tracker.update(detections: [vehicle(at: 0.45)])
        output = tracker.update(detections: [vehicle(at: 0.55)])
        #expect(output.events.map(\.kind) == [.started])
        #expect(output.active.count == 1)
    }

    @Test("pipeline: RTSP camera → VideoToolbox → Vision detection → tracked events")
    func pipelineEndToEnd() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 14, drawText: true)
        let packets = makePackets(for: stream)

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: packets)
        let port = try await camera.start()
        defer { camera.stop() }

        var settings = AppSettings()
        settings.enabledObjects = [.text]
        settings.confidence = 0.3
        settings.minObjectSize = 0
        settings.detectionFPS = 30

        let pipeline = CameraPipeline(
            name: "Test Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: settings
        )

        var sawStreaming = false
        var previews = 0
        var maxActive = 0
        var started: [TrackerEvent] = []
        var ended: [TrackerEvent] = []
        var finalStatus: PipelineStatus = .connecting

        for await update in pipeline.updates() {
            if case .streaming = update.status { sawStreaming = true }
            finalStatus = update.status
            if update.frame != nil { previews += 1 }
            maxActive = max(maxActive, update.activeTracks.count)
            for event in update.trackerEvents {
                switch event.kind {
                case .started: started.append(event)
                case .ended: ended.append(event)
                case .updated: break
                }
            }
        }

        #expect(sawStreaming)
        #expect(finalStatus == .idle)
        #expect(previews > 0)
        #expect(maxActive >= 1)

        let first = try #require(started.first)
        #expect(first.track.objectClass == .text)
        let recognized = try #require(first.track.text)
        #expect(recognized.contains("EXIT") || recognized.contains("42"))
        #expect(ended.contains { $0.track.id == first.track.id })

        let box = first.track.boundingBox
        #expect(box.width > 0.1 && box.height > 0.05)
        // The "EXIT 42" panel sits in the upper half of the frame; boxes use a top-left origin.
        #expect(box.midY > 0.1 && box.midY < 0.5)
        #expect(box.midX > 0.15 && box.midX < 0.8)
    }

    @Test("pipeline reports a failure for an unreachable camera")
    func pipelineFailure() async throws {
        var settings = AppSettings()
        settings.enabledObjects = [.person]
        let pipeline = CameraPipeline(
            name: "Offline Cam",
            url: try RTSPURL("rtsp://127.0.0.1:1/nope"),
            settings: settings
        )
        var statuses: [PipelineStatus] = []
        for await update in pipeline.updates() {
            statuses.append(update.status)
        }
        #expect(statuses.first == .connecting)
        #expect(statuses.contains { if case .failed = $0 { return true } else { return false } })
    }

    @Test("region filter drops masked detections and keeps only objects inside zones")
    func regionFilter() {
        let zone = CameraRegion(
            id: "z1", cameraID: "cam", name: "Porch", kind: .zone,
            points: [
                NormalizedPoint(x: 0.5, y: 0.5), NormalizedPoint(x: 0.9, y: 0.5),
                NormalizedPoint(x: 0.9, y: 0.9), NormalizedPoint(x: 0.5, y: 0.9),
            ]
        )
        let mask = CameraRegion(
            id: "m1", cameraID: "cam", name: "Bushes", kind: .mask,
            points: [
                NormalizedPoint(x: 0.7, y: 0.6), NormalizedPoint(x: 0.8, y: 0.6),
                NormalizedPoint(x: 0.8, y: 0.7), NormalizedPoint(x: 0.7, y: 0.7),
            ]
        )

        let insideZone = Detection(objectClass: .person, confidence: 0.9, boundingBox: CGRect(x: 0.52, y: 0.52, width: 0.05, height: 0.05))
        let inMask = Detection(objectClass: .person, confidence: 0.9, boundingBox: CGRect(x: 0.72, y: 0.62, width: 0.04, height: 0.04))
        let outside = Detection(objectClass: .person, confidence: 0.9, boundingBox: CGRect(x: 0.1, y: 0.1, width: 0.05, height: 0.05))

        let filter = RegionFilter(regions: [zone, mask])
        let kept = filter.apply(to: [insideZone, inMask, outside])
        #expect(kept.count == 1)
        #expect(kept.first?.boundingBox.midX == insideZone.boundingBox.midX)
        #expect(filter.zoneName(at: NormalizedPoint(x: 0.55, y: 0.55)) == "Porch")
        #expect(filter.zoneName(at: NormalizedPoint(x: 0.1, y: 0.1)) == nil)

        // Disabled regions do not filter anything.
        var disabledZone = zone
        disabledZone.enabled = false
        var disabledMask = mask
        disabledMask.enabled = false
        #expect(RegionFilter(regions: [disabledZone, disabledMask]).apply(to: [insideZone, inMask, outside]).count == 3)

        // Masks alone only remove masked detections; no zones means everything else counts.
        let maskOnly = RegionFilter(regions: [mask]).apply(to: [insideZone, inMask, outside])
        #expect(maskOnly.count == 2)
    }

    @Test("pipeline settings update live")
    func settingsBox() {
        var settings = AppSettings()
        settings.detectionFPS = 5
        let box = PipelineSettings(settings)
        #expect(box.snapshot().detectionFPS == 5)
        settings.detectionFPS = 10
        settings.enabledObjects = [.face]
        box.update(settings)
        #expect(box.snapshot().detectionFPS == 10)
        #expect(box.snapshot().enabledObjects == [.face])
    }

    @Test("video tap receives compressed access units, timestamps and keyframe flags")
    func videoTapReceivesAccessUnits() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 14)

        // First access unit carries only parameter sets (SPS/PPS), like cameras that send them
        // separately; the remaining access units are the encoder's frames.
        var sequence: UInt16 = 1
        var timestamp: UInt32 = 90_000
        var packets: [Data] = []
        packets += RTPTestPacketizer.packets(for: [stream.sps, stream.pps], timestamp: timestamp, sequenceStart: &sequence)
        timestamp += 3_000
        for accessUnit in stream.accessUnits {
            packets += RTPTestPacketizer.packets(for: accessUnit, timestamp: timestamp, sequenceStart: &sequence)
            timestamp += 3_000
        }

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: packets)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false
        )
        let collected = LockedValues<EncodedVideoFrame>()
        pipeline.setVideoTap { collected.append($0) }

        var updates = 0
        for await _ in pipeline.updates() {
            updates += 1
        }
        #expect(updates > 0)

        let frames = collected.values
        #expect(frames.count == stream.accessUnits.count + 1)

        // Parameter-set-only access unit: SPS/PPS seeded from the SDP plus the in-band SPS/PPS.
        let first = try #require(frames.first)
        #expect(!first.isKeyframe)
        #expect(first.containsParameterSets)
        #expect(first.nalUnits.count == 4)
        #expect(first.nalUnits.allSatisfy { nal in
            let type = (nal.first ?? 0) & 0x1F
            return type == 7 || type == 8
        })
        #expect(first.timestamp == CMTime(value: 0, timescale: 90_000))

        var keyframes = 0
        for (index, accessUnit) in stream.accessUnits.enumerated() {
            let frame = frames[index + 1]
            let expectsKeyframe = accessUnit.contains { ($0.first ?? 0) & 0x1F == 5 }
            #expect(frame.nalUnits == accessUnit)
            #expect(frame.isKeyframe == expectsKeyframe)
            #expect(!frame.containsParameterSets)
            #expect(frame.timestamp == CMTime(value: CMTimeValue((index + 1) * 3_000), timescale: 90_000))
            if frame.isKeyframe { keyframes += 1 }
        }
        #expect(keyframes >= 3)

        // Timestamps are the recorder's monotonic 30 fps timeline, aligned to 1/30 s steps.
        for (previous, next) in zip(frames, frames.dropFirst()) {
            #expect(CMTimeCompare(next.timestamp, previous.timestamp) > 0)
            let delta = CMTimeGetSeconds(CMTimeSubtract(next.timestamp, previous.timestamp))
            #expect(abs(delta - 1.0 / 30.0) < 1e-9)
        }

        // Replacing the tap with nil stops delivery (and does not crash the reader loop).
        pipeline.setVideoTap(nil)
    }

    @Test("audio tap receives decoded G.711 chunks with video-aligned timestamps")
    func audioTapReceivesG711() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 4)
        let packets = makePackets(for: stream)

        // 10 PCMA RTP packets of 160 samples (20 ms at 8 kHz) = 200 ms of audio.
        let audioPayload = Data((0..<160).map { $0 % 2 == 0 ? UInt8(0xD5) : UInt8(0x55) })
        var audioPackets: [Data] = []
        for index in 0..<10 {
            audioPackets.append(RTPTestPacketizer.packet(
                payload: audioPayload,
                marker: index == 9,
                timestamp: UInt32(index * 160),
                sequence: UInt16(100 + index),
                payloadType: 8
            ))
        }
        let audio = MockRTSPCamera.Audio(
            sdpLines: [
                "m=audio 0 RTP/AVP 8",
                "a=rtpmap:8 PCMA/8000",
                "a=control:trackID=1",
            ],
            control: "trackID=1",
            rtpPackets: audioPackets
        )

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: packets, audio: audio)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "Audio Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false
        )
        let tapped = LockedValues<AudioTapChunk>()
        pipeline.setAudioTap { tapped.append($0) }

        var audioUpdates = 0
        for await update in pipeline.updates() where update.audio != nil {
            audioUpdates += 1
        }
        #expect(audioUpdates == 10)

        let chunks = tapped.values
        #expect(chunks.count == 10)
        // The last video access unit is frame 3 at 9000/90000 s; G.711 audio starts there.
        let base = CMTime(value: 9_000, timescale: 90_000)
        for (index, tappedChunk) in chunks.enumerated() {
            let chunk = tappedChunk.chunk
            #expect(chunk.sampleRate == 16_000)
            #expect(chunk.channelCount == 1)
            #expect(chunk.frameCount == 320)
            #expect(chunk.channels[0].count == 320 * MemoryLayout<Float>.size)
            let samples = chunk.channels[0].withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            #expect(samples.contains { $0 != 0 })
            let expected = CMTimeAdd(base, CMTime(value: CMTimeValue(index * 160), timescale: 8_000))
            #expect(abs(CMTimeGetSeconds(tappedChunk.timestamp) - CMTimeGetSeconds(expected)) < 1e-9)
        }
        // 20 ms per chunk, strictly increasing.
        for (previous, next) in zip(chunks, chunks.dropFirst()) {
            let delta = CMTimeGetSeconds(next.timestamp) - CMTimeGetSeconds(previous.timestamp)
            #expect(abs(delta - 0.02) < 1e-9)
        }
    }

    @Test("audio tap receives decoded AAC chunks from the AAC path")
    func audioTapReceivesAAC() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 2)
        let packets = makePackets(for: stream)

        // Raw AAC-LC frames (16 kHz mono) from AVAudioConverter; drop the tiny priming/trailing
        // packets and packetize the real access units as RFC 3640 AAC-hbr RTP payloads.
        let encoded = try AACTestEncoder.makeFrames(sampleRate: 16_000, channels: 1, frameCount: 1024 * 8)
        let aacFrames = encoded.frames.filter { $0.count > 8 }
        #expect(aacFrames.count >= 6)

        var audioPackets: [Data] = []
        for (index, frame) in aacFrames.enumerated() {
            let size = UInt16(frame.count) << 3 // 13-bit size, 3-bit AU index 0
            var payload = Data([0x00, 0x10, UInt8(size >> 8), UInt8(size & 0xFF)])
            payload.append(frame)
            audioPackets.append(RTPTestPacketizer.packet(
                payload: payload,
                marker: true,
                timestamp: UInt32(index * 1024),
                sequence: UInt16(200 + index),
                payloadType: 97
            ))
        }
        let audio = MockRTSPCamera.Audio(
            sdpLines: [
                "m=audio 0 RTP/AVP 97",
                "a=rtpmap:97 MPEG4-GENERIC/16000/1",
                "a=fmtp:97 streamtype=5; profile-level-id=1; mode=AAC-hbr; config=1408; sizeLength=13; indexLength=3; indexDeltaLength=3",
                "a=control:trackID=1",
            ],
            control: "trackID=1",
            rtpPackets: audioPackets
        )

        let camera = try MockRTSPCamera(sps: stream.sps, pps: stream.pps, rtpPackets: packets, audio: audio)
        let port = try await camera.start()
        defer { camera.stop() }

        let pipeline = CameraPipeline(
            name: "AAC Tap Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false
        )
        let tapped = LockedValues<AudioTapChunk>()
        pipeline.setAudioTap { tapped.append($0) }

        for await _ in pipeline.updates() {}

        let chunks = tapped.values
        #expect(chunks.count == aacFrames.count)
        // Last video access unit is frame 1 at 3000/90000 s; AAC frames are 1024 samples at 16 kHz.
        let base = CMTime(value: 3_000, timescale: 90_000)
        for (index, tappedChunk) in chunks.enumerated() {
            #expect(tappedChunk.chunk.sampleRate == 16_000)
            #expect(tappedChunk.chunk.frameCount == 1024)
            #expect(tappedChunk.chunk.channelCount == 1)
            #expect(!tappedChunk.chunk.isEmpty)
            let expected = CMTimeAdd(base, CMTime(value: CMTimeValue(index * 1024), timescale: 16_000))
            #expect(abs(CMTimeGetSeconds(tappedChunk.timestamp) - CMTimeGetSeconds(expected)) < 1e-9)
        }
    }

    @Test("pipeline fails when RTP packets arrive without decodable frames after healthy playback")
    func decodedFrameStallWatchdog() async throws {
        let stream = try H264TestEncoder.makeStream(frameCount: 4)
        let initialPackets = makePackets(for: stream)
        let server = try StalledMockRTSPCamera(sps: stream.sps, pps: stream.pps, initialPackets: initialPackets)
        let port = try await server.start()
        defer { server.stop() }

        let pipeline = CameraPipeline(
            name: "Stalled Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false,
            includeAudio: false,
            decodedFrameStallTimeout: 0.4
        )

        let collector = LockedValues<PipelineUpdate>()
        let readerTask = Task {
            for await update in pipeline.updates() {
                collector.append(update)
            }
        }
        let deadlineTask = Task {
            try? await Task.sleep(for: .seconds(5))
            readerTask.cancel()
        }
        await readerTask.value
        deadlineTask.cancel()

        let updates = collector.values
        let failure = try #require(updates.first { update in
            if case .failed(let message) = update.status {
                return message.contains("decodable frames")
            }
            return false
        })
        #expect(failure.frameIndex == stream.accessUnits.count)
    }

    @Test("pipeline fails within startup grace when RTP packets never produce a frame")
    func decodedFrameStallAtStartup() async throws {
        let server = try StalledMockRTSPCamera()
        let port = try await server.start()
        defer { server.stop() }

        let pipeline = CameraPipeline(
            name: "Never Decodes Cam",
            url: try RTSPURL("rtsp://127.0.0.1:\(port)/cam"),
            settings: AppSettings(),
            enableDetection: false,
            generatePreview: false,
            includeAudio: false,
            decodedFrameStallTimeout: 0.3
        )

        let collector = LockedValues<PipelineStatus>()
        let readerTask = Task {
            for await update in pipeline.updates() {
                collector.append(update.status)
            }
        }
        let deadlineTask = Task {
            try? await Task.sleep(for: .seconds(5))
            readerTask.cancel()
        }
        await readerTask.value
        deadlineTask.cancel()

        #expect(collector.values.contains { status in
            if case .failed(let message) = status {
                return message.contains("decodable frames")
            }
            return false
        })
    }
}

/// Minimal loopback RTSP server that optionally sends valid initial H.264 frames and then keeps
/// sending RTP packets containing non-decodable SEI data so the RTP packet watchdog never fires.
private final class StalledMockRTSPCamera: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "app.swiftnvr.tests.stalledcamera")
    private let sps: Data?
    private let pps: Data?
    private let initialPackets: [Data]
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var timers: [DispatchSourceTimer] = []

    init(sps: Data? = nil, pps: Data? = nil, initialPackets: [Data] = []) throws {
        self.sps = sps
        self.pps = pps
        self.initialPackets = initialPackets
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        self.listener = try NWListener(using: parameters)
    }

    func start() async throws -> Int {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int, Error>) in
            let resumed = LockedFlag()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    guard resumed.claim() else { return }
                    continuation.resume(returning: Int(self?.listener.port?.rawValue ?? 0))
                case .failed(let error):
                    guard resumed.claim() else { return }
                    continuation.resume(throwing: error)
                case .cancelled:
                    guard resumed.claim() else { return }
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.lock()
        let openTimers = timers
        let openConnections = connections
        timers = []
        connections = []
        lock.unlock()
        openTimers.forEach { $0.cancel() }
        openConnections.forEach { $0.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, error == nil, !isComplete else { return }
            var next = buffer
            if let data { next.append(data) }
            while let range = next.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: next[next.startIndex..<range.lowerBound], as: UTF8.self)
                next = Data(next[range.upperBound...])
                let lines = head.components(separatedBy: "\r\n")
                let method = lines.first?.split(separator: " ").first.map(String.init) ?? ""
                let cseq = lines.first { $0.lowercased().hasPrefix("cseq:") }?
                    .split(separator: ":", maxSplits: 1).last?.trimmingCharacters(in: .whitespaces) ?? "0"
                self.handle(method: method, cseq: cseq, connection: connection)
            }
            self.receive(connection, buffer: next)
        }
    }

    private func handle(method: String, cseq: String, connection: NWConnection) {
        func send(_ status: String = "200 OK", headers: [String: String] = [:], body: Data = Data()) {
            var merged = headers
            if !body.isEmpty { merged["Content-Length"] = "\(body.count)" }
            var lines = ["RTSP/1.0 \(status)", "CSeq: \(cseq)"]
            for key in merged.keys.sorted() { lines.append("\(key): \(merged[key]!)") }
            lines.append("")
            lines.append("")
            var payload = Data(lines.joined(separator: "\r\n").utf8)
            payload.append(body)
            connection.send(content: payload, completion: .contentProcessed { _ in })
        }

        switch method {
        case "OPTIONS":
            send(headers: ["Public": "OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN"])
        case "DESCRIBE":
            var lines = [
                "v=0",
                "o=- 0 0 IN IP4 127.0.0.1",
                "s=Stalled Camera",
                "t=0 0",
                "a=control:*",
                "m=video 0 RTP/AVP 96",
                "a=rtpmap:96 H264/90000",
            ]
            if let sps, let pps {
                lines.append("a=fmtp:96 packetization-mode=1; sprop-parameter-sets=\(sps.base64EncodedString()),\(pps.base64EncodedString())")
            }
            lines += ["a=control:trackID=0", ""]
            let sdp = lines.joined(separator: "\r\n")
            send(headers: ["Content-Type": "application/sdp"], body: Data(sdp.utf8))
        case "SETUP":
            send(headers: ["Transport": "RTP/AVP/TCP;unicast;interleaved=0-1", "Session": "11223344;timeout=60"])
        case "PLAY":
            send(headers: ["Session": "11223344", "Range": "npt=0.000-"])
            startDrippingPackets(on: connection)
        default:
            send()
        }
    }

    private func startDrippingPackets(on connection: NWConnection) {
        for rtp in initialPackets {
            var frame = Data([0x24, 0x00, UInt8((rtp.count >> 8) & 0xFF), UInt8(rtp.count & 0xFF)])
            frame.append(rtp)
            connection.send(content: frame, completion: .contentProcessed { _ in })
        }
        var sequence: UInt16 = UInt16(truncatingIfNeeded: initialPackets.count + 1)
        var timestamp: UInt32 = 120_000
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler {
            let sei = Data([0x06, 0x05, 0x00, 0x80])
            let rtp = RTPTestPacketizer.packet(payload: sei, marker: true, timestamp: timestamp, sequence: sequence)
            sequence &+= 1
            timestamp &+= 3_000
            var frame = Data([0x24, 0x00, UInt8((rtp.count >> 8) & 0xFF), UInt8(rtp.count & 0xFF)])
            frame.append(rtp)
            connection.send(content: frame, completion: .contentProcessed { _ in })
        }
        lock.lock()
        timers.append(timer)
        lock.unlock()
        timer.resume()
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }
}
