import CoreGraphics
import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("MotionZoneFilter")
struct MotionZoneFilterTests {
    private func polygon(_ points: [(UInt16, UInt16)]) -> HKSV1799ZonePolygon {
        HKSV1799ZonePolygon(vertices: points.map { HKSV1799ZoneVertex(x: $0.0, y: $0.1) })
    }

    private func rectangle(_ x0: UInt16, _ y0: UInt16, _ x1: UInt16, _ y1: UInt16) -> HKSV1799ZonePolygon {
        polygon([(x0, y0), (x1, y0), (x1, y1), (x0, y1)])
    }

    private func zone(_ method: HKSV1799ZoneMethod, _ polygons: [HKSV1799ZonePolygon]) -> HKSV1799CameraZone {
        HKSV1799CameraZone(method: method, polygons: polygons)
    }

    private func makeFilter(
        active: Bool = true,
        zones: [HKSV1799CameraZone],
        sensorWidth: Int = 100,
        sensorHeight: Int = 100
    ) -> MotionZoneFilter {
        MotionZoneFilter(
            active: active,
            zones: HKSV1799CameraZones(zones: zones),
            sensorWidth: sensorWidth,
            sensorHeight: sensorHeight
        )
    }

    @Test("normal polygon: inside, outside and edge points")
    func normalContainment() {
        let filter = makeFilter(zones: [zone(.normal, [rectangle(20, 20, 80, 80)])])
        #expect(filter.isFiltering)
        #expect(filter.allows(center: CGPoint(x: 0.5, y: 0.5)))
        #expect(!filter.allows(center: CGPoint(x: 0.1, y: 0.1)))
        #expect(!filter.allows(center: CGPoint(x: 0.9, y: 0.5)))
        #expect(!filter.allows(center: CGPoint(x: 0.5, y: 0.9)))
        // Edges and corners count as inside.
        #expect(filter.allows(center: CGPoint(x: 0.2, y: 0.5)))
        #expect(filter.allows(center: CGPoint(x: 0.5, y: 0.2)))
        #expect(filter.allows(center: CGPoint(x: 0.8, y: 0.8)))

        let triangle = makeFilter(zones: [zone(.normal, [polygon([(0, 0), (100, 0), (0, 100)])])])
        #expect(triangle.allows(center: CGPoint(x: 0.2, y: 0.2)))
        // On the hypotenuse x + y == 1.
        #expect(triangle.allows(center: CGPoint(x: 0.5, y: 0.5)))
        #expect(!triangle.allows(center: CGPoint(x: 0.6, y: 0.6)))
    }

    @Test("normal union across polygons in one entry and across entries")
    func normalUnion() {
        let oneEntry = makeFilter(zones: [zone(.normal, [rectangle(0, 0, 40, 100), rectangle(60, 0, 100, 100)])])
        #expect(oneEntry.allows(center: CGPoint(x: 0.2, y: 0.5)))
        #expect(oneEntry.allows(center: CGPoint(x: 0.8, y: 0.5)))
        #expect(!oneEntry.allows(center: CGPoint(x: 0.5, y: 0.5)))

        let twoEntries = makeFilter(zones: [
            zone(.normal, [rectangle(0, 0, 40, 100)]),
            zone(.normal, [rectangle(60, 0, 100, 100)]),
        ])
        #expect(twoEntries.allows(center: CGPoint(x: 0.2, y: 0.5)))
        #expect(twoEntries.allows(center: CGPoint(x: 0.8, y: 0.5)))
        #expect(!twoEntries.allows(center: CGPoint(x: 0.5, y: 0.5)))
    }

