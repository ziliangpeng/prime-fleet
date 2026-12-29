// swift-tools-version:6.0
import PackageDescription

// Two app targets (requirements/system/platform.md): FleetCore holds the logic and is unit-tested,
// PrimeFleet is the SwiftUI app. fleet-daemon-probe is the issue #1 protocol spike CLI.
// No third-party dependencies.
let package = Package(
    name: "PrimeFleet",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FleetCore"),
        .executableTarget(name: "PrimeFleet", dependencies: ["FleetCore"]),
        .executableTarget(name: "fleet-daemon-probe", dependencies: ["FleetCore"]),
        .executableTarget(name: "fleet-preflight", dependencies: ["FleetCore"]),
        .testTarget(name: "FleetCoreTests", dependencies: ["FleetCore"]),
        .testTarget(name: "PrimeFleetTests", dependencies: ["FleetCore", "PrimeFleet"]),
    ]
)
