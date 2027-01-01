// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SatoshiMiner",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CPUScan"),
        // bitcoin-core/secp256k1 v0.7.1, unchanged files. See its README.
        .target(name: "CSecp256k1", exclude: ["COPYING", "README.md"], cSettings: [
            .define("ENABLE_MODULE_ELLSWIFT"),
            .define("ENABLE_MODULE_EXTRAKEYS"),
            .define("ENABLE_MODULE_SCHNORRSIG"),
        ]),
        .target(name: "MinerCore", dependencies: ["CPUScan", "CSecp256k1"]),
        .executableTarget(name: "SatoshiMiner", dependencies: ["MinerCore"]),
        .executableTarget(name: "miner-cli", dependencies: ["MinerCore"]),
        .testTarget(name: "MinerCoreTests", dependencies: ["MinerCore", "CSecp256k1"]),
    ],
    swiftLanguageModes: [.v5]
)
