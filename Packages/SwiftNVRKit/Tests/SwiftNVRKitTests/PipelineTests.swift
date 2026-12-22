import CoreGraphics
import Foundation
import Testing
@testable import SwiftNVRKit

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
}
