// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PortlyMini",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "portlyd", targets: ["PortlyDaemon"]),
        .executable(name: "portly", targets: ["PortlyCLI"]),
        .library(name: "PortlyCore", targets: ["PortlyCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "PortlyCore",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "PortlyDaemon",
            dependencies: ["PortlyCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "PortlyCLI",
            dependencies: [
                "PortlyCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PortlyMiniTests",
            dependencies: ["PortlyDaemon", "PortlyCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
