import Foundation
import Observation

protocol AttachmentTarget: Equatable, Sendable {
    var activeSessionId: String { get }
}

/// One subscription. The root and viewed child use separate instances; all
/// transitions and the caller's install work run on the main actor.
@MainActor @Observable
final class AttachmentLifecycle<Target: AttachmentTarget, Binding> {
    enum Mode: Equatable, Sendable {
        case initial, ordinaryReconnect, workerReplacement
    }

    struct Attempt: Sendable {
        let generation: UInt64
        let target: Target
        let mode: Mode
        let trigger: AttachTrigger
        let durableSessionId: String?
    }

    enum FailureOrigin {
        case queuedRoot, directWake, child
    }

    struct Wait: Equatable {
        enum Kind { case reconnect, replacement }
        let kind: Kind
        let generation: UInt64
        let target: Target
        let mode: Mode
        let delay: TimeInterval
    }

    enum WakeReuse {
        case attached, wait(Task<Void, Never>), start
    }

    enum DropAdmission: Equatable {
        case ignore, duplicate, reconnect
    }

    enum SnapshotDecision: Equatable {
        case stale, reject(String), install, keepChildTranscript
    }

    enum SessionEventAdmission: Equatable {
        case use, ignore, unknownGeneration
    }

    enum RootNotice: Equatable {
        case none, revokeOnly, topologyChanged
    }

    private enum Phase {
        case detached(ConversationConnectionState)
        case attaching(Attempt, ConversationConnectionState)
        case installing(Attempt, Binding, ConversationConnectionState)
        case attached(Attempt, Binding)
        case error(Attempt, String)
        case waitingReconnect(Attempt, Wait, String)
        case waitingReplacement(Wait, String)
    }

    private var phase: Phase = .detached(.none)
    private(set) var generation: UInt64 = 0
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private var reconnectAttempts = 0
    @ObservationIgnored private var firstFailures = 0
    @ObservationIgnored private var firstFailedAt: Date?
    @ObservationIgnored private var replacementPacing = ReplacementAttachPacing()
    @ObservationIgnored private var history = CursorGenerationHistory()
    @ObservationIgnored private var historyLiveID: String?

    var presentation: ConversationConnectionState {
        switch phase {
        case let .detached(state), let .attaching(_, state), let .installing(_, _, state): state
        case .attached: .attached
        case let .error(_, reason): .error(reason)
        case let .waitingReconnect(_, _, reason), let .waitingReplacement(_, reason): .reconnecting(reason)
        }
    }

    var target: Target? {
        switch phase {
        case .detached: nil
        case let .attaching(attempt, _), let .installing(attempt, _, _), let .attached(attempt, _),
             let .error(attempt, _), let .waitingReconnect(attempt, _, _): attempt.target
        case let .waitingReplacement(wait, _): wait.target
        }
    }

    var binding: Binding? {
        switch phase {
        case let .installing(_, binding, _), let .attached(_, binding): binding
        default: nil
        }
    }

    /// Only the online selection/roster path enters here. Direct wake can
    /// supersede an offline row without clearing its first-failure count.
    func select(_ target: Target, force: Bool, roster: Bool, now: @autoclosure () -> Date, base: TimeInterval) -> Bool {
        guard self.target == target else {
            resetFirstFailures()
            return true
        }
        if force { return true }
        switch presentation {
        case .attaching, .attached, .reconnecting: return false
        case .error where roster:
            guard let firstFailedAt else { return true }
            return now().timeIntervalSince(firstFailedAt) >= ReconnectBackoff.delay(base: base, attempt: firstFailures)
        default: return true
        }
    }

    func wakeReuse(for target: Target) -> WakeReuse {
        guard self.target == target else { return .start }
        if presentation == .attached { return .attached }
        if presentation == .attaching, let task { return .wait(task) }
        return .start
    }

    func begin(
        _ target: Target, mode: Mode, trigger: AttachTrigger = .selection, durableSessionId: String? = nil
    ) -> Attempt {
        generation += 1
        let attempt = Attempt(generation: generation, target: target, mode: mode, trigger: trigger,
                              durableSessionId: durableSessionId)
        cancelTask()
        phase = .attaching(attempt, mode == .initial ? .attaching : presentation)
        return attempt
    }

    func own(_ task: Task<Void, Never>) {
        self.task = task
    }

    private func cancelTask() {
        task?.cancel()
        task = nil
    }

    func matches(generation: UInt64, target: Target) -> Bool {
        self.generation == generation && self.target == target
    }

    func mayReportFailure(_ attempt: Attempt, cancelled: Bool, origin: FailureOrigin) -> Bool {
        guard generation == attempt.generation else { return false }
        switch origin {
        case .queuedRoot: return !cancelled
        case .directWake: return target == attempt.target
        case .child: return !cancelled && target == attempt.target
        }
    }

