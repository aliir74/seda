// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Seda",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .library(name: "SedaCore", targets: ["SedaCore"]),
        .executable(name: "SedaApp", targets: ["SedaApp"])
    ],
    targets: [
        .target(
            name: "SedaCore",
            path: "Sources/SedaCore"
        ),
        .executableTarget(
            name: "SedaApp",
            dependencies: ["SedaCore"],
            path: "Sources/SedaApp"
        ),
        .testTarget(
            name: "SedaCoreTests",
            dependencies: ["SedaCore"],
            path: "Tests/SedaCoreTests"
        )
    ]
)
