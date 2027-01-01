// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SatoshiMiner",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CPUScan"),
        .target(name: "MinerCore", dependencies: ["CPUScan"]),
        .executableTarget(name: "SatoshiMiner", dependencies: ["MinerCore"]),
        .executableTarget(name: "miner-cli", dependencies: ["MinerCore"]),
        .testTarget(name: "MinerCoreTests", dependencies: ["MinerCore"]),
    ],
    swiftLanguageModes: [.v5]
)
