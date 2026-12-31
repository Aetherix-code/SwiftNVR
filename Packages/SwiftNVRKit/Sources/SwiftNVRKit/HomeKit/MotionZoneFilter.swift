import CoreGraphics
import Foundation

/// Pure HomeKit motion-zone (Camera Zones v2, characteristic `8022`) filter for
/// detection-driven motion.
///
/// Vertices arrive as packed uint16 sensor coordinates (origin top-left) and are
/// normalised by the sensor width/height, so `allows(center:)` takes a detection
/// centre in the same normalised, top-left-origin space that
/// `TrackedDetection.boundingBox` uses (`midX`/`midY`).
///
/// Semantics, combining every `HKSV1799CameraZone` entry:
///
/// - Inactive, or no effective (non-degenerate) polygons: allow everything.
/// - Normal (method 1): the centre must lie inside at least one Normal polygon
///   (union across entries and polygons).
/// - Inverted (method 2): the centre must lie outside every Inverted polygon
///   (intersection of exteriors; an Inverted polygon vetoes a hit).
/// - A centre must satisfy both kinds when both are present.
///
/// Points on a polygon edge count as inside, so an edge hit allows a Normal
/// zone and vetoes an Inverted one. Polygons with fewer than three vertices and
/// entries with unknown methods are ignored.
public struct MotionZoneFilter: Sendable {
    private let normalPolygons: [[CGPoint]]
    private let invertedPolygons: [[CGPoint]]

    /// True when at least one non-degenerate Normal or Inverted polygon is in
    /// force. When false, `allows(center:)` always returns true.
    public var isFiltering: Bool {
        !normalPolygons.isEmpty || !invertedPolygons.isEmpty
    }

    public init(
        active: Bool,
        zones: HKSV1799CameraZones,
        sensorWidth: Int,
        sensorHeight: Int
    ) {
        guard active, sensorWidth > 0, sensorHeight > 0 else {
            normalPolygons = []
            invertedPolygons = []
            return
        }
        var normal: [[CGPoint]] = []
        var inverted: [[CGPoint]] = []
        for zone in zones.zones {
            for polygon in zone.polygons where polygon.vertices.count >= 3 {
                let points = polygon.vertices.map { vertex in
                    CGPoint(x: Double(vertex.x) / Double(sensorWidth),
                            y: Double(vertex.y) / Double(sensorHeight))
                }
                switch zone.method {
                case .normal:
                    normal.append(points)
                case .inverted:
                    inverted.append(points)
                case .unknownValue:
                    continue
                }
            }
        }
        normalPolygons = normal
        invertedPolygons = inverted
    }

    /// Convenience spelling for the `(active, zones, sensorWidth, sensorHeight)`
    /// tuple form.
    public init(_ input: (active: Bool, zones: HKSV1799CameraZones, sensorWidth: Int, sensorHeight: Int)) {
        self.init(active: input.active, zones: input.zones,
                  sensorWidth: input.sensorWidth, sensorHeight: input.sensorHeight)
    }

    public func allows(center: CGPoint) -> Bool {
        if !normalPolygons.isEmpty, !normalPolygons.contains(where: { Self.contains($0, center) }) {
            return false
        }
        if invertedPolygons.contains(where: { Self.contains($0, center) }) {
            return false
        }
        return true
    }

    /// Ray-casting point-in-polygon test. A point on an edge or vertex counts
    /// as inside.
    static func contains(_ polygon: [CGPoint], _ point: CGPoint) -> Bool {
        guard polygon.count >= 3 else { return false }
        for index in polygon.indices {
            let next = polygon[(index + 1) % polygon.count]
            if onSegment(from: polygon[index], to: next, point: point) {
                return true
            }
        }
        var inside = false
        var previous = polygon[polygon.count - 1]
        for vertex in polygon {
            if (previous.y > point.y) != (vertex.y > point.y) {
                let xIntersection = (vertex.x - previous.x) * (point.y - previous.y) / (vertex.y - previous.y) + previous.x
                if point.x < xIntersection {
                    inside.toggle()
                }
            }
            previous = vertex
        }
        return inside
    }

    private static func onSegment(from a: CGPoint, to b: CGPoint, point: CGPoint) -> Bool {
        let cross = (point.x - a.x) * (b.y - a.y) - (point.y - a.y) * (b.x - a.x)
        guard abs(cross) <= 1e-9 * max(1, max(abs(b.x - a.x), abs(b.y - a.y))) else { return false }
        let dot = (point.x - a.x) * (point.x - b.x) + (point.y - a.y) * (point.y - b.y)
        return dot <= 1e-9
    }
}
