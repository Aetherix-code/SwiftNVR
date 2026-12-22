import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("AppDatabase")
struct AppDatabaseTests {
    @Test("a fresh database is migrated and seeded with fixtures")
    func seedsFixtures() throws {
        let db = try AppDatabase(inMemory: true)

        let cameras = try db.fetchCameras()
        #expect(cameras.count == 6)
        #expect(cameras.first?.name == "Front Porch")
        #expect(cameras.last?.name == "Living Room")
        #expect(cameras[1].boxes.map(\.label) == ["person 0.88"])
        #expect(cameras[2].boxes.map(\.label) == ["animal 0.91"])

        let events = try db.fetchEvents()
        #expect(events.count == 7)
        #expect(events.first?.title == "Person at Front Porch")
        #expect(events.first?.objectClass == .person)
        #expect(events.first?.confidenceText == "0.94")
        #expect(events.first?.boxes.first?.label == "person 0.94")
        #expect(events.filter { !$0.reviewed }.count == 4)
        #expect(Set(events.map(\.objectClass)) == Set(ObjectClass.allCases))

        let settings = try db.settings()
        #expect(settings.detectionFPS == 5)
        #expect(settings.retentionDays == 30)
        #expect(settings.recordingDirectory.hasSuffix("Movies/SwiftNVR"))
        #expect(settings.isObjectEnabled(.person))
        #expect(!settings.isObjectEnabled(.face))
    }

    @Test("reopening the same file does not duplicate seed data")
    func reopeningIsIdempotent() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftNVRKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let path = directory.appendingPathComponent("swiftnvr.sqlite").path
        let first = try AppDatabase(path: path)
        #expect(try first.fetchCameras().count == 6)

        let second = try AppDatabase(path: path)
        #expect(try second.fetchCameras().count == 6)
        #expect(try second.fetchEvents().count == 7)
    }

    @Test("camera changes persist")
    func cameraRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        var camera = try #require(try db.fetchCameras().first)
        camera.notify = false
        camera.recordMode = .motion
        try db.saveCamera(camera)

        let reloaded = try #require(try db.fetchCameras().first { $0.id == camera.id })
        #expect(reloaded.notify == false)
        #expect(reloaded.recordMode == .motion)
    }

    @Test("event review state persists")
    func eventRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        var event = try #require(try db.fetchEvents().first)
        #expect(event.reviewed == false)
        event.reviewed = true
        try db.saveEvent(event)

        let reloaded = try #require(try db.fetchEvents().first { $0.id == event.id })
        #expect(reloaded.reviewed == true)
    }

    @Test("settings round-trip and object toggling")
    func settingsRoundTrip() throws {
        let db = try AppDatabase(inMemory: true)
        var settings = try db.settings()
        #expect(!settings.isObjectEnabled(.face))
        settings.toggleObject(.face)
        settings.confidence = 0.7
        try db.saveSettings(settings)

        let reloaded = try db.settings()
        #expect(reloaded.isObjectEnabled(.face))
        #expect(reloaded.isObjectEnabled(.person))
        #expect(!reloaded.isObjectEnabled(.text))
        #expect(reloaded.confidence == 0.7)
    }

    @Test("cameras can carry an RTSP URL and be removed with their events")
    func liveCameraRoundTripAndDelete() throws {
        let db = try AppDatabase(inMemory: true)
        let live = Camera(
            id: "cam-live", name: "Driveway Live", model: "RTSP camera", host: "192.168.1.70",
            scene: .driveway, codec: "H.264", resolution: "Live", isRecording: false, recordMode: .motion,
            sortOrder: 10, rtspURL: "rtsp://user:pass@192.168.1.70/stream1"
        )
        try db.saveCamera(live)
        let fetched = try #require(try db.fetchCameras().first { $0.id == "cam-live" })
        #expect(fetched.rtspURL == "rtsp://user:pass@192.168.1.70/stream1")
        #expect(fetched.isLive)
        #expect(fetched.recordMode == .motion)

        try db.deleteCamera(id: "cam-live")
        #expect(try db.fetchCameras().contains { $0.id == "cam-live" } == false)

        let before = try db.fetchEvents().count
        try db.deleteEvents(cameraName: "Front Porch")
        let after = try db.fetchEvents()
        #expect(after.count < before)
        #expect(!after.contains { $0.cameraName == "Front Porch" })
    }

    @Test("bounding boxes compute IoU for tracking")
    func boundingBoxIoU() {
        let first = BoundingBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2, label: "person 0.9")
        let shifted = BoundingBox(x: 0.12, y: 0.1, width: 0.2, height: 0.2, label: "person 0.8")
        let far = BoundingBox(x: 0.6, y: 0.6, width: 0.2, height: 0.2, label: "person 0.7")

        #expect(abs(first.iou(with: first) - 1.0) < 0.0001)
        #expect(first.iou(with: shifted) > 0.8)
        #expect(first.iou(with: far) == 0)
    }
}
