// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GNirl",
    platforms: [
        .macOS(.v14)
    ],
    dependencies: [],
    targets: [
        .executableTarget(
            name: "GNirl",
            path: "Sources"
        )
    ]
)
