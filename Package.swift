// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "SpaceRecall",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "SpaceKit", targets: ["SpaceKit"]),
        .executable(name: "srprobe", targets: ["srprobe"]),
        .executable(name: "SpaceRecall", targets: ["SpaceRecall"]),
    ],
    targets: [
        // Isolated module: display identity, Spaces inventory/membership/move, window lookup, placement.
        .target(name: "SpaceKit", linkerSettings: [
            .linkedFramework("AppKit"),
            .linkedFramework("ApplicationServices"),
            .linkedFramework("IOKit"),
        ]),
        // Profiles, resolution, planning, persistence, sleep/reconnect state machine.
        .target(name: "SpaceRecallCore", dependencies: ["SpaceKit"]),
        // Menu bar app.
        .executableTarget(name: "SpaceRecall", dependencies: ["SpaceRecallCore", "SpaceKit"],
                          linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("ServiceManagement")]),
        // Prototype CLI used to validate capabilities on the target Mac.
        .executableTarget(name: "srprobe", dependencies: ["SpaceKit"]),
        .testTarget(name: "SpaceRecallCoreTests", dependencies: ["SpaceRecallCore", "SpaceKit"]),
    ]
)