    func firstFailure(_ attempt: Attempt, reason: String, now: Date) {
        firstFailures += 1
        firstFailedAt = now
        // An early same-epoch root close may precede a queued wire failure in
        // a fake. Preserve the failure presentation without restoring its target.
        phase = target == nil ? .detached(.error(reason)) : .error(attempt, reason)
    }

    func fail(_ attempt: Attempt, reason: String, now: @autoclosure () -> Date, base: TimeInterval) -> Wait? {
        if attempt.mode == .initial {
            firstFailure(attempt, reason: reason, now: now())
            return nil
        }
        return waitForReconnect(generation: attempt.generation, target: attempt.target, mode: attempt.mode,
                                reason: reason, base: base)
    }

    private func resetFirstFailures() {
        firstFailures = 0
        firstFailedAt = nil
    }

    func rootSnapshotDecision(
        _ snapshot: DaemonSnapshot, attempt: Attempt, cancelled: Bool, currentDurableID: String?,
        saved: TranscriptCacheEntry?
    ) -> SnapshotDecision {
        guard !cancelled, matches(generation: attempt.generation, target: attempt.target) else { return .stale }
        if let captured = attempt.durableSessionId, let currentDurableID, captured != currentDurableID { return .stale }
        guard let saved else { return .install }
        let regressed = snapshot.activeSessionId == saved.liveSessionId
            && snapshot.snapshot["summary"]?["workerInstanceId"]?.stringValue == saved.workerInstanceId
            && snapshot.lastEventGeneration == saved.lastEventGeneration
            && (snapshot.lastEventSequence ?? 0) < (saved.lastEventSequence ?? 0)
        if regressed { return .reject("The snapshot is older than the saved copy.") }
        if snapshot.proof?.proven != true { return .reject("The snapshot could not be verified.") }
        return .install
    }

    func childSnapshotDecision(
        _ snapshot: DaemonSnapshot, attempt: Attempt, cancelled: Bool, sentCursor: ResumeCursor?,
        prior: ConversationModel
    ) -> SnapshotDecision {
        guard !cancelled, matches(generation: attempt.generation, target: attempt.target) else { return .stale }
        if let sentCursor, snapshot.activeSessionId == attempt.target.activeSessionId,
           prior.activeSessionId == attempt.target.activeSessionId, snapshot.messages.isEmpty, !prior.items.isEmpty,
           snapshot.lastEventGeneration == nil || snapshot.lastEventGeneration == ""
               || snapshot.lastEventGeneration == sentCursor.generation {
            return .keepChildTranscript
        }
        return .install
    }

    /// No suspension between this handoff, model install, publication and delivery.
    @discardableResult
    func beginInstall(_ attempt: Attempt, binding: Binding) -> Binding? {
        let displaced = self.binding
        phase = .installing(attempt, binding, presentation)
        return displaced
    }

    func commitHistory(liveID: String, generation: String?) {
        history = CursorGenerationHistory(committing: generation, prior: generationHistory(for: liveID).generations)
        historyLiveID = liveID
    }

    func generationHistory(for liveID: String) -> CursorGenerationHistory {
        historyLiveID == liveID ? history : CursorGenerationHistory()
    }

    func publishInstall() {
        guard case let .installing(attempt, binding, _) = phase else { preconditionFailure("No install to publish") }
        phase = .attached(attempt, binding)
        reconnectAttempts = 0
        resetFirstFailures()
    }

    /// Callback admission is separate from phase: events already in a root
    /// coalescer can still apply while either kind of retry is waiting.
    func admitSessionEvent(
        _ frame: DaemonEventFrame, liveID: String, watermarkGeneration: String?, watermarkSequence: UInt64?
    ) -> SessionEventAdmission {
        guard frame.activeSessionId == liveID else { return .ignore }
        switch generationHistory(for: liveID).classify(frame.eventGeneration) {
        case .legacy: return .use
        case .earlier: return .ignore
        case .unknown: return .unknownGeneration
        case .current:
            if watermarkGeneration == frame.eventGeneration, let sequence = frame.eventSequence,
               let watermarkSequence, sequence <= watermarkSequence { return .ignore }
            return .use
        }
    }

    func admitDrop(generation: UInt64, target: Target) -> DropAdmission {
        guard matches(generation: generation, target: target) else { return .ignore }
        switch phase {
        case .waitingReplacement: return .ignore
        case .waitingReconnect: return .duplicate
        default: return .reconnect
        }
    }

    /// Disconnects release the binding without polite detach. A failed
    /// recovery keeps its mode; a fresh stream drop uses ordinary reconnect.
    func waitForReconnect(
        generation: UInt64, target: Target, mode: Mode, reason: String, base: TimeInterval
    ) -> Wait? {
        guard admitDrop(generation: generation, target: target) == .reconnect else { return nil }
        let attempt: Attempt
        switch phase {
        case let .attaching(current, _), let .installing(current, _, _),
             let .attached(current, _), let .error(current, _): attempt = current
        default: return nil
        }
        let delay = ReconnectBackoff.delay(base: base, attempt: reconnectAttempts)
        reconnectAttempts += 1
        let wait = Wait(kind: .reconnect, generation: generation, target: target, mode: mode, delay: delay)
        phase = .waitingReconnect(attempt, wait, reason)
        cancelTask()
        return wait
    }

