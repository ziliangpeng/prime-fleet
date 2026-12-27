import Foundation
import Testing
@testable import FleetCore

@Suite struct EventGateRevocationTests {
    private static let liveID = "fake-1"

    enum Ingress: CaseIterable {
        case binding, replaced, resynced, attached, detached, closed, closing, unknownGeneration, disconnect

        var type: String {
            switch self {
            case .binding: "session_binding"
            case .replaced: "session_replaced"
            case .resynced: "session_resynced"
            case .attached: "session_attached"
            case .detached: "session_detached"
            case .closed: "session_closed"
            case .closing: "daemon_closing"
            case .unknownGeneration: "session_event"
            case .disconnect: "disconnect"
            }
        }

        func enter(_ gate: EventGate) {
            switch self {
            case .disconnect:
                gate.receiveDisconnect()
            case .binding:
                gate.receiveEvent(.init(type: type, value: .object([
                    "previousActiveSessionId": .string(liveID), "activeSessionId": .string("fake-2"),
                ])))
            case .unknownGeneration:
                gate.receiveEvent(EventGateRevocationTests.frame(type, liveID, "new-worker"))
            default:
                gate.receiveEvent(EventGateRevocationTests.frame(type, liveID))
            }
        }
    }

    enum DeliveryState: CaseIterable {
        case holding, draining, live
    }

    private static func frame(_ type: String, _ liveID: String? = nil, _ generation: String? = nil) -> DaemonEventFrame {
        var value: [String: JSONValue] = [:]
        if let liveID { value["activeSessionId"] = .string(liveID) }
        if let generation { value["meta"] = .object(["cursor": .object(["generation": .string(generation)])]) }
        return .init(type: type, value: .object(value))
    }

