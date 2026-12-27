import Foundation

/// Buffers frames arriving between `connect` and `startDeliveringEvents()` so
/// coalesced events after a snapshot are neither lost nor applied out of
/// order (issue #331).
///
/// Three states: `holding` (frames append to a queue; left at `start()`),
/// `draining` (frames still append; left when the queue is empty, checked
/// under the lock) and `live` (frames deliver directly). A disconnect is
/// queued behind all earlier frames, so it never overtakes them. No callback
/// runs while the lock is held, so a callback that re-enters the gate cannot
/// deadlock, and the gate lock is never nested inside another lock.
final class EventGate: @unchecked Sendable {
    private enum Delivery {
        case frame(DaemonEventFrame)
        case disconnect
    }

    private enum State {
        case holding
        case draining
        case live
        case cancelled
    }

    private let lock = NSLock()
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private let onDisconnect: @Sendable () -> Void
    private var state: State = .holding
    private var queue: [Delivery] = []

    init(
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.onEvent = onEvent
        self.onDisconnect = onDisconnect
    }

    func receiveEvent(_ frame: DaemonEventFrame) {
        let deliverNow = lock.withLock { () -> Bool in
            switch state {
            case .holding, .draining:
                queue.append(.frame(frame))
                return false
            case .live:
                return true
            case .cancelled:
                return false
            }
        }
        if deliverNow {
            onEvent(frame)
        }
    }

    /// A disconnect waits behind every frame already queued, so the consumer
    /// always sees the frames the daemon sent before the connection was lost.
    func receiveDisconnect() {
        let deliverNow = lock.withLock { () -> Bool in
            switch state {
            case .holding, .draining:
                queue.append(.disconnect)
                return false
            case .live:
                return true
            case .cancelled:
                return false
            }
        }
        if deliverNow {
            onDisconnect()
        }
    }

    /// Flushes everything buffered so far, then keeps delivering directly.
    /// Only the call that moves the gate out of `holding` drains, so a second
    /// call can never deliver alongside (and reorder) the first.
    func start() {
        let ownsDrain = lock.withLock { () -> Bool in
            guard state == .holding else { return false }
            state = .draining
            return true
        }
        guard ownsDrain else { return }
        while true {
            let batch = lock.withLock { () -> [Delivery]? in
                switch state {
                case .draining:
                    guard !queue.isEmpty else {
                        state = .live
                        return nil
                    }
                    let batch = queue
                    queue = []
                    return batch
                case .holding, .live, .cancelled:
                    return nil
                }
            }
            guard let batch else { return }
            for delivery in batch {
                switch delivery {
                case let .frame(frame): onEvent(frame)
                case .disconnect: onDisconnect()
                }
            }
        }
    }

    /// Drops everything buffered and stops all later delivery.
    func cancel() {
        lock.withLock {
            state = .cancelled
            queue = []
        }
    }
}
