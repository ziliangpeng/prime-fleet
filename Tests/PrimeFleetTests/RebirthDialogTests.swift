import AppKit
import FleetCore
import Foundation
import Observation
@testable import PrimeFleet
import SwiftUI
import Testing

@MainActor
@Suite(.serialized) struct RebirthDialogTests {
    enum Invalidation: CaseIterable, Sendable { case sessionInfoChange, reconnect }

    @Test(.timeLimit(.minutes(1)), arguments: Invalidation.allCases)
    func dismissesWhenTheStagedTokenIsInvalidatedWithoutChangingTheSelectedRow(_ invalidation: Invalidation) async throws {
        let fixture = try await Self.makeDialogFixture()
        defer { fixture.close() }
        let (demo, viewModel) = (fixture.demo, fixture.viewModel)
        let before = try #require(viewModel.selectedEntry)
        let dialog = RebirthDialog()
        dialog.present(for: viewModel)
        try #require(dialog.isPresented && dialog.isCurrent(on: viewModel))
        dialog.sheetDidAppear(try #require(dialog.confirmation), on: viewModel)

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
        #expect(viewModel.selectedRebirthNotice == .cancelled)
        #expect(dialog.blocksMainWindow) // Remains guarded through native dismissal.
        dialog.confirm(on: viewModel)
        dialog.dismiss(on: viewModel)
        #expect(!dialog.blocksMainWindow)
        #expect(demo.server.recordedSends().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func busyConfirmationClosesWithoutSendingAndReportsWhy() async throws {
        let fixture = try await Self.makeDialogFixture()
        defer { fixture.close() }
        let (demo, viewModel) = (fixture.demo, fixture.viewModel)
        let dialog = RebirthDialog()
        dialog.present(for: viewModel)
        try #require(dialog.isPresented && dialog.isCurrent(on: viewModel))
        demo.server.pushEvent(activeSessionId: "fake-session-delta", event: .object(["type": .string("agent_start")]))
        try await observeUntil { viewModel.conversation.isWorking }
        try #require(dialog.isCurrent(on: viewModel)) // Starting work does not change the session identity.
        dialog.confirm(on: viewModel)
        #expect(!dialog.isPresented)
        dialog.dismiss(on: viewModel)
        #expect(viewModel.selectedRebirthNotice == .notSent(.sessionNotIdle))
        #expect(viewModel.selectedRebirthItem == nil)
        #expect(demo.server.recordedSends().isEmpty)
    }

    enum PresentationInvalidation: CaseIterable, Sendable {
        case sameTurn, nextMainQueueTurn
    }

    @Test(.timeLimit(.minutes(1)), arguments: PresentationInvalidation.allCases)
    func sheetAppearanceDismissesTokenInvalidatedDuringPresentation(_ timing: PresentationInvalidation) async throws {
        let fixture = try await Self.makeDialogFixture()
        defer { fixture.close() }
        let viewModel = fixture.viewModel
        let dialog = RebirthDialog()
        _ = NSApplication.shared
        let parent = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.orderOut(nil)
        }
        parent.contentView = NSHostingView(rootView: Color.clear.rebirthSheet(dialog: dialog, viewModel: viewModel))
        parent.alphaValue = 0
        parent.orderFront(nil)

        #expect(!dialog.isCurrent(on: viewModel))
        dialog.present(for: viewModel)
        try #require(dialog.isPresented && dialog.isCurrent(on: viewModel))
        switch timing {
        case .sameTurn:
            // No validity transition is visible to the host in this case.
            viewModel.retryAttach()
            try #require(dialog.isPresented && !dialog.isCurrent(on: viewModel))
        case .nextMainQueueTurn:
            // The host may observe the validity transition before AppKit attaches the sheet.
            DispatchQueue.main.async { viewModel.retryAttach() }
        }
        try await observeUntil { !dialog.blocksMainWindow }
        #expect(!dialog.isPresented)
        #expect(viewModel.selectedRebirthNotice == .cancelled)
        #expect(fixture.demo.server.recordedSends().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func invalidationBeforeSheetReadinessWaitsForAppearance() async throws {
        let fixture = try await Self.makeDialogFixture()
        defer { fixture.close() }
        let viewModel = fixture.viewModel
        let dialog = RebirthDialog()
        dialog.present(for: viewModel)
        let confirmation = try #require(dialog.confirmation)
        viewModel.retryAttach()
        dialog.dismissIfInvalidated(on: viewModel)
        #expect(dialog.isPresented)
        #expect(viewModel.selectedRebirthNotice == nil)

        dialog.sheetDidAppear(confirmation, on: viewModel)
        #expect(!dialog.isPresented)
        #expect(dialog.blocksMainWindow)
        #expect(viewModel.selectedRebirthNotice == .cancelled)
        dialog.dismiss(on: viewModel)
        #expect(!dialog.blocksMainWindow)
        #expect(fixture.demo.server.recordedSends().isEmpty)
    }