    @Test(.timeLimit(.minutes(1)), arguments: DeliveryState.allCases, Ingress.allCases)
    @MainActor func revokesOnIngress(state: DeliveryState, entry: Ingress) async {
        let entered = TestSignal()
        let release = DispatchSemaphore(value: 0)
        let blockLive = state == .live
        let block: @Sendable () -> Void = {
            entered.signal()
            release.wait()
        }
        let gate = EventGate(activeSessionId: Self.liveID, onEvent: { frame in
            if frame.type == "test_block_drain" || blockLive { block() }
        }, onDisconnect: {
            if blockLive { block() }
        })
        gate.setEventGenerations(current: "current", prior: ["older"])
        let finished = TestSignal()
        switch state {
        case .holding: break
        case .draining:
            gate.receiveEvent(Self.frame("test_block_drain"))
            Thread.detachNewThread { gate.start(); finished.signal() }
            await entered.wait()
        case .live:
            gate.start()
        }
        #expect(gate.handoffIfNotRevoked { true })
        if blockLive {
            // In live delivery the revocation has to be visible even while
            // the decoded frame's callback is still in progress.
            Thread.detachNewThread { entry.enter(gate); finished.signal() }
            await entered.wait()
        } else {
            entry.enter(gate)
        }
        #expect(!gate.handoffIfNotRevoked {
            Issue.record("revoked handoff invoked submission")
            return true
        })
        release.signal()
        if state != .holding { await finished.wait() }
        gate.start()
        if !blockLive { gate.receiveEvent(Self.frame("session_event", Self.liveID, "current")) }
        #expect(!gate.handoffIfNotRevoked { true })
    }

    @Test(arguments: ["session_replaced", "session_resynced", "session_attached", "session_detached", "session_closed"])
    @MainActor func idlessNoticeRevokesButNoticeForAnotherSessionDoesNot(type: String) {
        let gate = EventGate(activeSessionId: Self.liveID, onEvent: { _ in }, onDisconnect: {})
        gate.setEventGenerations(current: "current", prior: [])
        gate.start()
        gate.receiveEvent(Self.frame(type, "fake-2"))
        #expect(gate.handoffIfNotRevoked { true })
        gate.receiveEvent(Self.frame(type))
        #expect(!gate.handoffIfNotRevoked { true })
    }

    @Test(arguments: ["current", "older", "unknown"])
    @MainActor func heldGenerationsAreClassifiedOnce(generation: String) {
        let gate = EventGate(activeSessionId: Self.liveID, onEvent: { _ in }, onDisconnect: {})
        gate.receiveEvent(Self.frame("session_event", Self.liveID, generation))
        #expect(!gate.handoffIfNotRevoked { true })  // no snapshot yet
        gate.setEventGenerations(current: "current", prior: ["older"])
        #expect(gate.handoffIfNotRevoked { true } == (generation != "unknown"))
        // A second hand-over may neither revoke a valid attachment nor undo
        // a mark by retrospectively making the unknown generation current.
        gate.setEventGenerations(current: "replacement", prior: ["unknown"])
        gate.start()
        #expect(gate.handoffIfNotRevoked { true } == (generation != "unknown"))
    }

    @Test @MainActor func unrelatedAndOrdinaryFramesDoNotRevoke() {
        let gate = EventGate(activeSessionId: Self.liveID, onEvent: { _ in }, onDisconnect: {})
        gate.setEventGenerations(current: "current", prior: ["evicted", "older", "old", "latest"])
        gate.receiveEvent(Self.frame("session_binding", Self.liveID))  // no previous id
        gate.receiveEvent(Self.frame("session_event", "fake-2", "unknown"))
        gate.receiveEvent(Self.frame("session_event", nil, "unknown"))
        gate.receiveEvent(Self.frame("session_event", Self.liveID))  // legacy frame
        for generation in ["current", "older", "old", "latest"] {
            gate.receiveEvent(Self.frame("session_event", Self.liveID, generation))
        }
        #expect(gate.handoffIfNotRevoked { true })
        gate.receiveEvent(Self.frame("session_event", Self.liveID, "evicted"))
        #expect(!gate.handoffIfNotRevoked { true })
    }

    @Test @MainActor func cancelledGateRefusesHandoff() {
        let gate = EventGate(activeSessionId: Self.liveID, onEvent: { _ in }, onDisconnect: {})
        gate.setEventGenerations(current: "current", prior: [])
        #expect(gate.handoffIfNotRevoked { true })
        gate.cancel()
        #expect(!gate.handoffIfNotRevoked { true })
    }

    private struct FakeHandle: AttachedSessionHandle {
        func startDeliveringEvents() {}
        func detach() async {}
    }

    @Test @MainActor func fakeHandleWithoutHandoffSupportRefuses() {
        let handle: any AttachedSessionHandle = FakeHandle()
        #expect(!handle.handoffIfNotRevoked {
            Issue.record("default invoked submission")
            return true
        })
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["earlier", "unknown"])
    @MainActor func attacherHandsOffGenerationBeforeReturning(heldGeneration: String) async throws {
        let server = try ScriptedSnapshotDaemon(
            linesBeforeResponse: [
                #"{"type":"session_event","activeSessionId":"fake-1","meta":{"cursor":{"generation":"\#(heldGeneration)"}}}"#,
            ],
            responseData: #"{"activeSessionId":"fake-1","snapshot":{"state":{},"messages":[]},"lastEventCursor":{"generation":"current","sequence":1}}"#
        )
        defer { server.stop() }
        let attacher: any SessionAttacher = DaemonSessionAttacher(socketPath: server.socketPath)
        let result = try await attacher.attach(activeSessionId: Self.liveID, resumeCursor: nil, trace: nil,
                                               durableSessionId: nil, priorEventGenerations: ["earlier"],
                                               onEvent: { _ in }, onDisconnect: {})
        #expect(result.snapshot.lastEventGeneration == "current")
        #expect(result.handle.handoffIfNotRevoked { true } == (heldGeneration == "earlier"))
        result.handle.startDeliveringEvents()
        #expect(result.handle.handoffIfNotRevoked { true } == (heldGeneration == "earlier"))
        await result.handle.detach()
    }
}
