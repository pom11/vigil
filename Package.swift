// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "vigil",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "vigil", targets: ["vigil"]),
        .library(name: "VigilCore", targets: ["VigilCore"]),
        .library(name: "VigilTestKit", targets: ["VigilTestKit"]),
    ],
    dependencies: [
        // Linked from Phase 2 on; declared now per the plan.
        .package(url: "https://github.com/steelbrain/IPCamKit.git", exact: "0.5.0"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        .package(url: "https://github.com/mattt/swift-toml.git", .upToNextMinor(from: "2.3.1")),
    ],
    targets: [
        .target(
            name: "VigilCore",
            dependencies: [
                .product(name: "TOML", package: "swift-toml"),
            ]
        ),
        // The driver implements VigilCore.DeviceDriver and reads VigilCore's
        // DeviceConfig + DeviceHTTPClient, so the dependency is load-bearing.
        // It stays one-directional: VigilCore never names a vendor.
        .target(name: "VigilHikvision", dependencies: ["VigilCore"]),
        .target(name: "VigilAxis", dependencies: ["VigilCore"]),
        .target(name: "VigilStream"),
        .target(name: "VigilDecode"),
        .target(name: "VigilTerm"),
        .target(name: "VigilTUI"),
        // Depends on VigilCore for LockoutGuard.scratch() — the only
        // product type this kit extends. Nothing in VigilCore depends
        // back, so the graph stays a DAG.
        .target(name: "VigilTestKit", dependencies: ["VigilCore"]),
        .executableTarget(
            name: "vigil",
            dependencies: [
                "VigilCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "VigilAxisTests",
            dependencies: ["VigilAxis", "VigilCore", "VigilTestKit"]
        ),
        .testTarget(
            name: "VigilCoreTests",
            dependencies: ["VigilCore", "VigilTestKit"]
        ),
        .testTarget(
            name: "VigilHikvisionTests",
            dependencies: ["VigilHikvision", "VigilCore", "VigilTestKit"]
        ),
        .testTarget(
            name: "VigilTestKitTests",
            dependencies: ["VigilTestKit"]
        ),
    ]
)