    /// A replacement can supersede an ordinary wait. Return the binding
    /// exactly once for detach. Only the child invalidates the old epoch now.
    func waitForReplacement(
        generation: UInt64, target: Target, invalidateCallbacks: Bool, reason: String,
        now: @autoclosure () -> Date, base: TimeInterval
    ) -> (wait: Wait, displaced: Binding?)? {
        guard matches(generation: generation, target: target) else { return nil }
        if case .waitingReplacement = phase { return nil }
        let delay = replacementPacing.nextDelay(liveID: target.activeSessionId, now: now(), base: base)
        if invalidateCallbacks { self.generation += 1 }
        let displaced = binding
        let wait = Wait(kind: .replacement, generation: self.generation, target: target,
                        mode: .workerReplacement, delay: delay)
        phase = .waitingReplacement(wait, reason)
        reconnectAttempts = 0
        cancelTask()
        return (wait, displaced)
    }

    func canResume(_ wait: Wait, cancelled: Bool) -> Bool {
        guard !cancelled else { return false }
        switch phase {
        case let .waitingReconnect(_, current, _), let .waitingReplacement(current, _): return wait == current
        default: return false
        }
    }

    static func rootNotice(_ frame: DaemonEventFrame, liveID: String?) -> RootNotice {
        guard let liveID else { return .none }
        switch frame.type {
        case "session_binding":
            return frame.value["previousActiveSessionId"] == .string(liveID) ? .topologyChanged : .none
        case "session_replaced", "session_resynced", "session_attached", "session_detached":
            if frame.activeSessionId == liveID { return .topologyChanged }
            return frame.activeSessionId == nil ? .revokeOnly : .none
        case "session_closed":
            return frame.activeSessionId == nil || frame.activeSessionId == liveID ? .revokeOnly : .none
        case "daemon_closing": return .revokeOnly
        default: return .none
        }
    }

    func updateBinding(_ update: (inout Binding) -> Void) {
        switch phase {
        case let .attached(attempt, existing):
            var binding = existing
            update(&binding)
            phase = .attached(attempt, binding)
        case let .installing(attempt, existing, state):
            var binding = existing
            update(&binding)
            phase = .installing(attempt, binding, state)
        default: break
        }
    }

    func matchesClose(_ frame: DaemonEventFrame) -> Bool {
        guard let target else { return false }
        return frame.type == "session_closed" && frame.activeSessionId == target.activeSessionId
    }

    /// A matching root close invalidates any wait ticket without cancelling
    /// its task or changing the epoch. The child uses ordinary teardown.
    func closeRoot() -> Binding? {
        let displaced = binding
        phase = .detached(.offline)
        return displaced
    }

    func teardown(presentation: ConversationConnectionState? = nil, clearHistory: Bool) -> Binding? {
        let displaced = binding
        generation += 1
        cancelTask()
        phase = .detached(presentation ?? self.presentation)
        reconnectAttempts = 0
        if clearHistory {
            history = CursorGenerationHistory()
            historyLiveID = nil
        }
        return displaced
    }
}

/// Reconnect delay schedule (issue #61): the base delay doubles with each
/// consecutive failed attempt, capped, so an unreachable daemon is not
/// hammered every second. Reset happens on a successful attach.
public enum ReconnectBackoff {
    /// The cap of the exponential schedule.
    public static let maxDelay: TimeInterval = 30

    /// The delay before reconnect attempt `attempt` (0-based, counting
    /// failures since the last successful attach).
    public static func delay(base: TimeInterval, attempt: Int) -> TimeInterval {
        guard base > 0 else { return 0 }
        let doubled = base * pow(2.0, Double(max(0, attempt)))
        return min(doubled, maxDelay)
    }
}

/// Spaces worker-replacement attaches of one live id. The first starts at once; each further one
/// is scheduled no earlier than the backoff delay after the previous scheduled start.
struct ReplacementAttachPacing {
    private var liveID: String?
    private var count = 0
    private var lastStart = Date.distantPast

    /// Seconds to wait before the replacement attach needed at `now`; records its scheduled start.
    mutating func nextDelay(liveID: String, now: Date, base: TimeInterval) -> TimeInterval {
        let elapsed = now.timeIntervalSince(lastStart)
        if self.liveID != liveID || elapsed >= ReconnectBackoff.maxDelay {
            self.liveID = liveID
            count = 0
        }
        let window = count == 0 ? 0 : ReconnectBackoff.delay(base: base, attempt: count - 1)
        let wait = min(window, max(0, window - elapsed))
        count += 1
        lastStart = now.addingTimeInterval(wait)
        return wait
    }
}
