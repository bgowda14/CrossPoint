// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CrossPoint",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "crosspoint", targets: ["crosspoint"])],
    targets: [
        .target(name: "CrossPointKit", linkerSettings: [.linkedLibrary("sqlite3")]),
        .executableTarget(name: "crosspoint", dependencies: ["CrossPointKit"]),
        .testTarget(name: "CrossPointKitTests", dependencies: ["CrossPointKit"]),
    ]
)
