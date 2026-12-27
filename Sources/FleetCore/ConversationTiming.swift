import Foundation

struct ConversationTimingClock: Sendable {
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    var after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, action in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay, execute: action)
    }
}

/// One root attempt across the worker, reader and main actor. The recorder
/// only sees finite labels, never the correlation ID or an Error object.
public final class AttachTrace: @unchecked Sendable {
    let id = UUID()
    private let metrics: DaemonRPCMetrics
    private let trigger: AttachTrigger
    private let clock: ConversationTimingClock
    private let started: ContinuousClock.Instant
    private let lock = NSLock()
    private struct PhaseKey: Hashable {
        let phase: AttachPhase
        let round: ConnectRound?
    }
    // Keep the outgoing phase until the next handoff so the watchdog still
    // has a label if its deadline falls between two phase callbacks.
    private var current: PhaseKey?
    private var open: [PhaseKey: ContinuousClock.Instant] = [:]
    private var completed: Set<PhaseKey> = []
    private var result: DaemonRPCMetrics.Outcome?
    private var retired = false
    private let wakeOnly: Bool
    private var slow = false

    init(metrics: DaemonRPCMetrics, trigger: AttachTrigger, clock: ConversationTimingClock, wakeOnly: Bool = false) {
        self.metrics = metrics
        self.trigger = trigger
        self.clock = clock
        self.wakeOnly = wakeOnly
        started = clock.now()
        begin(wakeOnly ? .wake : .queueWait, at: started)
        clock.after(5) { [weak self] in self?.noteSlow() }
    }

    private func noteSlow() {
        lock.withLock { noteSlow(at: clock.now()) }
    }

    private func noteSlow(at now: ContinuousClock.Instant) {
        guard !slow, result == nil, started.duration(to: now) >= .seconds(5), let current else { return }
        slow = true
        metrics.recordSlow(phase: current.phase, trigger: trigger)
    }

    func begin(_ phase: AttachPhase, round: ConnectRound? = nil, at: ContinuousClock.Instant? = nil) {
        lock.withLock { start(PhaseKey(phase: phase, round: round), at: at ?? clock.now()) }
    }

    private func start(_ key: PhaseKey, at now: ContinuousClock.Instant) {
        guard !retired, !completed.contains(key), open[key] == nil else { return }
        switch key.phase {
        case .attachingVisible: break
        case .present, .postAttach:
            guard result == .ok else { return }
        default:
            guard result == nil else { return }
            current = key
        }
        open[key] = now
    }

    func end(_ phase: AttachPhase, round: ConnectRound? = nil, outcome: DaemonRPCMetrics.Outcome = .ok,
             at: ContinuousClock.Instant? = nil) {
        lock.withLock {
            let now = at ?? clock.now()
            noteSlow(at: now)
            record(PhaseKey(phase: phase, round: round), outcome: outcome, at: now)
        }
    }

    func transition(from: AttachPhase, to: AttachPhase, round: ConnectRound? = nil,
                    outcome: DaemonRPCMetrics.Outcome = .ok, at: ContinuousClock.Instant? = nil) {
        lock.withLock {
            let now = at ?? clock.now()
            guard result == nil, !retired else { return }
            noteSlow(at: now)
            let key = PhaseKey(phase: from, round: round)
            guard open[key] != nil else { return }
            record(key, outcome: outcome, at: now)
            start(PhaseKey(phase: to, round: round), at: now)
        }
    }

    private func record(_ key: PhaseKey, outcome: DaemonRPCMetrics.Outcome, at now: ContinuousClock.Instant) {
        guard let since = open.removeValue(forKey: key) else { return }
        completed.insert(key)
        metrics.recordAttach(phase: key.phase, trigger: trigger, round: key.round, outcome: outcome,
                             seconds: DaemonRPCMetrics.elapsedSeconds(from: since, to: now))
    }

    func beginLoad() {
        lock.withLock {
            let now = clock.now()
            noteSlow(at: now)
            record(.init(phase: .mainResume, round: nil), outcome: .ok, at: now)
            start(.init(phase: .load, round: nil), at: now)
        }
    }

    func installed() {
        lock.withLock {
            let now = clock.now()
            guard result == nil, !retired else { return }
            settle(.ok, at: now)
            start(.init(phase: .present, round: nil), at: now)
            start(.init(phase: .postAttach, round: nil), at: now)
        }
    }

    func fail(_ outcome: DaemonRPCMetrics.Outcome, at: ContinuousClock.Instant? = nil) {
        lock.withLock { settle(outcome, at: at ?? clock.now()) }
    }

