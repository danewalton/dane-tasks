// swift-tools-version: 5.9
import PackageDescription

// Platform-independent logic shared by the iOS app (and later by App Intents,
// a widget, or a share extension). Builds and tests on macOS and Linux.
let package = Package(
    name: "DaneTasksKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "DaneTasksKit", targets: ["DaneTasksKit"]),
    ],
    targets: [
        .target(
            name: "DaneTasksKit",
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
        .testTarget(
            name: "DaneTasksKitTests",
            dependencies: ["DaneTasksKit"],
            resources: [.copy("Fixtures")],
            swiftSettings: [.enableExperimentalFeature("StrictConcurrency")]
        ),
    ]
)
