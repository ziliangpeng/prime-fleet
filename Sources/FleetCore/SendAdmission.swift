import Foundation

// NOTES for the integration tranche (issue #319, plan §4.2 — the rules this
// pure type implements; they become requirements/system/sending.md when
// FleetViewModel wires the guarded send):
//
// * States: `bound` (pressed; for voice, transcription may still run),
//   `waiting` (delivery started; the 10 s limit runs), `ready` (tied to one
//   proven attachment: durable id, live id, worker id, attach generation),
//   `handedOff` and `refused` (both final).
// * A proven commit for the same durable id makes the token ready, also
//   during transcription (before delivery starts). It does not remove the
//   guard.
// * Refused by: another canonical root selected (even if the user comes
//   back); rebirth; revocation or disconnect of the bound attachment; any
//   newer attach once ready; worker, model or settings change; retire;
//   archive; quit; cancellation; and, while waiting, a failed or rejected
//   attach or the limit. The same session in another tab, or its child, is
//   not another root — the integration decides and calls `refuse`.
// * If an attach fails while the token is only bound, delivery starts a new
//   one (`noteAttachFailed` changes nothing); while waiting it refuses.
// * Limit: 10 s on an injected monotonic clock, from the start of delivery
//   (or the return of the open call — the integration calls
//   `beginDelivery` at that moment). It limits permission and the locked
//   UI, not the transport, which has its own longer limits. The action
//   settles once and the row unlocks at once.
// * Single-use: a token can never authorize a handoff twice. `refused` is
//   sticky (the first cause wins); once handed off, nothing changes it.
// * Pure type: no sockets, no actors, no UI; the clock is injected.

/// The facts fixed when the send action is pressed (plan §4.1/§4.2). The
/// token never re-reads them; the integration compares live state against
/// them and refuses on a change.
struct SendActionFacts: Equatable, Sendable {
    /// Durable session id of the target row.
    let durableSessionId: String
    /// Live (active) session id, when known at the press.
    let liveSessionId: String?
    /// Worker instance id, when known at the press.
    let workerInstanceId: String?
    /// Model provider, when known at the press.
    let modelProvider: String?
    /// Model id, when known at the press.
    let modelId: String?
    /// Settings revision at the press (rises on any local model, thinking
    /// or effort change, before any request starts).
    let settingsRevision: UInt64

    init(
        durableSessionId: String,
        liveSessionId: String? = nil,
        workerInstanceId: String? = nil,
        modelProvider: String? = nil,
        modelId: String? = nil,
        settingsRevision: UInt64 = 0
    ) {
        self.durableSessionId = durableSessionId
        self.liveSessionId = liveSessionId
        self.workerInstanceId = workerInstanceId
        self.modelProvider = modelProvider
        self.modelId = modelId
        self.settingsRevision = settingsRevision
    }
}

/// The one proven attachment a `ready` token is tied to (plan §4.2): the
/// durable id, the live id, the worker id and the attach generation of the
/// proven commit that made it ready.
struct ProvenAttachment: Equatable, Sendable {
    let durableSessionId: String
    let liveSessionId: String
    let workerInstanceId: String?
    let attachGeneration: UInt64

    init(
        durableSessionId: String,
        liveSessionId: String,
        workerInstanceId: String? = nil,
        attachGeneration: UInt64
    ) {
        self.durableSessionId = durableSessionId
        self.liveSessionId = liveSessionId
        self.workerInstanceId = workerInstanceId
        self.attachGeneration = attachGeneration
    }
}

/// Why a send action was refused or denied (plan §4.2 refusal causes, plus
/// the denial reasons of a handoff attempt that is not a refusal).
enum SendRefusalCause: String, Equatable, Sendable, CaseIterable {
    /// Another canonical root was selected, even if the user comes back.
    case otherRootSelected
    /// The target session was reborn (a rebirth has a new durable id).
    case rebirth
    /// The bound attachment was revoked (replacement, resync, close…).
    case attachmentRevoked
    /// The bound attachment's connection was lost.
    case attachmentDisconnected
    /// Any newer attach was committed once the token was ready.
    case newerAttach
    /// The worker instance of the bound attachment changed.
    case workerChanged
    /// The model (provider or id) changed after the press.
    case modelChanged
    /// The settings revision rose after the press.
    case settingsChanged
    /// The target session was retired.
    case retire
    /// The target session was archived.
    case archive
    /// The app is quitting.
    case quit
    /// The action was cancelled.
    case cancelled
    /// While waiting, the attach failed.
    case attachFailed
    /// While waiting, the attach result was rejected.
    case attachRejected
    /// The 10 s delivery limit passed.
    case limitExceeded
}

