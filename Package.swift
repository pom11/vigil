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
        // 2.4: apps/Vigil is a separate package and can only link PRODUCTS.
        // Without these two the live-tile app cannot see the StreamHub
        // (2.1) or the decoder (2.2) at all.
        .library(name: "VigilStream", targets: ["VigilStream"]),
        .library(name: "VigilDecode", targets: ["VigilDecode"]),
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
        .target(name: "VigilHikvision", dependencies: ["VigilCore", "VigilStream"]),
        .target(name: "VigilAxis", dependencies: ["VigilCore"]),
        // Task 1.6b: the first target to link IPCamKit. Until this line the
        // manifest's dependency was declared and unused, which SwiftPM
        // reported on every build ("dependency 'ipcamkit' is not used by any
        // target") — that notice is this target's job description.
        .target(
            name: "VigilStream",
            dependencies: [
                "VigilCore",
                .product(name: "IPCamKit", package: "IPCamKit"),
            ]
        ),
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
                // 1.9's `device probe` is the one place in the project allowed to
                // know both vendors — the vendor-blind `DeviceDriver` contract has
                // to be broken by SOMETHING, and 1.6/1.8 both left this target as
                // the owner of that single switch. VigilStream too: a Hikvision
                // device with no `http_port` is built by 1.6c's branch-aware
                // factory, whose signature names an `RTSPProbe`.
                "VigilHikvision",
                "VigilAxis",
                "VigilStream",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        // Task 1.9: the commands run in-process — a temp VIGIL_CONFIG, a
        // MemorySecretStore, a guard on a scratch file, a driver factory that
        // never opens a socket. `@testable` because the command structs are
        // internal: this is the executable's own test target, not a consumer.
        .testTarget(
            name: "vigilTests",
            dependencies: [
                "vigil",
                "VigilCore",
                "VigilTestKit",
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
            dependencies: ["VigilHikvision", "VigilStream", "VigilCore", "VigilTestKit"]
        ),
        .testTarget(
            name: "VigilStreamTests",
            dependencies: ["VigilStream", "VigilCore", "VigilTestKit"]
        ),
        .testTarget(
            name: "VigilDecodeTests",
            dependencies: ["VigilDecode", "VigilCore", "VigilStream",
                           .product(name: "IPCamKit", package: "IPCamKit")]
        ),
        .testTarget(
            name: "VigilTestKitTests",
            dependencies: ["VigilTestKit"]
        ),
    ]
)
