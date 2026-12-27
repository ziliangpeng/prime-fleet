import Foundation
import Testing
@testable import FleetCore

// Issue #331 WP1: the attach event gate orders held frames, the drain and
// live delivery. Direct unit tests plus one end-to-end pass through
// `DaemonSessionAttacher` over a fake Unix socket. No sleeps create order:
// blocking happens inside callbacks under the test's control.

/// Lock-guarded recorder of delivered entries (callbacks run on arbitrary
/// threads; the tests read them while waiting).
private final class DeliveryRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []

    func append(_ entry: String) {
        lock.withLock { log.append(entry) }
    }

    var entries: [String] {
        lock.withLock { log }
    }
}

private func numberedFrame(_ n: Int) -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "n": .int(Int64(n)),
        ])
    )
}

private func frameNumber(_ frame: DaemonEventFrame) -> Int {
    frame.value["n"]?.intValue.map(Int.init) ?? -1
}

/// Blocks the calling synchronous context until the semaphore fires. The
/// drain and reader threads keep running, so this sequences their callbacks
/// without sleeps.
///
/// The bound is a hang guard only, sized for the nightly slow CI runners
/// where an individual test's thread scheduling alone can cost 10 s+ of
/// wall time: the wait itself is event-driven (a delivered frame signals
/// the semaphore), so a healthy run returns in milliseconds. A real hang
/// still fails — first here, or at the suite's per-test time limit.
private func blockOn(_ semaphore: DispatchSemaphore, timeout: TimeInterval = 45) -> Bool {
    semaphore.wait(timeout: .now() + timeout) == .success
}

/// Holder for a gate under construction, so the gate's own callback can
/// re-enter it.
private final class GateBox: @unchecked Sendable {
    var gate: EventGate?
}

@Test func gateHoldsFramesUntilStartThenDeliversInArrivalOrder() {
    let recorder = DeliveryRecorder()
    let gate = EventGate(
        onEvent: { recorder.append("e\(frameNumber($0))") },
        onDisconnect: { recorder.append("d") }
    )

    gate.receiveEvent(numberedFrame(1))
    gate.receiveEvent(numberedFrame(2))
    // A disconnect queues behind the frames sent before it, and a frame sent
    // after the disconnect stays behind it.
    gate.receiveDisconnect()
    gate.receiveEvent(numberedFrame(3))
    #expect(recorder.entries.isEmpty)

    gate.start()
    #expect(recorder.entries == ["e1", "e2", "d", "e3"])
}

@Test(.timeLimit(.minutes(1))) func gateDeliversFrameArrivingDuringDrainAfterAllEarlierFrames() async {
    let recorder = DeliveryRecorder()
    let drainEntered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let gate = EventGate(
        onEvent: { frame in
            let n = frameNumber(frame)
            recorder.append("e\(n)")
            if n == 1 {
                // Block inside the callback: the drain is now in progress.
                drainEntered.signal()
                release.wait()
            }
        },
        onDisconnect: { recorder.append("d") }
    )

    gate.receiveEvent(numberedFrame(1))
    gate.receiveEvent(numberedFrame(2))
    let drain = Task.detached { gate.start() }
    #expect(blockOn(drainEntered))
    // Arrives while frame 1 is still being delivered: it must wait behind 1
    // and 2 and be delivered exactly once.
    gate.receiveEvent(numberedFrame(3))
    release.signal()
    _ = await drain.value

    #expect(recorder.entries == ["e1", "e2", "e3"])
}

@Test func gateCancelDropsBufferedFramesAndStopsAllCallbacks() {
    let recorder = DeliveryRecorder()
    let gate = EventGate(
        onEvent: { recorder.append("e\(frameNumber($0))") },
        onDisconnect: { recorder.append("d") }
    )

    gate.receiveEvent(numberedFrame(1))
    gate.cancel()
    gate.receiveEvent(numberedFrame(2))
    gate.receiveDisconnect()
    gate.start()
    #expect(recorder.entries.isEmpty)
}

@Test func gateCancelAfterStartStopsLiveDelivery() {
    let recorder = DeliveryRecorder()
    let gate = EventGate(
        onEvent: { recorder.append("e\(frameNumber($0))") },
        onDisconnect: { recorder.append("d") }
    )

    gate.start()
    gate.receiveEvent(numberedFrame(1))
    gate.cancel()
    gate.receiveEvent(numberedFrame(2))
    gate.receiveDisconnect()
    #expect(recorder.entries == ["e1"])
}

