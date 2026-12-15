// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ImmiBridgeDeletionSafety",
    defaultLocalization: "en",
    platforms: [.macOS(.v12)],
    products: [.library(name: "DeletionSafety", targets: ["DeletionSafety"]), .executable(name: "immibridge", targets: ["ImmiBridgeCLI"]), .executable(name: "photoweft", targets: ["ImmiBridgeCLI"])],
    targets: [
        .target(name: "DeletionSafety", path: "ImmiBridge/ImmiBridge/Core", sources: ["DeletionSafety.swift", "ForwardSyncCatalog.swift", "ForwardImmichAPI.swift", "ImmichAuthentication.swift", "TestEnvironmentBoundary.swift", "SyncRuntimeStatus.swift", "ForwardMatching.swift", "ServiceLifecycle.swift", "LocalControlProtocol.swift", "LocalControlSocket.swift", "CLIArguments.swift", "AppInstanceLease.swift", "ApplicationIdentity.swift", "UIStrings.swift"], resources: [.process("Resources")]),
        .executableTarget(name: "ImmiBridgeCLI", dependencies: ["DeletionSafety"], path: "Sources/ImmiBridgeCLI"),
        .target(name: "SchedulerTestSupport", path: "tests/SchedulerSupport"),
        .target(name: "SchedulerUnderTest", dependencies: ["SchedulerTestSupport"], path: "ImmiBridge/ImmiBridge/UI", sources: ["BackupScheduler.swift"]),
        .testTarget(name: "SchedulerTests", dependencies: ["SchedulerUnderTest", "SchedulerTestSupport"], path: "tests/SchedulerTests"),
        .testTarget(name: "DeletionSafetyTests", dependencies: ["DeletionSafety"], path: "tests/DeletionSafetyTests")
    ]
)
