import Foundation

/// Sample data used by the M0/M1 shell. It stands in for a real camera pipeline so the
/// UI can be built and reviewed against realistic content. Detection classes mirror what
/// Apple's built-in Vision models can produce: person, animal, face and text.
public enum Fixtures {
    public static let cameras: [Camera] = [
        Camera(
            id: "cam-front-porch", name: "Front Porch", model: "Reolink RLC-810A", host: "192.168.1.42",
            scene: .porch, codec: "H.265", resolution: "4K", eventsToday: 3,
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.94")],
            sortOrder: 0
        ),
        Camera(
            id: "cam-driveway", name: "Driveway", model: "Reolink RLC-820A", host: "192.168.1.43",
            scene: .driveway, codec: "H.265", resolution: "4K", eventsToday: 1,
            boxes: [BoundingBox(x: 0.452, y: 0.51, width: 0.092, height: 0.265, label: "person 0.88")],
            sortOrder: 1
        ),
        Camera(
            id: "cam-backyard", name: "Backyard", model: "Reolink RLC-520A", host: "192.168.1.44",
            scene: .yard, codec: "H.265", resolution: "2K", eventsToday: 1,
            boxes: [BoundingBox(x: 0.50, y: 0.565, width: 0.22, height: 0.225, label: "animal 0.91")],
            sortOrder: 2
        ),
        Camera(
            id: "cam-side-gate", name: "Side Gate", model: "Tapo C120", host: "192.168.1.51",
            scene: .gate, codec: "H.264", resolution: "2K", eventsToday: 1,
            boxes: [BoundingBox(x: 0.353, y: 0.30, width: 0.15, height: 0.072, label: "text 0.86")],
            sortOrder: 3
        ),
        Camera(
            id: "cam-garage", name: "Garage", model: "Amcrest IP5M", host: "192.168.1.52",
            scene: .garage, codec: "H.265", resolution: "2K", eventsToday: 1,
            boxes: [BoundingBox(x: 0.52, y: 0.42, width: 0.10, height: 0.36, label: "person 0.86")],
            sortOrder: 4
        ),
        Camera(
            id: "cam-living-room", name: "Living Room", model: "Tapo C210", host: "192.168.1.61",
            scene: .living, codec: "H.264", resolution: "2K", recordMode: .motion, eventsToday: 0,
            sortOrder: 5
        ),
    ]

    public static let events: [DetectionEvent] = [
        DetectionEvent(
            id: "evt-1842-porch", title: "Person at Front Porch", objectClass: .person, confidence: 0.94,
            cameraName: "Front Porch", scene: .porch,
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.94")],
            timeLabel: "18:42", metaText: "Today 18:42:07 · 14 s · Front Porch", durationLabel: "0:14",
            zone: "Front steps",
            summary: "A person in a dark jacket walked up the porch steps, set down a small package, and left after 14 seconds.",
            sortOrder: 0
        ),
        DetectionEvent(
            id: "evt-1910-porch", title: "Person at Front Door", objectClass: .person, confidence: 0.90,
            cameraName: "Front Porch", scene: .porch,
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.90")],
            timeLabel: "19:10", metaText: "Today 19:10:12 · 8 s · Front Porch", durationLabel: "0:08",
            zone: "Front steps",
            summary: "A person walked up to the front door, waited a few seconds, and left without knocking.",
            sortOrder: 1
        ),
        DetectionEvent(
            id: "evt-1838-driveway", title: "Person at Driveway", objectClass: .person, confidence: 0.88,
            cameraName: "Driveway", scene: .driveway,
            boxes: [BoundingBox(x: 0.452, y: 0.51, width: 0.092, height: 0.265, label: "person 0.88")],
            timeLabel: "18:38", metaText: "Today 18:38:21 · 9 s · Driveway", durationLabel: "0:09",
            zone: "Driveway",
            summary: "A person walked up the driveway toward the garage, paused at the side door, then walked back out to the street.",
            sortOrder: 2
        ),
        DetectionEvent(
            id: "evt-1752-yard", title: "Animal in Backyard", objectClass: .animal, confidence: 0.91,
            cameraName: "Backyard", scene: .yard,
            boxes: [BoundingBox(x: 0.50, y: 0.565, width: 0.22, height: 0.225, label: "animal 0.91")],
            timeLabel: "17:52", metaText: "Today 17:52:10 · 22 s · Backyard", durationLabel: "0:22",
            zone: "Lawn",
            summary: "An animal walked along the back fence and disappeared behind the shed.",
            sortOrder: 3
        ),
        DetectionEvent(
            id: "evt-1720-porch-face", title: "Face at Front Porch", objectClass: .face, confidence: 0.97,
            cameraName: "Front Porch", scene: .porch,
            boxes: [BoundingBox(x: 0.615, y: 0.545, width: 0.04, height: 0.06, label: "face 0.97")],
            timeLabel: "17:20", metaText: "Today 17:20:04 · 6 s · Front Porch", durationLabel: "0:06",
            zone: "Front steps", reviewed: true,
            summary: "A face was clearly visible at the front door for six seconds.",
            sortOrder: 4
        ),
        DetectionEvent(
            id: "evt-1605-gate", title: "Text at Side Gate", objectClass: .text, confidence: 0.86,
            cameraName: "Side Gate", scene: .gate,
            boxes: [BoundingBox(x: 0.353, y: 0.30, width: 0.15, height: 0.072, label: "text 0.86")],
            timeLabel: "16:05", metaText: "Today 16:05:33 · 11 s · Side Gate", durationLabel: "0:11",
            zone: "Gate", reviewed: true,
            summary: "Text on the side-gate sign was recognized as “PRIVATE PROPERTY”.",
            sortOrder: 5
        ),
        DetectionEvent(
            id: "evt-1544-garage", title: "Person in Garage", objectClass: .person, confidence: 0.86,
            cameraName: "Garage", scene: .garage,
            boxes: [BoundingBox(x: 0.52, y: 0.42, width: 0.10, height: 0.36, label: "person 0.86")],
            timeLabel: "15:44", metaText: "Today 15:44:02 · 18 s · Garage", durationLabel: "0:18",
            zone: "Garage", reviewed: true,
            summary: "A person walked into the garage and out of view after 18 seconds.",
            sortOrder: 6
        ),
    ]

    public static func settings() -> AppSettings {
        var settings = AppSettings()
        settings.recordingDirectory = AppPaths.defaultRecordingDirectory()
        return settings
    }
}