/// Observable state of a guarded send action (plan §4.2).
enum SendAdmissionState: Equatable, Sendable {
    /// Pressed; for voice, transcription may still run.
    case bound
    /// Delivery started; the 10 s limit runs.
    case waiting
    /// Tied to one proven attachment.
    case ready(ProvenAttachment)
    /// The prompt was handed off. Final.
    case handedOff
    /// Nothing will be sent. Final; the first cause wins.
    case refused(SendRefusalCause)
}

/// Single-use admission token for one send action from a saved copy
/// (issue #319, plan §4.2). Created synchronously at the press, mutated by
/// the integration as delivery progresses, and authorized exactly once at
/// the handoff. Final class with an internal lock: production mutations
/// happen on the main actor from FleetViewModel paths, but every method is
/// safe to call from any thread (the lock is never nested and the injected
/// clock must not call back into the token).
final class SendAdmissionToken: @unchecked Sendable {
    /// Outcome of a handoff attempt.
    enum HandoffDecision: Equatable, Sendable {
        /// Granted: this call settled the token as handed off and the
        /// caller may hand off the prepared prompt. Happens at most once.
        case granted(ProvenAttachment)
        /// Denied: nothing is sent.
        case denied(DenialReason)
    }

    /// Why a handoff attempt was denied.
    enum DenialReason: Equatable, Sendable {
        /// No proven attachment yet, or delivery has not started.
        case notReady
        /// The token is refused (the sticky first cause).
        case refused(SendRefusalCause)
        /// The token already handed off once; a token is never used twice.
        case alreadyHandedOff
    }

    private enum Settled {
        case handedOff
        case refused(SendRefusalCause)
    }

    private let lock = NSLock()
    private let actionFacts: SendActionFacts
    private let timeLimit: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private var settled: Settled?
    private var deliveryStartedAt: TimeInterval?
    private var attachment: ProvenAttachment?

    /// `timeLimit` defaults to the 10 s delivery limit; the clock must be
    /// monotonic (injected for tests).
    init(
        facts: SendActionFacts,
        timeLimit: TimeInterval = 10,
        clock: @escaping @Sendable () -> TimeInterval
    ) {
        self.actionFacts = facts
        self.timeLimit = max(0, timeLimit)
        self.clock = clock
    }

    /// The facts fixed at the press.
    var facts: SendActionFacts {
        lock.withLock { actionFacts }
    }

    /// Current state (plan §4.2 table). `ready` wins over `waiting`: a
    /// proven commit during transcription makes the token ready before
    /// delivery starts, and starting delivery then keeps it ready.
    var state: SendAdmissionState {
        lock.withLock { stateLocked() }
    }

    /// The action settled once: handed off or refused.
    var isSettled: Bool {
        lock.withLock { settled != nil }
    }

    /// The proven attachment the token is tied to, when ready.
    var currentAttachment: ProvenAttachment? {
        lock.withLock { attachment }
    }

    /// When the delivery limit expires, on the injected clock's scale;
    /// nil when the limit is not running (not delivered, or settled). The
    /// locked UI uses this to unlock at once at the deadline.
    var limitExpiresAt: TimeInterval? {
        lock.withLock {
            guard settled == nil, let start = deliveryStartedAt else { return nil }
            return start + timeLimit
        }
    }

    /// Refuse the action (plan §4.2 refusal causes). No-op once settled:
    /// `refused` is sticky (the first cause wins) and a handed-off action
    /// stays handed off. Returns whether this call refused the token.
    @discardableResult
    func refuse(_ cause: SendRefusalCause) -> Bool {
        lock.withLock {
            guard settled == nil else { return false }
            settled = .refused(cause)
            return true
        }
    }

    /// Delivery started (or the open call returned): starts the 10 s
    /// limit. Works from `bound` and from `ready` (a commit during
    /// transcription); keeps an existing readiness. Returns whether the
    /// limit is now running.
    @discardableResult
    func beginDelivery() -> Bool {
        lock.withLock {
            guard settled == nil else { return false }
            if deliveryStartedAt == nil {
                deliveryStartedAt = clock()
            }
            return true
        }
    }

