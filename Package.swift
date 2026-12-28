// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "RapidMLX",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "RapidMLX",
            targets: ["RapidMLX"]
        ),
    ],
    targets: [
        .target(
            name: "RapidMLX"
        ),
        .testTarget(
            name: "RapidMLXTests",
            dependencies: ["RapidMLX"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
