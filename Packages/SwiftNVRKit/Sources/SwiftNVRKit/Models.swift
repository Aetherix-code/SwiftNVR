import Foundation
import GRDB

// MARK: - Enums

public enum SceneKind: String, Codable, Sendable, CaseIterable {
    case porch, driveway, yard, gate, garage, living
}

public enum RecordMode: String, Codable, Sendable, CaseIterable {
    case continuous, motion, off

    public var title: String {
        switch self {
        case .continuous: "24/7"
        case .motion: "Motion only"
        case .off: "Off"
        }
    }
}

public enum ObjectClass: String, Codable, Sendable, CaseIterable {
    case person, vehicle, animal, package, licensePlate, face

    public var title: String {
        switch self {
        case .person: "Person"
        case .vehicle: "Vehicle"
        case .animal: "Animal"
        case .package: "Package"
        case .licensePlate: "License plate"
        case .face: "Face"
        }
    }
}

// MARK: - Geometry

/// A detection box in normalized coordinates (0...1) relative to the frame.
public struct BoundingBox: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var label: String
    /// Places the label chip at the top-right of the box instead of the top-left.
    public var alignRight: Bool

    public init(x: Double, y: Double, width: Double, height: Double, label: String, alignRight: Bool = false) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.label = label
        self.alignRight = alignRight
    }

    public var confidenceText: String {
        label.split(separator: " ").last.map(String.init) ?? ""
    }
}

// MARK: - Camera

public struct Camera: Identifiable, Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "camera"

    public var id: String
    public var name: String
    public var model: String
    public var host: String
    public var scene: SceneKind
    public var codec: String
    public var resolution: String
    public var isRecording: Bool
    public var isDetecting: Bool
    public var notify: Bool
    public var recordMode: RecordMode
    public var eventsToday: Int
    public var boxes: [BoundingBox]
    public var sortOrder: Int
    public var detectionConfidenceOverride: Double?

    public init(
        id: String,
        name: String,
        model: String,
        host: String,
        scene: SceneKind,
        codec: String,
        resolution: String,
        isRecording: Bool = true,
        isDetecting: Bool = true,
        notify: Bool = true,
        recordMode: RecordMode = .continuous,
        eventsToday: Int = 0,
        boxes: [BoundingBox] = [],
        sortOrder: Int = 0,
        detectionConfidenceOverride: Double? = nil
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.host = host
        self.scene = scene
        self.codec = codec
        self.resolution = resolution
        self.isRecording = isRecording
        self.isDetecting = isDetecting
        self.notify = notify
        self.recordMode = recordMode
        self.eventsToday = eventsToday
        self.boxes = boxes
        self.sortOrder = sortOrder
        self.detectionConfidenceOverride = detectionConfidenceOverride
    }

    /// Secondary line shown under the camera name in lists.
    public var statusLine: String {
        if recordMode == .off && !isRecording { return "Not recording" }
        if eventsToday == 0 { return isDetecting ? "Recording · Idle" : "Recording · Detection off" }
        return "Recording · \(eventsToday) event\(eventsToday == 1 ? "" : "s") today"
    }
}

// MARK: - Event

public struct DetectionEvent: Identifiable, Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "event"

    public var id: String
    public var title: String
    /// "Person" or "Vehicle" — drives the badge colour.
    public var objectLabel: String
    public var isVehicle: Bool
    public var cameraName: String
    public var scene: SceneKind
    public var boxes: [BoundingBox]
    public var timeLabel: String
    public var metaText: String
    public var durationLabel: String
    public var confidenceText: String
    public var zone: String
    public var reviewed: Bool
    public var summary: String
    public var sortOrder: Int

    public init(
        id: String,
        title: String,
        objectLabel: String,
        isVehicle: Bool = false,
        cameraName: String,
        scene: SceneKind,
        boxes: [BoundingBox],
        timeLabel: String,
        metaText: String,
        durationLabel: String,
        confidenceText: String,
        zone: String,
        reviewed: Bool = false,
        summary: String,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.title = title
        self.objectLabel = objectLabel
        self.isVehicle = isVehicle
        self.cameraName = cameraName
        self.scene = scene
        self.boxes = boxes
        self.timeLabel = timeLabel
        self.metaText = metaText
        self.durationLabel = durationLabel
        self.confidenceText = confidenceText
        self.zone = zone
        self.reviewed = reviewed
        self.summary = summary
        self.sortOrder = sortOrder
    }

    public var detectionText: String {
        "\(objectLabel.lowercased()) \(confidenceText)"
    }
}

// MARK: - Settings

/// Single-row application settings, stored in SQLite. There are no configuration files.
public struct AppSettings: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "app_settings"

    public var id: Int = 1

    // Detection
    public var confidence: Double = 0.55
    public var minObjectSize: Double = 0.3
    public var detectOnMotionOnly: Bool = true
    public var detectionFPS: Int = 5
    public var enabledObjects: [ObjectClass] = [.person, .vehicle, .animal, .package, .licensePlate]
    public var detectorModel: String = "YOLO26n"
    public var detectorRuntime: String = "Core AI"

    // Recording & storage
    public var recordingDirectory: String = ""
    public var retentionDays: Int = 30
    public var eventRetentionDays: Int = 90
    public var overwriteOldest: Bool = true
    public var storageCapacityGB: Double = 3584
    public var storageUsedGB: Double = 1110

    // Access
    public var requireTouchID: Bool = true

    public init() {}

    public func isObjectEnabled(_ object: ObjectClass) -> Bool {
        enabledObjects.contains(object)
    }

    public mutating func toggleObject(_ object: ObjectClass) {
        if let index = enabledObjects.firstIndex(of: object) {
            enabledObjects.remove(at: index)
        } else {
            enabledObjects.append(object)
        }
        enabledObjects.sort { ObjectClass.allCases.firstIndex(of: $0)! < ObjectClass.allCases.firstIndex(of: $1)! }
    }
}

public enum AppPaths {
    /// `~/Library/Application Support/SwiftNVR`
    public static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("SwiftNVR", isDirectory: true)
    }

    public static func databaseURL() -> URL {
        applicationSupportDirectory().appendingPathComponent("swiftnvr.sqlite")
    }

    /// Default recording folder: `~/Movies/SwiftNVR`
    public static func defaultRecordingDirectory() -> String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Movies/SwiftNVR", isDirectory: true)
            .path
    }
}