    @Test("inverted polygons veto hits and allow everything outside")
    func inverted() {
        let filter = makeFilter(zones: [zone(.inverted, [rectangle(20, 20, 80, 80)])])
        #expect(filter.isFiltering)
        #expect(!filter.allows(center: CGPoint(x: 0.5, y: 0.5)))
        #expect(filter.allows(center: CGPoint(x: 0.1, y: 0.1)))
        #expect(filter.allows(center: CGPoint(x: 0.9, y: 0.5)))
        // An edge hit is inside, so it vetoes.
        #expect(!filter.allows(center: CGPoint(x: 0.2, y: 0.5)))

        let multiple = makeFilter(zones: [
            zone(.inverted, [rectangle(0, 0, 40, 100), rectangle(60, 0, 100, 100)]),
            zone(.inverted, [rectangle(45, 45, 55, 55)]),
        ])
        #expect(!multiple.allows(center: CGPoint(x: 0.2, y: 0.5)))
        #expect(!multiple.allows(center: CGPoint(x: 0.8, y: 0.5)))
        #expect(!multiple.allows(center: CGPoint(x: 0.5, y: 0.5)))
        #expect(multiple.allows(center: CGPoint(x: 0.5, y: 0.2)))
    }

    @Test("normal and inverted entries combine: inside normal and outside inverted")
    func mixedNormalAndInverted() {
        let normal = zone(.normal, [rectangle(10, 10, 90, 90)])
        let inverted = zone(.inverted, [rectangle(40, 40, 60, 60)])
        for zones in [[normal, inverted], [inverted, normal]] {
            let filter = makeFilter(zones: zones)
            #expect(filter.allows(center: CGPoint(x: 0.2, y: 0.2)))
            #expect(!filter.allows(center: CGPoint(x: 0.5, y: 0.5)))
            #expect(!filter.allows(center: CGPoint(x: 0.95, y: 0.5)))
        }
    }

    @Test("inactive or empty zones allow everything")
    func inactiveAndEmpty() {
        let inactive = makeFilter(active: false, zones: [zone(.normal, [rectangle(20, 20, 80, 80)])])
        #expect(!inactive.isFiltering)
        #expect(inactive.allows(center: CGPoint(x: 0.1, y: 0.1)))
        #expect(inactive.allows(center: CGPoint(x: 0.5, y: 0.5)))

        let empty = makeFilter(zones: [])
        #expect(!empty.isFiltering)
        #expect(empty.allows(center: CGPoint(x: 0, y: 0)))
        #expect(empty.allows(center: CGPoint(x: 1, y: 1)))
        #expect(empty.allows(center: CGPoint(x: 0.5, y: 0.5)))

        let noPolygons = makeFilter(zones: [zone(.normal, []), zone(.inverted, [])])
        #expect(!noPolygons.isFiltering)
        #expect(noPolygons.allows(center: CGPoint(x: 0.5, y: 0.5)))
    }

    @Test("vertices are normalised by sensor width and height, not swapped")
    func vertexCoordinateConversion() {
        // 100 x 50 sensor pixels become 0.5 x 0.5 normalised on a 200 x 100 sensor.
        let filter = makeFilter(zones: [zone(.normal, [rectangle(0, 0, 100, 50)])],
                            sensorWidth: 200, sensorHeight: 100)
        #expect(filter.allows(center: CGPoint(x: 0.25, y: 0.25)))
        #expect(filter.allows(center: CGPoint(x: 0.49, y: 0.49)))
        #expect(!filter.allows(center: CGPoint(x: 0.51, y: 0.25)))
        #expect(!filter.allows(center: CGPoint(x: 0.25, y: 0.51)))

        let hd = makeFilter(zones: [zone(.normal, [rectangle(0, 0, 960, 540)])],
                        sensorWidth: 1920, sensorHeight: 1080)
        #expect(hd.allows(center: CGPoint(x: 0.49, y: 0.49)))
        #expect(!hd.allows(center: CGPoint(x: 0.51, y: 0.25)))
        #expect(!hd.allows(center: CGPoint(x: 0.25, y: 0.51)))

        // A non-positive sensor size cannot normalise, so it fails open.
        let badSize = makeFilter(zones: [zone(.normal, [rectangle(20, 20, 80, 80)])],
                             sensorWidth: 0, sensorHeight: 100)
        #expect(!badSize.isFiltering)
        #expect(badSize.allows(center: CGPoint(x: 0.1, y: 0.1)))
    }

