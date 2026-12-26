import AppKit
import Foundation
import SwiftUI
import Testing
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
    @Test(arguments: [15, 16])
    func captionRemainsVisibleWithExpandedRecoveryAtMinimumHeight(count: Int) throws {
        let collapsed = try measureCaption(count: count, isExpanded: false)
        let expanded = try measureCaption(count: count, isExpanded: true)
        #expect(collapsed.height > 0)
        #expect(expanded.minY >= 0 && expanded.maxY <= 480, "Caption falls outside the fitted sidebar")
        #expect(abs(expanded.height - collapsed.height) < 1, "Expanded recovery compresses the caption")
        #expect(abs(expanded.midY - collapsed.midY) < 1, "Expanded recovery displaces the caption")
    }

    @MainActor
    private func measureCaption(count: Int, isExpanded: Bool) throws -> CGRect {
        let stamp = try #require(BuildStamp(info: ["PrimeFleetBuildCommit": sha1, "PrimeFleetBuildDirty": true]))
        let size = CGSize(width: QuietInstrumentRootView.sidebarWidth, height: 480)
        let host = NSHostingView(rootView: QuietSidebarColumn {
            Text("Fixture switcher").frame(height: 54)
            Text("No active bots").frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            QuietSidebarRecovery(isExpanded: isExpanded) {
                Text("Retired (\(count))").frame(height: 24)
            } rows: {
                VStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { index in
                        Text("bot-fake-\(index)").frame(height: 24)
                    }
                }
                .padding(.vertical, 2)
            }
        } caption: {
            QuietSidebarBuildFooter(stamp: stamp)
                .background { CaptionFrameProbe() }
        }
        .frame(width: size.width, height: size.height))
        host.frame.size = size
        host.layoutSubtreeIfNeeded()
        let probe = try #require(captionProbe(in: host))
        return host.convert(probe.bounds, from: probe)
    }

    @MainActor
    private func captionProbe(in view: NSView) -> NSView? {
        if view.identifier?.rawValue == "BuildStampCaptionFrame" { return view }
        return view.subviews.lazy.compactMap { captionProbe(in: $0) }.first
    }

    private func roundTrip(_ fields: [String: Any]) throws -> [String: Any] {
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try #require(plist as? [String: Any])
    }
}

private struct CaptionFrameProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.identifier = NSUserInterfaceItemIdentifier("BuildStampCaptionFrame")
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
