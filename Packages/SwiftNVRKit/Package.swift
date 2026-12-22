// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SwiftNVRKit",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "SwiftNVRKit", targets: ["SwiftNVRKit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
    ],
    targets: [
        .target(
            name: "SwiftNVRKit",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .testTarget(
            name: "SwiftNVRKitTests",
            dependencies: ["SwiftNVRKit"]
        ),
    ]
)