    private func observeUntil(_ predicate: @MainActor () -> Bool) async throws {
        while true {
            try Task.checkCancellation()
            let changes = AsyncStream<Void>.makeStream()
            defer { changes.continuation.finish() }
            if withObservationTracking(predicate, onChange: { changes.continuation.yield(()) }) { return }
            var events = changes.stream.makeAsyncIterator()
            guard await events.next() != nil else { throw CancellationError() }
        }
    }

    enum CancelKey: CaseIterable, Sendable {
        case `return`, escape

        var characters: String { self == .return ? "\r" : "\u{1b}" }
        var keyCode: UInt16 { self == .return ? 36 : 53 }
    }

    @Test(.timeLimit(.minutes(1)), arguments: CancelKey.allCases)
    func sheetKeysCancelWithoutSending(_ key: CancelKey) async throws {
        let fixture = try await Self.makeDialogFixture()
        defer { fixture.close() }
        let viewModel = fixture.viewModel
        let dialog = RebirthDialog()
        dialog.present(for: viewModel)
        let confirmation = try #require(dialog.confirmation)
        try #require(dialog.isPresented && dialog.isCurrent(on: viewModel))

        _ = NSApplication.shared
        let parent = NSWindow(contentRect: .init(x: -10_000, y: -10_000, width: 500, height: 240),
                              styleMask: [.titled], backing: .buffered, defer: true)
        defer {
            if let sheet = parent.attachedSheet { parent.endSheet(sheet) }
            parent.orderOut(nil)
        }
        var cancels = 0
        var confirms = 0
        let appeared = AsyncStream<Void>.makeStream()
        let dismissed = AsyncStream<Void>.makeStream()
        defer { appeared.continuation.finish(); dismissed.continuation.finish() }
        let host = NSHostingView(rootView: Color.clear.sheet(
            isPresented: Binding(get: { dialog.isPresented }, set: { dialog.isPresented = $0 }),
            onDismiss: {
                dialog.dismiss(on: viewModel)
                dismissed.continuation.yield(())
            }
        ) {
            RebirthConfirmationSheet(name: confirmation.name, onCancel: {
                cancels += 1
                dialog.isPresented = false
            }, onConfirm: {
                confirms += 1
                dialog.confirm(on: viewModel)
            })
            .onAppear { appeared.continuation.yield(()) }
        })
        parent.contentView = host
        parent.alphaValue = 0
        parent.orderFront(nil)
        var appearances = appeared.stream.makeAsyncIterator()
        _ = await appearances.next()
        let sheet = try #require(parent.attachedSheet)
        let content = try #require(sheet.contentView)
        content.layoutSubtreeIfNeeded()

        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: sheet.windowNumber, context: nil,
            characters: key.characters, charactersIgnoringModifiers: key.characters, isARepeat: false,
            keyCode: key.keyCode))
        if key == .return {
            #expect(content.performKeyEquivalent(with: event))
            #expect(cancels == 1)
        } else {
            sheet.sendEvent(event)
        }
        #expect(confirms == 0)
        if !dialog.isPresented {
            var dismissals = dismissed.stream.makeAsyncIterator()
            _ = await dismissals.next()
        }
        #expect(!dialog.isPresented)
        #expect(!viewModel.isStagingRebirth(confirmation))
        #expect(viewModel.selectedRebirthNotice == nil)
        #expect(fixture.demo.server.recordedSends().isEmpty)
    }

    struct DialogFixture {
        let root: URL
        let demo: DemoEnvironment
        let viewModel: FleetViewModel

        @MainActor func close() {
            viewModel.stop()
            demo.stop()
            try? FileManager.default.removeItem(at: root)
        }
    }

    static func makeDialogFixture() async throws -> DialogFixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pf-rebirth-dialog-\(UUID())")
        let demo = try DemoEnvironment(agentDirectory: root, stateURL: root.appendingPathComponent("state.json"),
                                       enablePeriodicDemoEvents: false, includeRebirthFixture: true)
        let viewModel = demo.makeViewModel()
        let fixture = DialogFixture(root: root, demo: demo, viewModel: viewModel)
        _ = await viewModel.refreshNow()
        viewModel.select("bot-delta")
        while viewModel.connectionState == .attaching {
            let changes = AsyncStream<Void>.makeStream()
            defer { changes.continuation.finish() }
            withObservationTracking {
                _ = viewModel.connectionState
            } onChange: {
                changes.continuation.yield(())
            }
            var events = changes.stream.makeAsyncIterator()
            _ = await events.next()
        }
        do {
            try #require(viewModel.connectionState == .attached)
            return fixture
        } catch {
            fixture.close()
            throw error
        }
    }
}
