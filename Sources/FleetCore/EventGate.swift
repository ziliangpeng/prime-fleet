import Foundation

/// Buffers frames arriving between `connect` and `startDeliveringEvents()` so
/// coalesced events after a snapshot are neither lost nor applied out of
/// order (issue #331).
///
/// Three states: `holding` (frames append to a queue; left at `start()`),
/// `draining` (frames still append; left when the queue is empty, checked
/// under the lock) and `live` (frames deliver directly). A disconnect is
/// queued behind all earlier frames, so it never overtakes them. Delivery
/// callbacks run outside the lock, allowing them to re-enter the gate.
/// The send handoff shares the ingress lock.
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

    private struct Generations {
        let current: String?
        let earlier: Set<String>
    }

    private let lock = NSLock()
    private let activeSessionId: String
    private let onEvent: @Sendable (DaemonEventFrame) -> Void
    private let onDisconnect: @Sendable () -> Void
    private var state: State = .holding
    private var queue: [Delivery] = []
    private var generations: Generations?
    private var revoked = false

    init(
        activeSessionId: String,
        onEvent: @escaping @Sendable (DaemonEventFrame) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) {
        self.activeSessionId = activeSessionId
        self.onEvent = onEvent
        self.onDisconnect = onDisconnect
    }

    /// Installs the snapshot generation before delivery starts, using the
    /// same current-plus-three ring as root event admission. Held session
    /// events were not classifiable on arrival; check them now, once.
    func setEventGenerations(current: String?, prior: [String]) {
        lock.withLock {
            guard state == .holding, generations == nil else { return }
            let current = current.flatMap { $0.isEmpty ? nil : $0 }
            generations = Generations(current: current, earlier: Set(prior.filter { $0 != current }.suffix(3)))
            guard !revoked else { return }
            for case let .frame(frame) in queue where hasUnknownGeneration(frame) {
                revoked = true
                break
            }
        }
    }

    /// The closure may only sample the echo boundary and enqueue prepared
    /// bytes. In particular it must not wait on another queue or re-enter
    /// the gate. Returning false leaves the decision with the caller.
    @MainActor
    func handoffIfNotRevoked(_ submit: () -> Bool) -> Bool {
        lock.withLock {
            guard !revoked, state != .cancelled, generations?.current != nil, !Task.isCancelled else { return false }
            return submit()
        }
    }

    private func hasUnknownGeneration(_ frame: DaemonEventFrame) -> Bool {
        // As in root admission, older frames lacking generation metadata
        // are not evidence of a worker replacement.
        guard frame.type == "session_event", frame.activeSessionId == activeSessionId,
              let generations, let current = generations.current, let generation = frame.eventGeneration
        else { return false }
        return current != generation && !generations.earlier.contains(generation)
    }

    private func revokesHandoff(_ frame: DaemonEventFrame) -> Bool {
        switch frame.type {
        case "session_binding":
            return frame.value["previousActiveSessionId"] == .string(activeSessionId)
        case "session_replaced", "session_resynced", "session_attached", "session_detached", "session_closed":
            return frame.activeSessionId == nil || frame.activeSessionId == activeSessionId
        case "daemon_closing":
            return true
        default:
            return hasUnknownGeneration(frame)
        }
    }

    func receiveEvent(_ frame: DaemonEventFrame) {
        let deliverNow = lock.withLock { () -> Bool in
            if !revoked, revokesHandoff(frame) { revoked = true }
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
            revoked = true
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
