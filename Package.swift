// swift-tools-version:6.0
import PackageDescription

// Two targets (requirements/architecture.md A1): FleetCore holds the logic and is unit-tested,
// PrimeFleet is the SwiftUI app. No third-party dependencies.
let package = Package(
    name: "PrimeFleet",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FleetCore"),
        .executableTarget(name: "PrimeFleet", dependencies: ["FleetCore"]),
        .testTarget(name: "FleetCoreTests", dependencies: ["FleetCore"]),
    ]
)