    var failureOutcome: DaemonRPCMetrics.Outcome? {
        lock.withLock { result == .ok ? nil : result }
    }

    func finishWake() {
        lock.withLock {
            let now = clock.now()
            noteSlow(at: now)
            record(.init(phase: .wake, round: nil), outcome: .ok, at: now)
            result = result ?? .ok
        }
    }

    func cancel() {
        lock.withLock {
            let now = clock.now()
            settle(.cancelled, at: now)
            for key in Array(open.keys) { record(key, outcome: .cancelled, at: now) }
            retired = true
        }
    }

    private func settle(_ outcome: DaemonRPCMetrics.Outcome, at now: ContinuousClock.Instant) {
        guard result == nil else { return }
        noteSlow(at: now)
        result = outcome
        // The spinner is observed by the view, even if the attempt failed.
        for key in Array(open.keys) where key.phase != .attachingVisible {
            record(key, outcome: outcome, at: now)
        }
        if !wakeOnly {
            metrics.recordAttach(phase: .total, trigger: trigger, round: nil, outcome: outcome,
                                 seconds: DaemonRPCMetrics.elapsedSeconds(from: started, to: now))
        }
    }

    static func outcome(for error: any Error) -> DaemonRPCMetrics.Outcome {
        if error is CancellationError { return .cancelled }
        if let discovery = error as? DaemonDiscovery.DiscoveryError { return DaemonDiscovery.outcome(for: discovery) }
        switch error as? DaemonClient.ClientError {
        case .connectFailed: return .connectFailed
        case .connectionClosed: return .connectionClosed
        case .handshakeTimeout, .requestTimeout: return .timeout
        case .daemonRefusal: return .daemonRefusal
        case .snapshotFailed: return .snapshotFailed
        default: return .protocolError
        }
    }
}

@MainActor
final class SelectionTiming {
    let id = UUID()
    let start: SelectionStart
    var hasStartedAttach = false
    private let metrics: DaemonRPCMetrics
    private let clock: ConversationTimingClock
    private var open: [SelectionPhase: ContinuousClock.Instant] = [:]
    private var completed: Set<SelectionPhase> = []
    private(set) var readyToPresent = false
    private var result: SelectionResult?
    private var source: SelectionSource = .none
    private var settled = false

    init(metrics: DaemonRPCMetrics, clock: ConversationTimingClock, start: SelectionStart) {
        self.metrics = metrics
        self.clock = clock
        self.start = start
        let started = clock.now()
        open[.visibleTotal] = started
        open[.liveTotal] = started
    }

    func begin(_ phase: SelectionPhase) {
        guard !settled, !completed.contains(phase), open[phase] == nil else { return }
        open[phase] = clock.now()
    }

    func end(_ phase: SelectionPhase, outcome: DaemonRPCMetrics.Outcome = .ok) {
        guard let since = open.removeValue(forKey: phase) else { return }
        completed.insert(phase)
        metrics.recordSelection(phase: phase, start: start, result: resultForTotal(phase), source: source, outcome: outcome,
                                seconds: DaemonRPCMetrics.elapsedSeconds(from: since, to: clock.now()))
    }

    func savedCopyInstalled() {
        guard !settled, open[.visibleTotal] != nil else { return }
        source = .memory
        readyToPresent = true
    }

    func installed(_ result: SelectionResult) {
        guard !settled else { return }
        self.result = result
        settled = true
        if result == .offlineIdle { open.removeValue(forKey: .liveTotal) } else { end(.liveTotal) }
        readyToPresent = open[.visibleTotal] != nil
    }

    func presented() {
        guard readyToPresent else { return }
        readyToPresent = false
        end(.visibleTotal)
    }

    func fail(_ outcome: DaemonRPCMetrics.Outcome) {
        guard !settled else { return }
        settled = true
        for phase in Array(open.keys) where phase != .visibleTotal || source != .memory || !readyToPresent {
            end(phase, outcome: outcome)
        }
    }

    func cancel() {
        settled = true
        readyToPresent = false
        for phase in Array(open.keys) { end(phase, outcome: .cancelled) }
    }

    private func resultForTotal(_ phase: SelectionPhase) -> SelectionResult? {
        if phase == .visibleTotal && source == .memory { return .transcript }
        return phase == .visibleTotal || phase == .liveTotal ? result : nil
    }
}

/// A root-view update key. IDs only coordinate observations inside this process.
public struct ConversationPresentation: Equatable, Sendable {
    let attempt: UUID?
    let selection: UUID?
    let spinner: UUID?
}
