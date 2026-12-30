import CoreGraphics
import Foundation

// MARK: - Enums

/// Object classes SwiftNVR can detect using Apple's built-in Vision models.
public enum ObjectClass: String, Codable, Sendable, CaseIterable {
    case person, animal, vehicle, text, motion
    /// Legacy class from earlier versions. Faces are now detected as an attribute (`face` tag)
    /// of Person events; this case is kept only so old stored values still decode.
    case face

    /// Active primary classes shown in the UI. `.face` is intentionally excluded.
    public static var allCases: [ObjectClass] { [.person, .animal, .vehicle, .text, .motion] }

    public var title: String {
        switch self {
        case .person: "Person"
        case .animal: "Animal"
        case .vehicle: "Vehicle"
        case .text: "Text"
        case .motion: "Motion"
        case .face: "Person"
        }
    }

    /// Lower-case identifier used in detection labels.
    public var identifier: String { rawValue }
}

public enum RegionKind: String, Codable, Sendable, CaseIterable {
    /// Detections only count as events when their center is inside an enabled zone.
    case zone
    /// Detections whose center falls inside an enabled mask are ignored.
    case mask

    public var title: String {
        switch self {
        case .zone: "Zone"
        case .mask: "Mask"
        }
    }
}

public enum MotionSensitivity: String, Codable, Sendable, CaseIterable {
    case low, medium, high

    public var title: String {
        switch self {
        case .low: "Low"
        case .medium: "Medium"
        case .high: "High"
        }
    }

    public var pixelThreshold: Int {
        switch self {
        case .low: 32
        case .medium: 24
        case .high: 16
        }
    }

    public var minimumCells: Int {
        switch self {
        case .low: 14
        case .medium: 8
        case .high: 4
        }
    }

    public var minimumTotalCells: Int {
        switch self {
        case .low: 22
        case .medium: 12
        case .high: 6
        }
    }
}

public enum AppAppearance: String, Codable, Sendable, CaseIterable {
    case system, light, dark

    public var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

public enum BackupInterval: String, Codable, Sendable, CaseIterable {
    case daily, weekly

    public var title: String {
        switch self {
        case .daily: "Daily"
        case .weekly: "Weekly"
        }
    }

    /// Minimum time between automatic backups for this interval.
    public var timeInterval: TimeInterval {
        switch self {
        case .daily: 24 * 60 * 60
        case .weekly: 7 * 24 * 60 * 60
        }
    }
}

public enum RecordingMode: String, Codable, Sendable, CaseIterable {
    case off, continuous, events

    public var title: String {
        switch self {
        case .off: "Off"
        case .continuous: "Continuous"
        case .events: "When objects are detected"
        }
    }
}

// MARK: - Geometry

/// A detection box in normalized coordinates (0...1) relative to the frame, with a
/// top-left origin (the coordinate space views draw in).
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

    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var center: NormalizedPoint { NormalizedPoint(x: x + width / 2, y: y + height / 2) }
    public var area: Double { max(0, width) * max(0, height) }

    public func intersectionArea(with other: BoundingBox) -> Double {
        let overlapWidth = max(0, min(maxX, other.maxX) - max(x, other.x))
        let overlapHeight = max(0, min(maxY, other.maxY) - max(y, other.y))
        return overlapWidth * overlapHeight
    }

    /// Intersection over union, used to match detections between frames.
    public func iou(with other: BoundingBox) -> Double {
        let intersection = intersectionArea(with: other)
        let union = area + other.area - intersection
        return union > 0 ? intersection / union : 0
    }
}

/// A point in normalized frame coordinates (0...1, top-left origin).
public struct NormalizedPoint: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

// MARK: - Camera

/// Full set of detection settings used by one camera: its overrides where set, otherwise
/// the global defaults from Settings → Detection. Every field is filled in by
/// `Camera.resolvedDetectionOverride(global:)`.
public struct DetectionOverride: Sendable, Hashable {
    public var enabledObjects: [ObjectClass]
    /// Minimum Vision confidence per class. Motion is not included: motion detections
    /// have no Vision confidence to threshold.
    public var classConfidences: [ObjectClass: Double]
    public var minObjectSize: Double
    public var detectionFPS: Int

