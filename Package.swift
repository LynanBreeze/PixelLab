// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RawFlow",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "RawFlow",
            path: "Sources/RawFlow"
        ),
        .testTarget(
            name: "RawFlowTests",
            dependencies: ["RawFlow"],
            path: "Tests/RawFlowTests"
        ),
    ]
)
