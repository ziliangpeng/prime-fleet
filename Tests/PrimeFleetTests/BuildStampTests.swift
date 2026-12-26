import AppKit
import FleetCore
import Foundation
import SwiftUI
import Testing
import Vision
@testable import PrimeFleet

@Suite struct BuildStampTests {
    private let sha1 = "0123456789abcdef0123456789abcdef01234567"
    private let sha256 = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
    private let builtAt = Date(timeIntervalSince1970: 1_704_164_645)
    private let timestamp = "2024-01-02T03:04:05Z"

    @Test(arguments: [false, true])
    func gitStampFromBinaryPlist(isDirty: Bool) throws {
        let info = try roundTrip([
            "PrimeFleetBuildCommit": sha1,
            "PrimeFleetBuildDirty": isDirty,
            "PrimeFleetBuildDate": builtAt,
        ])
        let stamp = try #require(BuildStamp(info: info))
        let suffix = isDirty ? " (dirty)" : ""
        let threeDaysLater = builtAt.addingTimeInterval(3 * 86_400)
        #expect(stamp.builtAt == builtAt)
        #expect(stamp.showsAge)
        #expect(BuildStamp.label(for: stamp, now: threeDaysLater) == "0123456 - 3d\(suffix)")
        #expect(BuildStamp.label(for: stamp, now: builtAt.addingTimeInterval(120)) == "0123456 - 2m\(suffix)")
        #expect(BuildStamp.label(for: stamp, now: builtAt.addingTimeInterval(59)) == "0123456 - now\(suffix)")
        #expect(BuildStamp.label(for: stamp, now: builtAt.addingTimeInterval(-60)) == "0123456 - now\(suffix)")
        let worktree = isDirty ? "dirty" : "clean"
        #expect(BuildStamp.help(for: stamp) == "Commit: \(sha1)\nBuilt: \(timestamp)\nWorktree: \(worktree)")
    }

    @Test func fullSHA256IsPreservedInHelp() throws {
        let stamp = try #require(BuildStamp(info: ["PrimeFleetBuildCommit": sha256, "PrimeFleetBuildDirty": false]))
        #expect(BuildStamp.label(for: stamp, now: builtAt) == "abcdef0")
        #expect(BuildStamp.help(for: stamp) == "Commit: \(sha256)\nBuilt: unavailable\nWorktree: clean")
    }

    @Test func malformedProvenanceDoesNotClaimClean() throws {
        let invalid: [[String: Any]] = [
            [:],
            ["PrimeFleetBuildDirty": false],
            ["PrimeFleetBuildCommit": sha1],
            ["PrimeFleetBuildCommit": "0123456", "PrimeFleetBuildDirty": false],
            ["PrimeFleetBuildCommit": String(repeating: "g", count: 40), "PrimeFleetBuildDirty": false],
            ["PrimeFleetBuildCommit": sha1.uppercased(), "PrimeFleetBuildDirty": false],
            ["PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": "false"],
            ["PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": 0],
            ["PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": 1],
            ["PrimeFleetBuildCommit": "local build", "PrimeFleetBuildDirty": false],
        ]
        for fields in invalid {
            let stamp = BuildStamp(info: try roundTrip(fields))
            #expect(stamp == nil)
            #expect(BuildStamp.label(for: stamp, now: builtAt) == "dev")
            #expect(BuildStamp.help(for: stamp) == "Build stamp unavailable")
        }
    }

    @Test func localStampHasNeitherAgeNorDirtyClaim() throws {
        let info = try roundTrip(["PrimeFleetBuildCommit": "local build", "PrimeFleetBuildDate": builtAt])
        let stamp = try #require(BuildStamp(info: info))
        #expect(stamp.builtAt == builtAt)
        #expect(!stamp.showsAge)
        #expect(BuildStamp.label(for: stamp, now: builtAt.addingTimeInterval(1_000)) == "local build")
        #expect(BuildStamp.help(for: stamp) == "Commit: unavailable (local build)\nBuilt: \(timestamp)")
    }

    @Test func unsupportedBuildDateDoesNotHideProvenance() throws {
        let invalidDates: [Any?] = [nil, timestamp, Date(timeIntervalSinceReferenceDate: -1e20),
                                    Date(timeIntervalSince1970: 253_402_300_800)]
        for date in invalidDates {
            for isDirty in [false, true] {
                var fields: [String: Any] = ["PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": isDirty]
                fields["PrimeFleetBuildDate"] = date
                let stamp = try #require(BuildStamp(info: try roundTrip(fields)))
                #expect(stamp.builtAt == nil)
                #expect(!stamp.showsAge)
                #expect(BuildStamp.label(for: stamp, now: builtAt) == (isDirty ? "0123456 (dirty)" : "0123456"))
                let worktree = isDirty ? "dirty" : "clean"
                #expect(BuildStamp.help(for: stamp) == "Commit: \(sha1)\nBuilt: unavailable\nWorktree: \(worktree)")
            }
        }
    }