    public init(
        enabledObjects: [ObjectClass],
        classConfidences: [ObjectClass: Double],
        minObjectSize: Double,
        detectionFPS: Int
    ) {
        self.enabledObjects = enabledObjects
        self.classConfidences = classConfidences
        self.minObjectSize = minObjectSize
        self.detectionFPS = detectionFPS
    }
}

/// What starts detection and HomeKit motion for a camera.
public enum DetectionTrigger: String, Codable, Sendable, CaseIterable {
    /// SwiftNVR watches the stream continuously.
    case swiftNVR
    /// The camera's ONVIF motion event wakes detection, or is forwarded to HomeKit when object
    /// detection is off.
    case onvif
    case off
}

/// Where and how to reach a camera's ONVIF service.
public struct ONVIFConnection: Codable, Sendable, Hashable {
    public var host: String
    /// Nil tries the common ONVIF ports.
    public var port: Int?
    public var username: String
    public var password: String

    public init(host: String, port: Int? = nil, username: String, password: String) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }

    /// The host and login of the camera's stream URL.
    public static func defaults(forRTSPURL string: String) -> ONVIFConnection? {
        guard let url = try? RTSPURL(string) else { return nil }
        return ONVIFConnection(host: url.host, username: url.username ?? "", password: url.password ?? "")
    }
}

/// HomeKit Secure Video model advertised for a camera. `.classic` is the HDS-based
/// recording model; `.new17_99` is the 17.99 buffer/CMAF publishing model.
public enum HKSVVersion: String, Codable, Sendable, CaseIterable {
    case classic
    case new17_99

    public var title: String {
        switch self {
        case .classic: "Classic (HDS)"
        case .new17_99: "New (17.99, CMAF)"
        }
    }
}