    /// Report one proven attach commit. For the same durable id: the first
    /// commit ties the token to that attachment (ready, also during
    /// transcription); a re-report of the same attach generation changes
    /// nothing; any newer attach once ready refuses. A commit for another
    /// durable id means another canonical root was selected: refused. A
    /// commit whose live or worker id contradicts the ids fixed at the
    /// press refuses (the bound attachment was replaced, or the worker
    /// changed). Returns the resulting state.
    func recordProvenCommit(_ commit: ProvenAttachment) -> SendAdmissionState {
        lock.withLock {
            guard settled == nil else { return stateLocked() }
            if commit.durableSessionId != actionFacts.durableSessionId {
                settled = .refused(.otherRootSelected)
            } else if let boundLive = actionFacts.liveSessionId, boundLive != commit.liveSessionId {
                settled = .refused(.attachmentRevoked)
            } else if let boundWorker = actionFacts.workerInstanceId,
                boundWorker != commit.workerInstanceId
            {
                settled = .refused(.workerChanged)
            } else if let current = attachment {
                if commit.attachGeneration != current.attachGeneration {
                    settled = .refused(.newerAttach)
                }
            } else {
                attachment = commit
            }
            return stateLocked()
        }
    }

    /// The attach failed. While only bound, delivery starts a new one, so
    /// this changes nothing; while waiting (delivered, not yet ready) it
    /// refuses. Once ready, a failed later refresh does not refuse (a newer
    /// attach refuses through `recordProvenCommit` when it commits).
    /// Returns whether this call refused the token.
    @discardableResult
    func noteAttachFailed() -> Bool {
        noteWaitingAttachProblem(.attachFailed)
    }

    /// The attach result was rejected (plan §3.2 rejection step). Same
    /// state rule as `noteAttachFailed`.
    @discardableResult
    func noteAttachRejected() -> Bool {
        noteWaitingAttachProblem(.attachRejected)
    }

    /// Settle the token as refused when the delivery limit has passed.
    /// The integration polls this (or reads `limitExpiresAt`) to unlock the
    /// row at the deadline. Returns whether this call refused the token.
    @discardableResult
    func settleLimitIfExpired() -> Bool {
        lock.withLock {
            guard settled == nil, let start = deliveryStartedAt else { return false }
            guard clock() >= start + timeLimit else { return false }
            settled = .refused(.limitExceeded)
            return true
        }
    }

    /// The one-time handoff permission (plan §4.4 step 5): granted only
    /// when the token is ready (tied to a proven attachment), delivery has
    /// started, the limit has not passed and the token is not settled. A
    /// grant settles the token as handed off — a token can never be used
    /// twice. The limit is re-checked here, so a handoff at or after the
    /// deadline is denied and settles as `limitExceeded`.
    func authorizeHandoff() -> HandoffDecision {
        lock.withLock {
            if let settled {
                switch settled {
                case .handedOff: return .denied(.alreadyHandedOff)
                case let .refused(cause): return .denied(.refused(cause))
                }
            }
            guard let attachment, let start = deliveryStartedAt else {
                return .denied(.notReady)
            }
            if clock() >= start + timeLimit {
                settled = .refused(.limitExceeded)
                return .denied(.refused(.limitExceeded))
            }
            settled = .handedOff
            return .granted(attachment)
        }
    }

    /// Main-actor callers check permission before entering the attachment gate.
    /// A false gate decision leaves the token available for refusal, never handed off.
    func canAttemptHandoff() -> Bool {
        lock.withLock {
            guard settled == nil, attachment != nil, let start = deliveryStartedAt else { return false }
            return clock() < start + timeLimit
        }
    }

    /// Complete a checked handoff after the gate actually queued the bytes.
    /// The caller serializes this with `canAttemptHandoff` in one actor turn;
    /// do not check the deadline again after bytes may already be in flight.
    func recordHandoff() {
        lock.withLock {
            precondition(settled == nil && attachment != nil && deliveryStartedAt != nil)
            settled = .handedOff
        }
    }

    // MARK: - Internals (under the lock)

    private func stateLocked() -> SendAdmissionState {
        if let settled {
            switch settled {
            case .handedOff: return .handedOff
            case let .refused(cause): return .refused(cause)
            }
        }
        if let attachment { return .ready(attachment) }
        if deliveryStartedAt != nil { return .waiting }
        return .bound
    }

    private func noteWaitingAttachProblem(_ cause: SendRefusalCause) -> Bool {
        lock.withLock {
            guard settled == nil else { return false }
            // Only while waiting: delivered, but not yet tied to a proven
            // attachment. Bound tokens survive (a new attach starts);
            // ready tokens are unaffected.
            guard deliveryStartedAt != nil, attachment == nil else { return false }
            settled = .refused(cause)
            return true
        }
    }
}
