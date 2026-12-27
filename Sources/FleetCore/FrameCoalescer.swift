import Foundation

/// Coalesces daemon event frames onto the main actor (issue #71).
///
/// Streaming bursts arrive as one frame per socket read; hopping each frame
/// to the main actor with its own `Task` made every delta pay an actor hop
/// plus a transcript re-projection, which on long sessions pegged the main
/// thread. Frames are buffered under a lock and drained on the main actor:
/// the first buffered frame schedules one flush, and a flush applies frames
/// one at a time for at most `flushTimeBudget`, then reschedules itself — a
/// burst costs one hop per main-actor turn and never blocks a run loop turn
/// for more than the budget. Frame order is preserved.
///
/// `collapsible` lets the caller collapse equivalent consecutive frames at
/// enqueue time (Prime Fleet collapses full-message `message_update` runs to
/// the newest frame, whose apply leaves the same model state): the newest
/// frame replaces the buffered one, so it is applied exactly once.
final class DaemonFrameCoalescer: @unchecked Sendable {
    /// Max main-actor time one flush may spend applying frames before
    /// rescheduling the remainder (issue #71): a burst batch must not block
    /// the run loop turn it lands in.
    static let flushTimeBudget: TimeInterval = 0.008

    private struct BufferedFrame {
        var frame: DaemonEventFrame
        let firstReceipt: ContinuousClock.Instant
        var dropped = 0
    }

    private let lock = NSLock()
    private var bufferedFrames: [BufferedFrame] = []
    private var flushScheduled = false
    private var isFlushing = false
    private var disconnectNoted = false
    private var pendingDisconnect: (@MainActor @Sendable () -> Void)?
    private var strictCollapse: (@Sendable (DaemonEventFrame, DaemonEventFrame) -> Bool)?
    private var flushCount = 0
    private var deliveredFrameCount = 0
    private let deliver: @MainActor @Sendable (DaemonEventFrame, ContinuousClock.Instant, Int) -> Void
    private let collapsible: @Sendable (DaemonEventFrame, DaemonEventFrame) -> Bool
    @MainActor var flushBudget = flushTimeBudget

    convenience init(
        deliver: @escaping @MainActor @Sendable (DaemonEventFrame) -> Void,
        collapsible: @escaping @Sendable (DaemonEventFrame, DaemonEventFrame) -> Bool = { _, _ in false }
    ) {
        self.init(deliverMeasured: { frame, _, _ in deliver(frame) }, collapsible: collapsible)
    }

    init(
        deliverMeasured: @escaping @MainActor @Sendable (DaemonEventFrame, ContinuousClock.Instant, Int) -> Void,
        collapsible: @escaping @Sendable (DaemonEventFrame, DaemonEventFrame) -> Bool
    ) {
        self.deliver = deliverMeasured
        self.collapsible = collapsible
    }

    /// Install stricter validation before a verified attachment starts delivering its events.
    func requireStrictCollapse(_ rule: @escaping @Sendable (DaemonEventFrame, DaemonEventFrame) -> Bool) {
        lock.withLock { strictCollapse = rule }
    }

    /// Fence write handoff at receipt, but do not revoke the attachment until
    /// all frames received before EOF have reached the main actor.
    func noteDisconnect(_ afterDraining: @escaping @MainActor @Sendable () -> Void) {
        let scheduleFlush = lock.withLock {
            guard !disconnectNoted else { return false }
            disconnectNoted = true
            pendingDisconnect = afterDraining
            if flushScheduled || isFlushing { return false }
            flushScheduled = true
            return true
        }
        if scheduleFlush { scheduleDrain() }
    }

    /// One synchronous, nonblocking write handoff may run while delivered
    /// events are current. No new callback can enter this buffer during it.
    @MainActor
    func handoffIfDrained(_ handoff: () -> Bool) -> Bool {
        lock.withLock {
            guard !disconnectNoted, !isFlushing, !flushScheduled, bufferedFrames.isEmpty else { return false }
            return handoff()
        }
    }

    /// Number of flush rounds run so far (tests assert batching happened).
    var flushRounds: Int {
        lock.withLock { flushCount }
    }

    /// Number of frames delivered so far (tests assert none were dropped).
    var framesDelivered: Int {
        lock.withLock { deliveredFrameCount }
    }

    /// Buffer one frame; schedules a main-actor flush if none is pending.
    /// Safe from any thread. When the new frame is collapsible with the last
    /// buffered one, it replaces it (order kept, older equivalent dropped).
    func enqueue(_ frame: DaemonEventFrame) {
        let scheduleFlush = lock.withLock {
            guard !disconnectNoted else { return false }
            if let last = bufferedFrames.indices.last,
               (strictCollapse ?? collapsible)(bufferedFrames[last].frame, frame) {
                var newest = frame
                let prior = bufferedFrames[last].frame
                newest.firstCollapsedSequence = prior.firstCollapsedSequence ?? prior.eventSequence
                bufferedFrames[last].frame = newest
                bufferedFrames[last].dropped += 1
            } else {
                bufferedFrames.append(BufferedFrame(frame: frame, firstReceipt: frame.receivedAt))
            }
            if flushScheduled || isFlushing { return false }
            flushScheduled = true
            return true
        }
        if scheduleFlush { scheduleDrain() }
    }

    private func scheduleDrain() {
        Task { @MainActor [weak self] in
            self?.runFlush()
        }
    }

    @MainActor
    private func runFlush() {
        lock.withLock {
            flushScheduled = false
            isFlushing = true
        }
        defer {
            // A frame enqueued during this flush either joined the buffer
            // (picked up below while the budget lasted) or arrived after the
            // buffer ran dry; in the latter case schedule one more flush so
            // nothing ever sits in the buffer without a pending flush.
            let (scheduleAgain, disconnect) = lock.withLock { () -> (Bool, (@MainActor @Sendable () -> Void)?) in
                isFlushing = false
                if !bufferedFrames.isEmpty {
                    flushScheduled = true
                    return (true, nil)
                }
                let disconnect = pendingDisconnect
                pendingDisconnect = nil
                return (false, disconnect)
            }
            if scheduleAgain { scheduleDrain() }
            disconnect?()
        }

        lock.withLock { flushCount += 1 }
        let deadline = DispatchTime.now().uptimeNanoseconds
            + UInt64(flushBudget * 1_000_000_000)
        while true {
            let frame: BufferedFrame? = lock.withLock {
                guard !bufferedFrames.isEmpty else { return nil }
                return bufferedFrames.removeFirst()
            }
            guard let frame else { return }
            lock.withLock { deliveredFrameCount += 1 }
            deliver(frame.frame, frame.firstReceipt, frame.dropped)
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                // Budget spent: reschedule instead of blocking this run loop
                // turn any longer. The defer above schedules the next round.
                return
            }
        }
    }
}