public struct Camera: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var name: String
    public var model: String
    public var host: String
    public var codec: String
    /// Filled in from the stream once the pipeline connects (e.g. "640×480").
    public var resolution: String
    public var isDetecting: Bool
    public var sortOrder: Int
    public var detectionObjectsOverride: [ObjectClass]?
    /// Per-class confidence thresholds for this camera, overlaying the global ones.
    public var detectionClassConfidences: [ObjectClass: Double]?
    public var detectionMinObjectSizeOverride: Double?
    public var detectionFPSOverride: Int?
    public var rtspURL: String
    /// TLS verification policy for `rtsps://` URLs. Ignored for plain `rtsp://` streams.
    public var rtspTLSTrust: RTSPTLSTrustPolicy
    /// Optional lower-resolution RTSP stream used only for object detection.
    public var detectionURL: String?
    public var recordingMode: RecordingMode
    /// When true, new detections from this camera are also sent to the Inbox.
    public var sendToInbox: Bool
    public var detectionTrigger: DetectionTrigger
    /// Nil follows the host and login of `rtspURL`.
    public var onvifConnection: ONVIFConnection?
    /// Whether this camera is exposed through SwiftNVR's HomeKit bridge.
    public var homeKitEnabled: Bool
    /// Stable HAP accessory ID (aid) for this camera. Assigned once, never renumbered:
    /// controllers key stored HomeKit Secure Video clips by aid, so positional
    /// numbering would move recordings to the wrong camera when the set changes.
    public var homeKitAID: Int?
    /// When true the HomeKit accessory is built as a video doorbell (adds the Doorbell service
    /// and exposes button presses to HomeKit). The button event source is an ONVIF doorbell
    /// event on the camera.
    public var isDoorbell: Bool
    /// HomeKit Secure Video model for this camera; defaults to classic for existing cameras.
    public var hksvVersion: HKSVVersion

    public init(
        id: String,
        name: String,
        model: String,
        host: String,
        codec: String,
        resolution: String = "",
        isDetecting: Bool = true,
        sortOrder: Int = 0,
        detectionObjectsOverride: [ObjectClass]? = nil,
        detectionClassConfidences: [ObjectClass: Double]? = nil,
        detectionMinObjectSizeOverride: Double? = nil,
        detectionFPSOverride: Int? = nil,
        rtspURL: String,
        detectionURL: String? = nil,
        recordingMode: RecordingMode = .off,
        sendToInbox: Bool = false,
        detectionTrigger: DetectionTrigger = .swiftNVR,
        onvifConnection: ONVIFConnection? = nil,
        homeKitEnabled: Bool = false,
        homeKitAID: Int? = nil,
        rtspTLSTrust: RTSPTLSTrustPolicy = .system,
        isDoorbell: Bool = false,
        hksvVersion: HKSVVersion = .classic
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.host = host
        self.codec = codec
        self.resolution = resolution
        self.isDetecting = isDetecting
        self.sortOrder = sortOrder
        self.detectionObjectsOverride = detectionObjectsOverride
        self.detectionClassConfidences = detectionClassConfidences
        self.detectionMinObjectSizeOverride = detectionMinObjectSizeOverride
        self.detectionFPSOverride = detectionFPSOverride
        self.rtspURL = rtspURL
        self.detectionURL = detectionURL
        self.recordingMode = recordingMode
        self.sendToInbox = sendToInbox
        self.detectionTrigger = detectionTrigger
        self.onvifConnection = onvifConnection
        self.homeKitEnabled = homeKitEnabled
        self.homeKitAID = homeKitAID
        self.rtspTLSTrust = rtspTLSTrust
        self.isDoorbell = isDoorbell
        self.hksvVersion = hksvVersion
    }

    public var isLive: Bool { !rtspURL.isEmpty }

    public var runsDetection: Bool { isDetecting && detectionTrigger != .off }

    /// True when the camera's own motion event is what HomeKit sees.
    public var forwardsCameraMotion: Bool { !isDetecting && detectionTrigger == .onvif }

    public var resolvedONVIFConnection: ONVIFConnection? {
        onvifConnection ?? ONVIFConnection.defaults(forRTSPURL: rtspURL)
    }

    /// True when the main RTSP URL uses the `rtsps://` (TLS) scheme.
    public var usesTLS: Bool {
        rtspURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("rtsps://")
    }

    public var hasSeparateDetectionStream: Bool {
        guard let detectionURL else { return false }
        return !detectionURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True when any detection setting is overridden for this camera.
    public var hasCustomDetection: Bool {
        detectionObjectsOverride != nil
            || detectionClassConfidences != nil
            || detectionMinObjectSizeOverride != nil
            || detectionFPSOverride != nil
    }

    /// Maps the legacy `.face` class onto `.person` (faces are a tag on person events).
    public static func normalizedObjects(_ objects: [ObjectClass]) -> [ObjectClass] {
        guard objects.contains(.face) else { return objects }
        var result = objects.filter { $0 != .face }
        if !result.contains(.person) { result.insert(.person, at: 0) }
        return result
    }

    /// Overrides merged on top of the global defaults, with every field filled in.
    /// Per-class thresholds layer camera over global; classes missing from both fall
    /// back to the global base confidence.
    public func resolvedDetectionOverride(global: AppSettings) -> DetectionOverride {
        var thresholds = global.classConfidences
        for objectClass in ObjectClass.allCases where objectClass != .motion && thresholds[objectClass] == nil {
            thresholds[objectClass] = global.confidence
        }
        if let detectionClassConfidences {
            for (objectClass, value) in detectionClassConfidences {
                thresholds[objectClass] = value
            }
        }
        return DetectionOverride(
            enabledObjects: Self.normalizedObjects(detectionObjectsOverride ?? global.enabledObjects),
            classConfidences: thresholds,
            minObjectSize: detectionMinObjectSizeOverride ?? global.minObjectSize,
            detectionFPS: detectionFPSOverride ?? global.detectionFPS
        )
    }
}

// MARK: - Event