@Test func gateSurvivesReentrantCallbacks() {
    // Re-entry while draining: the nested frame queues behind the batch being
    // delivered and is drained afterwards.
    do {
        let recorder = DeliveryRecorder()
        let box = GateBox()
        box.gate = EventGate(
            onEvent: { frame in
                recorder.append("e\(frameNumber(frame))")
                if frameNumber(frame) == 1 {
                    box.gate?.receiveEvent(numberedFrame(2))
                }
            },
            onDisconnect: { recorder.append("d") }
        )
        box.gate?.receiveEvent(numberedFrame(1))
        box.gate?.start()
        #expect(recorder.entries == ["e1", "e2"])
    }

    // Re-entry while live: the nested frame is delivered inside the callback.
    do {
        let recorder = DeliveryRecorder()
        let box = GateBox()
        box.gate = EventGate(
            onEvent: { frame in
                recorder.append("e\(frameNumber(frame))")
                if frameNumber(frame) == 1 {
                    box.gate?.receiveEvent(numberedFrame(2))
                }
            },
            onDisconnect: { recorder.append("d") }
        )
        box.gate?.start()
        box.gate?.receiveEvent(numberedFrame(1))
        #expect(recorder.entries == ["e1", "e2"])
    }
}

@Test(.timeLimit(.minutes(1))) func attacherHoldsThenDeliversSnapshotTailFramesInOrderOnce() async throws {
    // Frame 101 rides in the same write as the snapshot, placed before the
    // attach response line: the reader thread dispatches it before the
    // response can resume the attach call, so it is queued in the gate when
    // `attach` returns. Frame 102 arrives while 101's delivery is held.
    let snapshotLines = [
        #"{"type":"session_snapshot_begin","activeSessionId":"fake-1","snapshotId":"fake-1-g1-1","snapshot":{"state":{"status":"idle"}},"messageCount":1,"purpose":"attach"}"#,
        #"{"type":"session_snapshot_chunk","activeSessionId":"fake-1","snapshotId":"fake-1-g1-1","index":0,"messages":[{"role":"user","content":"Hello from a fake bot."}]}"#,
        #"{"type":"session_snapshot_end","activeSessionId":"fake-1","snapshotId":"fake-1-g1-1","chunkCount":1,"lastEventSequence":1,"lastEventCursor":{"generation":"g1","sequence":1}}"#,
        #"{"type":"session_event","activeSessionId":"fake-1","n":101,"event":{"type":"turn_end"},"meta":{"sequence":101,"cursor":{"generation":"g1","sequence":101}}}"#,
    ]
    let responseData = #"{"activeSessionId":"fake-1","snapshotStream":{"id":"fake-1-g1-1","messageCount":1,"targetChunkBytes":524288},"lastEventSequence":1,"lastEventCursor":{"generation":"g1","sequence":1}}"#
    let server = try ScriptedSnapshotDaemon(
        linesBeforeResponse: snapshotLines,
        responseData: responseData
    )
    defer { server.stop() }

    let recorder = DeliveryRecorder()
    let deliveryEntered = DispatchSemaphore(value: 0)
    let deliveredBoth = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let attacher = DaemonSessionAttacher(socketPath: server.socketPath)
    let result = try await attacher.attach(
        activeSessionId: "fake-1",
        resumeCursor: nil,
        onEvent: { frame in
            let n = frameNumber(frame)
            recorder.append("e\(n)")
            if recorder.entries.count == 2 {
                // Event-driven completion (#409): a wall-clock poll here
                // false-fails on the nightly slow runners.
                deliveredBoth.signal()
            }
            if n == 101 {
                deliveryEntered.signal()
                release.wait()
            }
        },
        onDisconnect: { recorder.append("d") }
    )
    #expect(result.snapshot.messages.count == 1)
    #expect(recorder.entries.isEmpty)

    let drain = Task.detached { result.handle.startDeliveringEvents() }
    #expect(blockOn(deliveryEntered))
    server.push(#"{"type":"session_event","activeSessionId":"fake-1","n":102,"event":{"type":"turn_end"},"meta":{"sequence":102,"cursor":{"generation":"g1","sequence":102}}}"#)
    release.signal()
    _ = await drain.value

    // 102 may be drained from the queue or delivered live after the drain;
    // either way the order is 101 then 102, each exactly once. The wait is
    // event-driven; blockOn's bound is the hang guard (#409).
    #expect(blockOn(deliveredBoth))
    #expect(recorder.entries == ["e101", "e102"])

    await result.handle.detach()
}
