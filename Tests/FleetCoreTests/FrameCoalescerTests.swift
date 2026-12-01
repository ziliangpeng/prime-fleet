import Foundation
import Testing
@testable import FleetCore

// Issue #71: daemon frames hop to the main actor in batches, not one Task
// per frame.

/// Lock-guarded recorder of delivered frames (written from the main actor,
/// read while waiting).
private final class FrameRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Int] = []

    func append(_ ids: [Int]) {
        lock.withLock { frames.append(contentsOf: ids) }
    }

    var delivered: [Int] {
        lock.withLock { frames }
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

private func streamingUpdateFrame(_ n: Int, sessionId: String = "fake-s") -> DaemonEventFrame {
    DaemonEventFrame(
        type: "session_event",
        value: .object([
            "type": .string("session_event"),
            "activeSessionId": .string(sessionId),
            "event": .object([
                "type": .string("message_update"),
                "message": .object([
                    "role": .string("assistant"),
                    "content": .array([.object(["type": .string("text"), "text": .string("delta \(n)")])]),
                ]),
            ]),
            "meta": .object([
                "sequence": .int(Int64(n)),
                "cursor": .object(["generation": .string("g1"), "sequence": .int(Int64(n))]),
            ]),
        ])
    )
}

private func waitUntilDelivered(
    _ recorder: FrameRecorder,
    coalescer: DaemonFrameCoalescer,
    count: Int,
    timeout: TimeInterval = 10
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while recorder.delivered.count < count, Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return recorder.delivered.count >= count
}

@Test @MainActor func coalescerDeliversBurstInFewFlushesInOrder() async throws {
    let recorder = FrameRecorder()
    let coalescer = DaemonFrameCoalescer { frame in
        recorder.append([frame.value["n"]?.intValue.map(Int.init) ?? -1])
    }

    // A streaming burst: many frames queued back-to-back from a background
    // thread, faster than the main actor can drain them.
    let total = 500
    let enqueueTask = Task.detached(priority: .userInitiated) {
        for n in 0..<total {
            coalescer.enqueue(numberedFrame(n))
        }
    }
    _ = await enqueueTask.value

    let allDelivered = await waitUntilDelivered(recorder, coalescer: coalescer, count: total)
    #expect(allDelivered)
    #expect(recorder.delivered == Array(0..<total), "frame order must be preserved")
    // Batching actually happened: not one flush round per frame. (One round
    // per main-actor turn is the design; anything far below `total` passes,
    // so slow and fast CI machines both hold.)
    #expect(coalescer.flushRounds >= 1)
    #expect(coalescer.flushRounds <= total / 10)
    #expect(coalescer.framesDelivered == total)
}

@Test @MainActor func coalescerDeliversSingleFrameImmediately() async throws {
    let recorder = FrameRecorder()
    let coalescer = DaemonFrameCoalescer { frame in
        recorder.append([frame.value["n"]?.intValue.map(Int.init) ?? -1])
    }
    coalescer.enqueue(numberedFrame(7))

    let allDelivered = await waitUntilDelivered(recorder, coalescer: coalescer, count: 1, timeout: 5)
    #expect(allDelivered)
    #expect(recorder.delivered == [7])
    #expect(coalescer.flushRounds == 1)
}

@Test @MainActor func collapsibleRunCollapsesToNewestFrame() async throws {
    let recorder = FrameRecorder()
    var deliveredTexts: [String] = []
    let coalescer = DaemonFrameCoalescer(
        deliver: { frame in
            let id = frame.value["n"]?.intValue.map(Int.init)
                ?? frame.value["meta"]?["sequence"]?.intValue.map(Int.init)
                ?? -1
            recorder.append([id])
            deliveredTexts.append(
                frame.value["event"]?["message"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
            )
        },
        collapsible: FleetViewModel.isCollapsibleStreamingUpdate
    )

    // 100 streaming deltas for one session, then a different frame, then
    // more deltas for another session (not collapsible with the first run).
    let enqueueTask = Task.detached(priority: .userInitiated) {
        for n in 1...100 {
            coalescer.enqueue(streamingUpdateFrame(n))
        }
        coalescer.enqueue(numberedFrame(999))
        for n in 101...110 {
            coalescer.enqueue(streamingUpdateFrame(n, sessionId: "fake-other"))
        }
    }
    _ = await enqueueTask.value

    // 100 deltas collapse to 1 (the newest), plus the unrelated frame, plus
    // 10 deltas of the other session (its own run, collapsed to its newest).
    // Collapsing is best effort: a flush can run while the enqueue loop is
    // still going (slow CI runners), splitting a run. Order, the newest frame
    // of each run, and the unrelated frame must always hold.
    let deadline = Date().addingTimeInterval(10)
    while recorder.delivered.last != 110, Date() < deadline {
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    let delivered = recorder.delivered
    #expect(delivered.last == 110)
    #expect(delivered == delivered.sorted { ($0 == 999 ? 100.5 : Double($0)) < ($1 == 999 ? 100.5 : Double($1)) })
    #expect(delivered.filter { $0 <= 100 }.last == 100)
    #expect(delivered.contains(999))
    #expect(deliveredTexts.contains("delta 100"))
    #expect(deliveredTexts.contains("delta 110"))
    #expect(!deliveredTexts.contains("delta 1"))
    #expect(!deliveredTexts.contains("delta 99"))
}