public struct DetectionEvent: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var title: String
    /// Primary (first-detected) class. Kept for single-class displays and filtering fallbacks.
    public var objectClass: ObjectClass
    /// Every object class detected while this event was open, in first-seen order. An event
    /// spans the whole moment several objects are present together (e.g. a person and an
    /// animal), so this can hold more than one class. `face` is never a class here: it is a
    /// tag on the person detection.
    public var objectClasses: [ObjectClass]
    public var confidence: Double
    public var cameraID: String
    public var cameraName: String
    public var boxes: [BoundingBox]
    public var startedAt: Date
    /// Seconds. Zero while the track is still open.
    public var duration: TimeInterval
    public var zone: String
    public var reviewed: Bool
    public var summary: String
    /// Absolute path of the JPEG snapshot captured when the track started, if any.
    public var snapshotPath: String?
    /// Secondary attributes such as "face" on person events or a vehicle type label.
    public var tags: [String]
    /// True when the event was sent to the Inbox (per-camera opt-in or manual).
    public var inInbox: Bool

    public init(
        id: String,
        title: String,
        objectClass: ObjectClass,
        objectClasses: [ObjectClass]? = nil,
        confidence: Double,
        cameraID: String,
        cameraName: String,
        boxes: [BoundingBox],
        startedAt: Date,
        duration: TimeInterval = 0,
        zone: String,
        reviewed: Bool = false,
        summary: String,
        snapshotPath: String? = nil,
        tags: [String] = [],
        inInbox: Bool = true
    ) {
        self.id = id
        self.title = title
        self.objectClass = objectClass
        self.objectClasses = objectClasses?.isEmpty == false ? objectClasses! : [objectClass]
        self.confidence = confidence
        self.cameraID = cameraID
        self.cameraName = cameraName
        self.boxes = boxes
        self.startedAt = startedAt
        self.duration = duration
        self.zone = zone
        self.reviewed = reviewed
        self.summary = summary
        self.snapshotPath = snapshotPath
        self.tags = tags
        self.inInbox = inInbox
    }

    public var objectLabel: String { objectClass.title }

    /// All detected classes as one label, e.g. "Person + Animal".
    public var classesLabel: String {
        let titles = objectClasses.map(\.title)
        guard titles.count > 1 else { return titles.first ?? objectLabel }
        return titles.dropLast().joined(separator: " + ") + " + " + titles.last!
    }

    public var hasMultipleClasses: Bool { objectClasses.count > 1 }

    /// Whether this event involved `objectClass` at any point.
    public func contains(_ objectClass: ObjectClass) -> Bool {
        objectClasses.contains(objectClass) || self.objectClass == objectClass
    }

    public var hasFaceTag: Bool { tags.contains("face") }

    public var confidenceText: String { String(format: "%.2f", confidence) }

    public var detectionText: String { "\(classesLabel) \(confidenceText)" }
}

// MARK: - Regions (zones & masks)

public struct CameraRegion: Identifiable, Codable, Sendable, Hashable {
    public var id: String
    public var cameraID: String
    public var name: String
    public var kind: RegionKind
    /// Polygon vertices in normalized frame coordinates (top-left origin).
    public var points: [NormalizedPoint]
    public var enabled: Bool
    public var sortOrder: Int

    public init(
        id: String,
        cameraID: String,
        name: String,
        kind: RegionKind,
        points: [NormalizedPoint],
        enabled: Bool = true,
        sortOrder: Int = 0
    ) {
        self.id = id
        self.cameraID = cameraID
        self.name = name
        self.kind = kind
        self.points = points
        self.enabled = enabled
        self.sortOrder = sortOrder
    }

    /// Ray-casting point-in-polygon test.
    public func contains(_ point: NormalizedPoint) -> Bool {
        guard points.count >= 3 else { return false }
        var inside = false
        var previous = points.count - 1
        for current in 0..<points.count {
            let a = points[current]
            let b = points[previous]
            if (a.y > point.y) != (b.y > point.y) {
                let x = (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x
                if point.x < x { inside.toggle() }
            }
            previous = current
        }
        return inside
    }
}

// MARK: - Settings

/// Single-row application settings, stored in SQLite.
public struct AppSettings: Codable, Sendable, Hashable {
    public var id: Int = 1

