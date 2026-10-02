// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "StayOn",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "StayOn", path: "Sources/StayOn")
    ]
)
