// swift-tools-version: 6.2
import PackageDescription

// SwiftNVRKit has no third-party dependencies: only Apple frameworks and the
// system SQLite library that ships with macOS.
let package = Package(
    name: "SwiftNVRKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "SwiftNVRKit", targets: ["SwiftNVRKit"]),
        .executable(name: "nvr-probe", targets: ["NVRProbe"]),
    ],
    targets: [
        .target(
            name: "SwiftNVRKit",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "NVRProbe",
            dependencies: ["SwiftNVRKit"]
        ),
        .testTarget(
            name: "SwiftNVRKitTests",
            dependencies: ["SwiftNVRKit"]
        ),
    ]
)
