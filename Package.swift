// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Seda",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .library(name: "SedaCore", targets: ["SedaCore"]),
        .library(name: "SedaUI", targets: ["SedaUI"]),
        .executable(name: "SedaApp", targets: ["SedaApp"]),
    ],
    targets: [
        .target(
            name: "SedaCore",
            path: "Sources/SedaCore"
        ),
        .target(
            name: "SedaUI",
            dependencies: ["SedaCore"],
            path: "Sources/SedaUI"
        ),
        .executableTarget(
            name: "SedaApp",
            dependencies: ["SedaCore", "SedaUI"],
            path: "Sources/SedaApp"
        ),
        .testTarget(
            name: "SedaCoreTests",
            dependencies: ["SedaCore"],
            path: "Tests/SedaCoreTests"
        ),
        .target(
            name: "NotificationFixtures",
            path: "Tests/NotificationFixtures"
        ),
        .testTarget(
            name: "SedaUITests",
            dependencies: ["SedaCore", "SedaUI", "NotificationFixtures"],
            path: "Tests/SedaUITests"
        ),
    ]
)