    @Test("degenerate polygons and unknown methods are ignored")
    func degenerateAndUnknown() {
        let degenerate = makeFilter(zones: [zone(.normal, [polygon([(0, 0), (100, 100)])])])
        #expect(!degenerate.isFiltering)
        #expect(degenerate.allows(center: CGPoint(x: 0.9, y: 0.1)))

        let degenerateInverted = makeFilter(zones: [zone(.inverted, [polygon([(10, 10)])])])
        #expect(!degenerateInverted.isFiltering)
        #expect(degenerateInverted.allows(center: CGPoint(x: 0.1, y: 0.1)))

        // A degenerate entry alongside a valid one does not disable the valid one.
        let mixed = makeFilter(zones: [
            zone(.normal, [polygon([(0, 0), (100, 100)])]),
            zone(.normal, [rectangle(20, 20, 80, 80)]),
        ])
        #expect(mixed.allows(center: CGPoint(x: 0.5, y: 0.5)))
        #expect(!mixed.allows(center: CGPoint(x: 0.1, y: 0.1)))

        let unknown = makeFilter(zones: [zone(.unknownValue(99), [rectangle(0, 0, 100, 100)])])
        #expect(!unknown.isFiltering)
        #expect(unknown.allows(center: CGPoint(x: 0.5, y: 0.5)))
    }

    @Test("tuple initializer matches the labelled initializer")
    func tupleInitializer() {
        let zones = HKSV1799CameraZones(zones: [zone(.normal, [rectangle(20, 20, 80, 80)])])
        let labelled = MotionZoneFilter(active: true, zones: zones, sensorWidth: 100, sensorHeight: 100)
        let tuple = MotionZoneFilter((active: true, zones: zones, sensorWidth: 100, sensorHeight: 100))
        #expect(tuple.allows(center: CGPoint(x: 0.5, y: 0.5)) == labelled.allows(center: CGPoint(x: 0.5, y: 0.5)))
        #expect(tuple.allows(center: CGPoint(x: 0.1, y: 0.1)) == labelled.allows(center: CGPoint(x: 0.1, y: 0.1)))
    }
}

@Suite("HKSV1799RecordingHandler motion zones accessor")
struct MotionZoneAccessorTests {
    private func mzCharacteristic(type: String, format: HAPCharacteristicFormat = .tlv8) -> HAPCharacteristic {
        HAPCharacteristic(iid: 1, type: type, perms: [.pairedRead, .pairedWrite, .notify], format: format)
    }

    @Test("currentMotionZones returns written zones and the Active flag")
    func currentMotionZonesRoundTrip() async {
        let store = InMemoryHKSVIngestCredentialsStore()
        let handler = HKSV1799RecordingHandler(
            cameraID: "zone-cam",
            credentials: store,
            sensorUUID: HAPCameraAccessoryBuilder.sensorUUID(forCameraID: "zone-cam"),
            videoWidth: 1920,
            videoHeight: 1080
        )

        let initial = await handler.currentMotionZones()
        #expect(initial.active)
        #expect(initial.zones == HKSV1799CameraZones(zones: []))

        let zones = HKSV1799CameraZones(zones: [
            HKSV1799CameraZone(method: .inverted, polygons: [
                HKSV1799ZonePolygon(vertices: [
                    HKSV1799ZoneVertex(x: 0, y: 0),
                    HKSV1799ZoneVertex(x: 960, y: 0),
                    HKSV1799ZoneVertex(x: 960, y: 540),
                    HKSV1799ZoneVertex(x: 0, y: 540),
                ]),
            ]),
        ])
        let written = await handler.handleWrite(
            serviceType: "8021", characteristic: mzCharacteristic(type: "8022"),
            value: .tlv8(zones.encoded), responseRequested: false
        )
        #expect(written.result.status == .success)

        let activeWrite = await handler.handleWrite(
            serviceType: "8021", characteristic: mzCharacteristic(type: "B0", format: .uint32),
            value: .uint(0), responseRequested: false
        )
        #expect(activeWrite.result.status == .success)

        let current = await handler.currentMotionZones()
        #expect(!current.active)
        #expect(current.zones == zones)

        // The accessor snapshot builds a filter that honours the inactive flag.
        let inactiveFilter = MotionZoneFilter(
            active: current.active, zones: current.zones, sensorWidth: 1920, sensorHeight: 1080
        )
        #expect(!inactiveFilter.isFiltering)
        #expect(inactiveFilter.allows(center: CGPoint(x: 0.25, y: 0.25)))
    }
}
