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
        #expect(cameras[1].boxes.count == 2)

        let events = try db.fetchEvents()
        #expect(events.count == 7)
        #expect(events.first?.title == "Person at Front Porch")
        #expect(events.first?.boxes.first?.confidenceText == "0.94")
        #expect(events.filter { !$0.reviewed }.count == 4)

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
        settings.toggleObject(.face)
        settings.confidence = 0.7
        try db.saveSettings(settings)

        let reloaded = try db.settings()
        #expect(reloaded.isObjectEnabled(.face))
        #expect(reloaded.confidence == 0.7)
    }
}
