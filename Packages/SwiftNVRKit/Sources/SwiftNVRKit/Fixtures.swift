import Foundation

/// Sample data used by the M0 shell. It stands in for a real camera pipeline so the
/// UI can be built and reviewed against realistic content.
public enum Fixtures {
    public static let cameras: [Camera] = [
        Camera(
            id: "cam-front-porch", name: "Front Porch", model: "Reolink RLC-810A", host: "192.168.1.42",
            scene: .porch, codec: "H.265", resolution: "4K", eventsToday: 2,
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.94")],
            sortOrder: 0
        ),
        Camera(
            id: "cam-driveway", name: "Driveway", model: "Reolink RLC-820A", host: "192.168.1.43",
            scene: .driveway, codec: "H.265", resolution: "4K", eventsToday: 4,
            boxes: [
                BoundingBox(x: 0.54, y: 0.525, width: 0.405, height: 0.285, label: "car 0.97", alignRight: true),
                BoundingBox(x: 0.452, y: 0.51, width: 0.092, height: 0.265, label: "person 0.88"),
            ],
            sortOrder: 1
        ),
        Camera(
            id: "cam-backyard", name: "Backyard", model: "Reolink RLC-520A", host: "192.168.1.44",
            scene: .yard, codec: "H.265", resolution: "2K", eventsToday: 1,
            boxes: [BoundingBox(x: 0.456, y: 0.505, width: 0.106, height: 0.315, label: "person 0.91")],
            sortOrder: 2
        ),
        Camera(
            id: "cam-side-gate", name: "Side Gate", model: "Tapo C120", host: "192.168.1.51",
            scene: .gate, codec: "H.264", resolution: "2K", eventsToday: 0,
            boxes: [BoundingBox(x: 0.552, y: 0.50, width: 0.086, height: 0.288, label: "person 0.86")],
            sortOrder: 3
        ),
        Camera(
            id: "cam-garage", name: "Garage", model: "Amcrest IP5M", host: "192.168.1.52",
            scene: .garage, codec: "H.265", resolution: "2K", eventsToday: 0,
            boxes: [BoundingBox(x: 0.385, y: 0.46, width: 0.43, height: 0.295, label: "car 0.97")],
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
            id: "evt-1842-porch", title: "Person at Front Porch", objectLabel: "Person",
            cameraName: "Front Porch", scene: .porch,
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.94")],
            timeLabel: "18:42", metaText: "Today 18:42:07 · 14 s · Front Porch", durationLabel: "0:14",
            confidenceText: "0.94", zone: "Front steps",
            summary: "A person in a dark jacket walked up the porch steps, set down a small package, and left after 14 seconds.",
            sortOrder: 0
        ),
        DetectionEvent(
            id: "evt-1910-porch", title: "Person at Front Door", objectLabel: "Person",
            cameraName: "Front Porch", scene: .porch,
            boxes: [BoundingBox(x: 0.584, y: 0.522, width: 0.096, height: 0.28, label: "person 0.90")],
            timeLabel: "19:10", metaText: "Today 19:10:12 · 8 s · Front Porch", durationLabel: "0:08",
            confidenceText: "0.90", zone: "Front steps",
            summary: "A person walked up to the front door, waited a few seconds, and left without knocking.",
            sortOrder: 1
        ),
        DetectionEvent(
            id: "evt-1838-driveway", title: "Person at Driveway", objectLabel: "Person",
            cameraName: "Driveway", scene: .driveway,
            boxes: [BoundingBox(x: 0.452, y: 0.51, width: 0.092, height: 0.265, label: "person 0.88")],
            timeLabel: "18:38", metaText: "Today 18:38:21 · 9 s · Driveway", durationLabel: "0:09",
            confidenceText: "0.88", zone: "Driveway",
            summary: "A person walked up the driveway toward the garage, paused at the side door, then walked back out to the street.",
            sortOrder: 2
        ),
        DetectionEvent(
            id: "evt-1752-yard", title: "Person in Backyard", objectLabel: "Person",
            cameraName: "Backyard", scene: .yard,
            boxes: [BoundingBox(x: 0.456, y: 0.505, width: 0.106, height: 0.315, label: "person 0.91")],
            timeLabel: "17:52", metaText: "Today 17:52:10 · 22 s · Backyard", durationLabel: "0:22",
            confidenceText: "0.91", zone: "Lawn",
            summary: "A person crossed the lawn from the side fence toward the shed, stayed near the gate for a few seconds, and left.",
            sortOrder: 3
        ),
        DetectionEvent(
            id: "evt-1720-driveway-car", title: "Car in Driveway", objectLabel: "Vehicle", isVehicle: true,
            cameraName: "Driveway", scene: .driveway,
            boxes: [BoundingBox(x: 0.54, y: 0.525, width: 0.405, height: 0.285, label: "car 0.97", alignRight: true)],
            timeLabel: "17:20", metaText: "Today 17:20:04 · 31 s · Driveway", durationLabel: "0:31",
            confidenceText: "0.97", zone: "Driveway", reviewed: true,
            summary: "A dark SUV pulled into the driveway and parked for about half a minute before reversing back onto the street.",
            sortOrder: 4
        ),
        DetectionEvent(
            id: "evt-1605-gate", title: "Person at Side Gate", objectLabel: "Person",
            cameraName: "Side Gate", scene: .gate,
            boxes: [BoundingBox(x: 0.552, y: 0.50, width: 0.086, height: 0.288, label: "person 0.86")],
            timeLabel: "16:05", metaText: "Today 16:05:33 · 11 s · Side Gate", durationLabel: "0:11",
            confidenceText: "0.86", zone: "Gate", reviewed: true,
            summary: "A person opened the side gate, walked through, and closed it behind them.",
            sortOrder: 5
        ),
        DetectionEvent(
            id: "evt-1544-garage-car", title: "Car in Garage", objectLabel: "Vehicle", isVehicle: true,
            cameraName: "Garage", scene: .garage,
            boxes: [BoundingBox(x: 0.385, y: 0.46, width: 0.43, height: 0.295, label: "car 0.97")],
            timeLabel: "15:44", metaText: "Today 15:44:02 · 18 s · Garage", durationLabel: "0:18",
            confidenceText: "0.97", zone: "Garage", reviewed: true,
            summary: "The garage door opened briefly and a car moved into the garage.",
            sortOrder: 6
        ),
    ]

    public static func settings() -> AppSettings {
        var settings = AppSettings()
        settings.recordingDirectory = AppPaths.defaultRecordingDirectory()
        return settings
    }
}
