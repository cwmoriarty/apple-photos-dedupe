// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "ApplePhotosDedupe",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "DedupeEngine", targets: ["DedupeEngine"]),
        .executable(name: "ApplePhotosDedupe", targets: ["ApplePhotosDedupe"]),
    ],
    targets: [
        .target(
            name: "DedupeEngine",
            path: "Sources/DedupeEngine"
        ),
        .executableTarget(
            name: "ApplePhotosDedupe",
            dependencies: ["DedupeEngine"],
            path: "Sources/ApplePhotosDedupe"
        ),
        .testTarget(
            name: "DedupeEngineTests",
            dependencies: ["DedupeEngine"],
            path: "Tests/DedupeEngineTests"
        ),
    ]
)
