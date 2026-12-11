// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LinkKeeperCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "LinkKeeperCore", targets: ["LinkKeeperCore"]),
        .executable(name: "lk", targets: ["lk"]),
    ],
    targets: [
        .target(name: "LinkKeeperCore"),
        .executableTarget(name: "lk", dependencies: ["LinkKeeperCore"]),
        .testTarget(name: "LinkKeeperCoreTests", dependencies: ["LinkKeeperCore"]),
    ]
)