    /// Fallback confidence threshold for classes without a per-class entry.
    public var confidence: Double = 0.55
    /// Minimum Vision confidence per class. Vision's animal model is less calibrated
    /// than the human one, so animals default lower than people.
    public var classConfidences: [ObjectClass: Double] = [
        .person: 0.5,
        .animal: 0.35,
        .vehicle: 0.45,
        .text: 0.5,
    ]
    public var minObjectSize: Double = 0.1
    public var detectionFPS: Int = 5
    public var enabledObjects: [ObjectClass] = [.person, .animal]
    /// Recordings older than this many days are deleted.
    public var recordingRetentionDays: Int = 30
    /// Maximum disk space SwiftNVR may use (recordings, snapshots and database) in gigabytes.
    public var storageLimitGB: Int = 50
    /// Light / dark / follow the system appearance.
    public var appearance: AppAppearance = .system
    /// How many minutes each continuous/events MP4 file records before rotating.
    public var recordingSegmentMinutes: Int = 5
    /// Generic motion detector sensitivity (low = fewer false triggers, high = more sensitive).
    public var motionSensitivity: MotionSensitivity = .low
    /// Whether automatic backups of the database are created on an interval.
    public var backupEnabled: Bool = false
    /// How often automatic backups are created when enabled.
    public var backupInterval: BackupInterval = .daily
    /// How many automatic backups to keep; older ones are pruned.
    public var backupRetentionCount: Int = 7
    /// Custom recordings root (e.g. on an external drive). `nil` uses the default
    /// `Application Support/SwiftNVR/recordings` location.
    public var recordingsDirectoryPath: String? = nil

    public init() {}

    /// Minimum Vision confidence for `objectClass`: its per-class entry, else the base.
    public func confidence(for objectClass: ObjectClass) -> Double {
        classConfidences[objectClass] ?? confidence
    }

    public func isObjectEnabled(_ object: ObjectClass) -> Bool {
        enabledObjects.contains(object)
    }

    public mutating func toggleObject(_ object: ObjectClass) {
        guard object != .face else { return }
        enabledObjects.removeAll { $0 == .face }
        if let index = enabledObjects.firstIndex(of: object) {
            enabledObjects.remove(at: index)
        } else {
            enabledObjects.append(object)
        }
        let order = ObjectClass.allCases
        enabledObjects.sort { (order.firstIndex(of: $0) ?? Int.max) < (order.firstIndex(of: $1) ?? Int.max) }
    }
}

// MARK: - Paths

public enum AppPaths {
    public static let bytesPerGigabyte: Int64 = 1_000_000_000

    /// Total size on disk of everything SwiftNVR stores (recordings, snapshots, database).
    /// A custom recordings root outside Application Support is counted separately.
    public static func storageUsageBytes(recordingsDirectory customRecordings: URL? = nil) -> Int64 {
        let fm = FileManager.default
        func bytes(in directory: URL) -> Int64 {
            guard let enumerator = fm.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: []
            ) else { return 0 }
            var total: Int64 = 0
            for case let file as URL in enumerator {
                let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                total += Int64(values?.fileSize ?? 0)
            }
            return total
        }
        let base = applicationSupportDirectory()
        var total = bytes(in: base)
        if let customRecordings {
            let custom = customRecordings.standardizedFileURL.path
            let insideBase = custom.hasPrefix(base.standardizedFileURL.path + "/")
            if !insideBase {
                total += bytes(in: customRecordings)
            }
        }
        return total
    }

    /// `~/Library/Application Support/SwiftNVR`
    public static func applicationSupportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("SwiftNVR", isDirectory: true)
    }

    public static func databaseURL() -> URL {
        applicationSupportDirectory().appendingPathComponent("swiftnvr.sqlite")
    }

    /// Event snapshots live next to the database in `snapshots/`.
    public static func snapshotsDirectory() -> URL {
        applicationSupportDirectory().appendingPathComponent("snapshots", isDirectory: true)
    }

    /// Recordings live in `recordings/<cameraID>/…`. When `customPath` is set (a user-chosen
    /// folder, e.g. on an external drive), that folder itself is the recordings root.
    public static func recordingsDirectory(customPath: String? = nil) -> URL {
        if let customPath, !customPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: customPath, isDirectory: true)
        }
        return applicationSupportDirectory().appendingPathComponent("recordings", isDirectory: true)
    }

    /// Automatic database backups live in `Backups/` as `*.swiftnvrbackup` files.
    public static func backupsDirectory() -> URL {
        applicationSupportDirectory().appendingPathComponent("Backups", isDirectory: true)
    }
}