    @Test func unsupportedClockDeltaOmitsOnlyAge() throws {
        let stamp = try #require(BuildStamp(info: [
            "PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": true, "PrimeFleetBuildDate": builtAt,
        ]))
        for seconds in [Double(Int.max), 1e20, .infinity, .nan] {
            let clock = builtAt.addingTimeInterval(seconds)
            #expect(BuildStamp.label(for: stamp, now: clock) == "0123456 (dirty)")
        }
        #expect(BuildStamp.help(for: stamp) == "Commit: \(sha1)\nBuilt: \(timestamp)\nWorktree: dirty")
    }

    @MainActor
    @Test func captionRemainsVisibleWithExpandedRecoveryAtMinimumHeight() async throws {
        for count in [15, 16] {
            try await checkExpandedRecovery(count: count)
        }
    }

    @MainActor
    private func checkExpandedRecovery(count: Int) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fleet = root.appendingPathComponent("fleet/fleet.json")
        try files.createDirectory(at: fleet.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let bots = (0..<count).map { ["name": "bot-fake-\($0)", "sessionId": "fake-\($0)", "status": "retired"] }
        try JSONSerialization.data(withJSONObject: ["version": 1, "bots": bots]).write(to: fleet)
        let demo = try DemoEnvironment(agentDirectory: root, stateURL: root.appendingPathComponent("state.json"),
                                       sessions: [], enablePeriodicDemoEvents: false)
        let vm = demo.makeViewModel()
        defer { vm.stopBlocking(); demo.stop() }
        _ = await vm.refreshNow()
        try #require(vm.retiredBots.count == count)

        let stamp = try #require(BuildStamp(info: ["PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": true]))
        let size = CGSize(width: 740, height: 480)
        let content = MainWindowView(
            viewModel: vm, newSessionFlow: NewSessionFlow(), quickSearchFlow: QuickSearchFlow(),
            rebirthDialog: RebirthDialog(), commandKeyMonitor: CommandKeyMonitor(), voiceClipPlayer: VoiceClipPlayer()
        )
        .environment(\.buildStamp, stamp)
        .environment(\.colorScheme, .light)
        .transaction { $0.animation = nil; $0.disablesAnimations = true }
        .frame(width: size.width, height: size.height)

        _ = NSApplication.shared
        let panel = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        let host = NSHostingView(rootView: content)
        panel.contentView = host
        panel.setContentSize(size)
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        #expect(host.bounds.size == size)

        let collapsed = try render(host)
        let before = try labels(in: collapsed)
        let header = try #require(before.first { $0.text.contains("Retired (\(count))") })
        #expect(!before.contains { $0.text == "Reinstate" })
        let location = host.convert(CGPoint(x: header.frame.midX * size.width,
                                            y: (host.isFlipped ? 1 - header.frame.midY : header.frame.midY) * size.height),
                                    to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
            panel.sendEvent(click)
        }

        let expanded = try render(host)
        let after = try labels(in: expanded)
        #expect(after.contains { $0.text == "Reinstate" }, "Fixture did not expand at \(count) rows")
        // Compare against the collapsed caption's rendered ink, not just the presence of a view in the tree.
        let collapsedInk = captionInk(in: collapsed)
        try #require(collapsedInk > 100)
        #expect(captionInk(in: expanded) >= collapsedInk * 9 / 10, "Caption is clipped at \(count) rows")
    }

    @MainActor
    private func render(_ host: NSView) throws -> NSBitmapImageRep {
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return bitmap
    }

    private func labels(in bitmap: NSBitmapImageRep) throws -> [(text: String, frame: CGRect)] {
        let request = VNRecognizeTextRequest()
        try VNImageRequestHandler(cgImage: try #require(bitmap.cgImage)).perform([request])
        return (request.results ?? []).compactMap { result in
            result.topCandidates(1).first.map { ($0.string, result.boundingBox) }
        }
    }

    private func captionInk(in bitmap: NSBitmapImageRep) -> Int {
        // Sample the leading caption region at either 1× or 2× backing scale.
        let scale = bitmap.pixelsHigh / 480
        var pixels = 0
        for y in (bitmap.pixelsHigh - 22 * scale)..<(bitmap.pixelsHigh - 4 * scale) {
            for x in (8 * scale)..<(142 * scale) {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                    max(color.redComponent, color.greenComponent, color.blueComponent) < 0.5
                {
                    pixels += 1
                }
            }
        }
        return pixels
    }

    private func roundTrip(_ fields: [String: Any]) throws -> [String: Any] {
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try #require(plist as? [String: Any])
    }
}
