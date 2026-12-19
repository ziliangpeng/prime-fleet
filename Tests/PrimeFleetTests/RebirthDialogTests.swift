import FleetCore
import Foundation
import Observation
@testable import PrimeFleet
import Testing

@MainActor
@Suite struct RebirthDialogTests {
    enum Invalidation: CaseIterable, Sendable { case sessionInfoChange, reconnect }

    @Test(.timeLimit(.minutes(1)), arguments: Invalidation.allCases)
    func dismissesWhenTheStagedTokenIsInvalidatedWithoutChangingTheSelectedRow(_ invalidation: Invalidation) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pf-rebirth-dialog-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let demo = try DemoEnvironment(agentDirectory: root, stateURL: root.appendingPathComponent("state.json"),
                                       enablePeriodicDemoEvents: false, includeRebirthFixture: true)
        let viewModel = demo.makeViewModel()
        defer { viewModel.stop(); demo.stop() }
        _ = await viewModel.refreshNow()
        viewModel.select("bot-delta")
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while viewModel.connectionState != .attached && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(viewModel.connectionState == .attached)
        let before = try #require(viewModel.selectedEntry)
        let dialog = RebirthDialog()
        dialog.present(for: viewModel)
        try #require(dialog.isPresented && dialog.isCurrent(on: viewModel))

        // Observe the same property as the window shell. This verifies the
        // model invalidation reaches the sheet binding, not just Confirm.
        let observed = AsyncStream<Void>.makeStream()
        defer { observed.continuation.finish() }
        withObservationTracking {
            _ = dialog.isCurrent(on: viewModel)
        } onChange: {
            observed.continuation.yield(())
        }
        switch invalidation {
        case .sessionInfoChange:
            demo.server.pushEvent(activeSessionId: "fake-session-delta", event: .object([
                "type": .string("session_info_changed"),
            ]))
        case .reconnect:
            viewModel.retryAttach()
        }
        var events = observed.stream.makeAsyncIterator()
        _ = await events.next()
        #expect(!dialog.isCurrent(on: viewModel))
        #expect(viewModel.selectedEntry?.listID == before.listID)
        #expect(viewModel.selectedEntry?.sessionId == before.sessionId)
        #expect(viewModel.selectedEntry?.activeSessionId == before.activeSessionId)
        dialog.dismissIfInvalidated(on: viewModel)
        #expect(!dialog.isPresented)
        #expect(dialog.blocksMainWindow) // Remains guarded through native dismissal.
        dialog.confirm(on: viewModel)
        dialog.dismiss(on: viewModel)
        #expect(!dialog.blocksMainWindow)
        #expect(demo.server.recordedSends().isEmpty)
    }
}
