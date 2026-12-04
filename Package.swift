// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TokenStats",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "TokenStatsCore", targets: ["TokenStatsCore"]),
        .executable(name: "tokenstats-import", targets: ["TokenStatsImport"]),
        .executable(name: "tokenstats-finance", targets: ["TokenStatsFinance"]),
        .executable(name: "TokenStats", targets: ["TokenStatsApp"]),
        .executable(name: "tokenstats-check", targets: ["TokenStatsCoreChecks"])
    ],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "TokenStatsCore", dependencies: ["CSQLite"], resources: [.process("Resources")]),
        .executableTarget(name: "TokenStatsApp", dependencies: ["TokenStatsCore"], resources: [.copy("Resources/CopilotMetrics")]),
        .executableTarget(name: "TokenStatsFinance", dependencies: ["TokenStatsCore"]),
        .executableTarget(name: "TokenStatsImport", dependencies: ["TokenStatsCore"]),
        .executableTarget(
            name: "TokenStatsCoreChecks",
            dependencies: ["TokenStatsCore"],
            path: "Tests/TokenStatsCoreChecks",
            resources: [.copy("Fixtures")]
        )
    ]
)
