import Foundation

enum AttachPhase: String, CaseIterable, Sendable {
    case queueWait = "queue_wait"
    case discovery
    case socketConnect = "socket_connect"
    case hello
    case attachResponse = "attach_response"
    case snapshotStream = "snapshot_stream"
    case mainResume = "main_resume"
    case load
    case total
    case present
    case attachingVisible = "attaching_visible"
    case postAttach = "post_attach"
    case wake

    fileprivate var usesConnectRound: Bool {
        self == .discovery || self == .socketConnect || self == .hello
    }
}

enum AttachTrigger: String, CaseIterable, Sendable {
    case selection
    case userRetry = "user_retry"
    case roster
    case reconnect
    case wake
}

enum ConnectRound: String, CaseIterable, Sendable {
    case first
    case second
}

enum SelectionPhase: String, CaseIterable, Sendable {
    case firstRoster = "first_roster"
    case dwell
    case wake
    case visibleTotal = "visible_total"
    case liveTotal = "live_total"

    fileprivate var isTotal: Bool { self == .visibleTotal || self == .liveTotal }
}

enum SelectionStart: String, CaseIterable, Sendable {
    case launch
    case online
    case offline
}

enum SelectionSource: String, CaseIterable, Sendable {
    case memory, none
}

enum SelectionResult: String, CaseIterable, Sendable {
    case transcript
    case empty
    case offlineIdle = "offline_idle"
}

protocol OTLPHistogramPoint {
    var attributes: [(String, String)] { get }
    var count: UInt64 { get }
    var sumSeconds: Double { get }
    var bucketCounts: [UInt64] { get }
}

/// Bounded, content-free in-memory aggregator for daemon client, conversation
/// timing, and sidebar metrics, with an optional opt-in OTLP/HTTP exporter.
///
/// Records only closed finite enum labels and monotonic `ContinuousClock`
/// durations in seconds — never payloads, paths, IDs, UUIDs, or free-text
/// error descriptions.
public final class DaemonRPCMetrics: @unchecked Sendable {
    /// `UserDefaults` key storing an explicit loopback OTLP/HTTP metrics URL.
    /// Absent or invalid means metrics export stays completely off.
    public static let endpointDefaultsKey = "otlpMetricsEndpoint"

    /// OTel RPC semantic-convention (1.45.0) explicit histogram boundaries in seconds.
    public static let explicitBounds: [Double] = [
        0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005,
        0.01, 0.025, 0.05, 0.1, 0.25, 0.5,
        1.0, 2.5, 5.0, 10.0, 30.0, 60.0,
    ]

    /// Finite operation label covering discovery, connect, and every wire command.
    public enum Operation: String, Codable, CaseIterable, Hashable, Sendable {
        case discover
        case connect
        case list
        case create
        case attach
        case detach
        case prompt
        case steer
        case followUp = "follow_up"
        case kill
        case deleteSavedSession = "delete_saved_session"
        case listSavedSessions = "list_saved_sessions"
        case getAvailableModels = "get_available_models"
        case setModel = "set_model"
        case setThinkingLevel = "set_thinking_level"
        case cronList = "cron_list"
        case getRlmChildren = "get_rlm_children"
        case getSessionStats = "get_session_stats"
        case getCommands = "get_commands"
        case startSideQuestion = "start_side_question"
        case abortSideQuestion = "abort_side_question"

        public init(command: DaemonCommand) {
            switch command {
            case .list: self = .list
            case .create: self = .create
            case .attach: self = .attach
            case .detach: self = .detach
            case .prompt: self = .prompt
            case .steer: self = .steer
            case .followUp: self = .followUp
            case .kill: self = .kill
            case .deleteSavedSession: self = .deleteSavedSession
            case .listSavedSessions: self = .listSavedSessions
            case .getAvailableModels: self = .getAvailableModels
            case .setModel: self = .setModel
            case .setThinkingLevel: self = .setThinkingLevel
            case .cronList: self = .cronList
            case .getRlmChildren: self = .getRlmChildren
            case .getSessionStats: self = .getSessionStats
            case .getCommands: self = .getCommands
            case .startSideQuestion: self = .startSideQuestion
            case .abortSideQuestion: self = .abortSideQuestion
            }
        }
    }

    /// Finite phase boundary label.
    public enum Phase: String, Codable, CaseIterable, Hashable, Sendable {
        case discovery
        case socketConnect = "socket_connect"
        case helloHandshake = "hello_handshake"
        case rpc
        case attachSnapshot = "attach_snapshot"
    }

    /// Finite outcome label covering successes (denominators) and failures.
    public enum Outcome: String, Codable, CaseIterable, Hashable, Sendable {
        case ok
        case timeout
        case connectionClosed = "connection_closed"
        case writeFailed = "write_failed"
        case connectFailed = "connect_failed"
        case protocolError = "protocol_error"
        case daemonRefusal = "daemon_refusal"
        case snapshotFailed = "snapshot_failed"
        case cancelled
        case cliNotFound = "cli_not_found"
        case cliFailed = "cli_failed"
        case noDaemon = "no_daemon"
        case badReport = "bad_report"
    }

    /// Bounded dictionary key for one cumulative histogram series.
    public struct SeriesKey: Hashable, Sendable {
        public let operation: Operation
        public let phase: Phase
        public let outcome: Outcome

        public init(operation: Operation, phase: Phase, outcome: Outcome) {
            self.operation = operation
            self.phase = phase
            self.outcome = outcome
        }
    }

    /// Immutable cumulative histogram state for one attribute set.
    public struct HistogramDataPoint: Equatable, Sendable, OTLPHistogramPoint {
        public let operation: Operation
        public let phase: Phase
        public let outcome: Outcome
        public let count: UInt64
        public let sumSeconds: Double
        public let bucketCounts: [UInt64]

        /// Deterministically sorted OTLP attributes for this series.
        /// `error.type` is emitted only when `outcome != .ok`.
        public var attributes: [(String, String)] {
            if phase == .rpc {
                var attrs: [(String, String)] = []
                if outcome != .ok {
                    attrs.append(("error.type", outcome.rawValue))
                }
                attrs.append(("rpc.method", operation.rawValue))
                attrs.append(("rpc.system.name", OTLPMetricsEncoder.rpcSystemName))
                return attrs
            } else {
                var attrs: [(String, String)] = []
                if outcome != .ok {
                    attrs.append(("error.type", outcome.rawValue))
                }
                attrs.append(("primefleet.daemon.operation", operation.rawValue))
                attrs.append(("primefleet.daemon.phase", phase.rawValue))
                return attrs
            }
        }
    }

    struct SlowSeries: Hashable, Comparable, Sendable {
        let phase: AttachPhase
        let trigger: AttachTrigger

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.phase.rawValue, lhs.trigger.rawValue) < (rhs.phase.rawValue, rhs.trigger.rawValue)
        }

        var attributes: [(String, String)] {
            [("primefleet.attach.phase", phase.rawValue), ("primefleet.attach.trigger", trigger.rawValue)]
        }
    }

    protocol ConversationSeries: Hashable, Comparable, Sendable {
        var attributes: [(String, String)] { get }
    }

    struct AttachSeries: ConversationSeries {
        let phase: AttachPhase
        let trigger: AttachTrigger
        let round: ConnectRound?
        let outcome: Outcome

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.phase.rawValue, lhs.trigger.rawValue, lhs.round?.rawValue ?? "", lhs.outcome.rawValue)
                < (rhs.phase.rawValue, rhs.trigger.rawValue, rhs.round?.rawValue ?? "", rhs.outcome.rawValue)
        }

        var attributes: [(String, String)] {
            var attrs: [(String, String)] = outcome == .ok ? [] : [("error.type", outcome.rawValue)]
            attrs.append(contentsOf: SlowSeries(phase: phase, trigger: trigger).attributes)
            if let round { attrs.append(("primefleet.connect.round", round.rawValue)) }
            return attrs
        }
    }

    struct SelectionSeries: ConversationSeries {
        let phase: SelectionPhase
        let start: SelectionStart
        let result: SelectionResult?
        let source: SelectionSource
        let outcome: Outcome

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.phase.rawValue, lhs.start.rawValue, lhs.result?.rawValue ?? "", lhs.source.rawValue, lhs.outcome.rawValue)
                < (rhs.phase.rawValue, rhs.start.rawValue, rhs.result?.rawValue ?? "", rhs.source.rawValue, rhs.outcome.rawValue)
        }

        var attributes: [(String, String)] {
            var attrs: [(String, String)] = outcome == .ok ? [] : [("error.type", outcome.rawValue)]
            attrs.append(("primefleet.selection.phase", phase.rawValue))
            if let result { attrs.append(("primefleet.selection.result", result.rawValue)) }
            attrs.append(("primefleet.selection.source", source.rawValue))
            attrs.append(("primefleet.selection.start", start.rawValue))
            return attrs
        }
    }

    struct ConversationHistogramDataPoint<Key: ConversationSeries>: Equatable, Sendable, OTLPHistogramPoint {
        let key: Key
        let count: UInt64
        let sumSeconds: Double
        let bucketCounts: [UInt64]

        var attributes: [(String, String)] { key.attributes }
    }

    struct SlowDataPoint: Equatable, Sendable {
        let key: SlowSeries
        let count: Int64

        var attributes: [(String, String)] { key.attributes }
    }

    struct SidebarSample: Equatable, Sendable {
        let inventory: SidebarInventory
        let timeUnixNano: UInt64
    }

    /// Immutable point-in-time metrics snapshot ready for OTLP encoding.
    public struct Snapshot: Equatable, Sendable {
        public let serviceVersion: String?
        public let startTimeUnixNano: UInt64
        public let timeUnixNano: UInt64
        public let explicitBounds: [Double]
        public let rpcDataPoints: [HistogramDataPoint]
        public let phaseDataPoints: [HistogramDataPoint]
        let sidebarSample: SidebarSample?
        let attachDataPoints: [ConversationHistogramDataPoint<AttachSeries>]
        let selectionDataPoints: [ConversationHistogramDataPoint<SelectionSeries>]
        let slowDataPoints: [SlowDataPoint]

        public var isEmpty: Bool {
            rpcDataPoints.isEmpty && phaseDataPoints.isEmpty && sidebarSample == nil
                && attachDataPoints.isEmpty && selectionDataPoints.isEmpty && slowDataPoints.isEmpty
        }

        /// All daemon RPC and daemon lifecycle points.
        public var allDataPoints: [HistogramDataPoint] {
            rpcDataPoints + phaseDataPoints
        }

        public func dataPoint(
            operation: Operation,
            phase: Phase,
            outcome: Outcome
        ) -> HistogramDataPoint? {
            let list = phase == .rpc ? rpcDataPoints : phaseDataPoints
            return list.first {
                $0.operation == operation && $0.phase == phase && $0.outcome == outcome
            }
        }

        func attachDataPoint(
            phase: AttachPhase, trigger: AttachTrigger, round: ConnectRound? = nil, outcome: Outcome
        ) -> ConversationHistogramDataPoint<AttachSeries>? {
            let key = AttachSeries(phase: phase, trigger: trigger, round: round, outcome: outcome)
            return attachDataPoints.first { $0.key == key }
        }

        func selectionDataPoint(
            phase: SelectionPhase, start: SelectionStart, result: SelectionResult? = nil,
            source: SelectionSource = .none, outcome: Outcome
        ) -> ConversationHistogramDataPoint<SelectionSeries>? {
            let key = SelectionSeries(phase: phase, start: start, result: result, source: source, outcome: outcome)
            return selectionDataPoints.first { $0.key == key }
        }

        func slowDataPoint(phase: AttachPhase, trigger: AttachTrigger) -> SlowDataPoint? {
            let key = SlowSeries(phase: phase, trigger: trigger)
            return slowDataPoints.first { $0.key == key }
        }
    }

    private struct MutableHistogram {
        var count: UInt64 = 0
        var sumSeconds: Double = 0
        var bucketCounts: [UInt64] = Array(repeating: 0, count: DaemonRPCMetrics.explicitBounds.count + 1)

        mutating func observe(_ durationSeconds: Double) {
            let value = durationSeconds.isFinite ? max(0, durationSeconds) : 0
            count += 1
            sumSeconds += value
            let index = DaemonRPCMetrics.bucketIndex(for: value)
            bucketCounts[index] += 1
        }
    }

    public let serviceVersion: String?
    public let startTimeUnixNano: UInt64
    public private(set) var exporter: OTLPMetricsExporter?

    private static let sidebarFreshness: Duration = .seconds(180)

    private let now: @Sendable () -> Date
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var series: [SeriesKey: MutableHistogram] = [:]
    private var attachSeries: [AttachSeries: MutableHistogram] = [:]
    private var selectionSeries: [SelectionSeries: MutableHistogram] = [:]
    private var slowSeries: [SlowSeries: Int64] = [:]
    private var lastSnapshotTimeUnixNano: UInt64
    private var latestSidebarSample: (sample: SidebarSample, observedAt: ContinuousClock.Instant)?
    @MainActor private var lastSidebarObservation: ContinuousClock.Instant?

    /// Creates an in-memory aggregator without any network exporter (used by
    /// unit tests and explicit injection).
    public init(
        serviceVersion: String? = nil,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.serviceVersion = serviceVersion
        self.now = now
        self.monotonicNow = { .now }
        let start = Self.unixNanoseconds(from: now())
        self.startTimeUnixNano = start
        self.lastSnapshotTimeUnixNano = start
        self.exporter = nil
    }

    /// Creates an in-memory aggregator wired to an OTLP/HTTP protobuf exporter
    /// targeting a validated loopback endpoint.
    public init(
        endpoint: OTLPMetricsEndpoint,
        serviceVersion: String? = DaemonRPCMetrics.defaultAppServiceVersion(),
        transport: any OTLPMetricsTransport = URLSessionOTLPTransport(),
        exportInterval: TimeInterval = OTLPMetricsExporter.defaultExportInterval,
        exportTimeout: TimeInterval = OTLPMetricsExporter.defaultExportTimeout,
        now: @escaping @Sendable () -> Date = { Date() },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.serviceVersion = serviceVersion
        self.now = now
        self.monotonicNow = monotonicNow
        let start = Self.unixNanoseconds(from: now())
        self.startTimeUnixNano = start
        self.lastSnapshotTimeUnixNano = start
        self.exporter = nil
        self.exporter = OTLPMetricsExporter(
            endpoint: endpoint,
            transport: transport,
            exportInterval: exportInterval,
            exportTimeout: exportTimeout,
            wallNow: now,
            monotonicNow: monotonicNow,
            snapshotProvider: { [weak self] in
                self?.snapshot() ?? Snapshot(
                    serviceVersion: serviceVersion,
                    startTimeUnixNano: start,
                    timeUnixNano: start,
                    explicitBounds: Self.explicitBounds,
                    rpcDataPoints: [],
                    phaseDataPoints: [],
                    sidebarSample: nil,
                    attachDataPoints: [],
                    selectionDataPoints: [],
                    slowDataPoints: []
                )
            }
        )
    }

    /// Returns a configured `DaemonRPCMetrics` instance only when
    /// `UserDefaults` contains a valid loopback `http` endpoint under
    /// `otlpMetricsEndpoint`. Otherwise returns `nil` (default off: zero
    /// exporter, zero timer, zero network calls).
    public static func makeFromUserDefaults(
        _ defaults: UserDefaults = .standard,
        serviceVersion: String? = DaemonRPCMetrics.defaultAppServiceVersion(),
        makeTransport: () -> any OTLPMetricsTransport = { URLSessionOTLPTransport() },
        exportInterval: TimeInterval = OTLPMetricsExporter.defaultExportInterval,
        exportTimeout: TimeInterval = OTLPMetricsExporter.defaultExportTimeout,
        now: @escaping @Sendable () -> Date = { Date() }
    ) -> DaemonRPCMetrics? {
        guard let raw = defaults.string(forKey: endpointDefaultsKey),
            let endpoint = OTLPMetricsEndpoint.parse(raw)
        else {
            return nil
        }
        return DaemonRPCMetrics(
            endpoint: endpoint,
            serviceVersion: serviceVersion,
            transport: makeTransport(),
            exportInterval: exportInterval,
            exportTimeout: exportTimeout,
            now: now
        )
    }

    /// Reads `CFBundleShortVersionString` only when running inside the bundled
    /// Prime Fleet app (`local.prime-fleet`).
    public static func defaultAppServiceVersion(bundle: Bundle = .main) -> String? {
        guard bundle.bundleIdentifier == "local.prime-fleet" else { return nil }
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
            !version.isEmpty
        else {
            return nil
        }
        return version
    }

    /// Records one completed phase measurement into its cumulative explicit-bucket
    /// histogram. Thread-safe, lock-only, never performs I/O.
    public func record(
        operation: Operation,
        phase: Phase,
        outcome: Outcome,
        started: ContinuousClock.Instant,
        ended: ContinuousClock.Instant = .now
    ) {
        let durationSeconds = Self.elapsedSeconds(from: started, to: ended)
        record(operation: operation, phase: phase, outcome: outcome, durationSeconds: durationSeconds)
    }

    /// Records a measurement with an explicit duration in seconds (used internally
    /// and by unit tests for exact boundary checks).
    func record(
        operation: Operation,
        phase: Phase,
        outcome: Outcome,
        durationSeconds: Double
    ) {
        let key = SeriesKey(operation: operation, phase: phase, outcome: outcome)
        lock.withLock {
            series[key, default: MutableHistogram()].observe(durationSeconds)
        }
    }

    func recordAttach(
        phase: AttachPhase, trigger: AttachTrigger, round: ConnectRound? = nil, outcome: Outcome, seconds: Double
    ) {
        // Wake-open is a selection duration, or an attach slow count, not an attach duration.
        guard phase != .wake, !phase.usesConnectRound || round != nil else { return }
        let key = AttachSeries(phase: phase, trigger: trigger, round: phase.usesConnectRound ? round : nil,
                               outcome: outcome)
        lock.withLock { attachSeries[key, default: MutableHistogram()].observe(seconds) }
    }

    func recordSelection(
        phase: SelectionPhase, start: SelectionStart, result: SelectionResult? = nil,
        source: SelectionSource = .none, outcome: Outcome, seconds: Double
    ) {
        let key = SelectionSeries(phase: phase, start: start, result: phase.isTotal ? result : nil,
                                  source: source, outcome: outcome)
        lock.withLock { selectionSeries[key, default: MutableHistogram()].observe(seconds) }
    }

    func recordSlow(phase: AttachPhase, trigger: AttachTrigger) {
        guard phase != .wake || trigger == .wake else { return }
        let key = SlowSeries(phase: phase, trigger: trigger)
        lock.withLock { slowSeries[key, default: 0] += 1 }
    }

    private static func conversationPoints<Key: ConversationSeries>(
        _ series: [Key: MutableHistogram]
    ) -> [ConversationHistogramDataPoint<Key>] {
        series.sorted { $0.key < $1.key }.map { key, hist in
            ConversationHistogramDataPoint(key: key, count: hist.count, sumSeconds: hist.sumSeconds,
                                           bucketCounts: hist.bucketCounts)
        }
    }

    /// Called only after the main actor applies a successful roster. The export
    /// worker reads the completed batch without calling back to the main actor.
    @MainActor
    func sampleSidebarInventory(_ build: () -> SidebarInventory) {
        guard let exporter else { return }
        let observedAt = monotonicNow()
        if let lastSidebarObservation,
            Self.elapsedSeconds(from: lastSidebarObservation, to: observedAt) < exporter.exportInterval
        {
            return
        }
        let timeUnixNano = Self.unixNanoseconds(from: now())
        let sample = SidebarSample(inventory: build(), timeUnixNano: timeUnixNano)
        lock.withLock { latestSidebarSample = (sample, observedAt) }
        lastSidebarObservation = observedAt
    }

    /// Captures all cumulative histograms and any still-fresh inventory sample.
    public func snapshot() -> Snapshot {
        lock.withLock {
            let rawNow = Self.unixNanoseconds(from: now())
            let timeUnixNano = max(rawNow, startTimeUnixNano, lastSnapshotTimeUnixNano)
            lastSnapshotTimeUnixNano = timeUnixNano

            var rpcPoints: [HistogramDataPoint] = []
            var phasePoints: [HistogramDataPoint] = []
            for (key, hist) in series {
                guard hist.count > 0 else { continue }
                let point = HistogramDataPoint(
                    operation: key.operation,
                    phase: key.phase,
                    outcome: key.outcome,
                    count: hist.count,
                    sumSeconds: hist.sumSeconds,
                    bucketCounts: hist.bucketCounts
                )
                if key.phase == .rpc {
                    rpcPoints.append(point)
                } else {
                    phasePoints.append(point)
                }
            }
            let sortOrder: (HistogramDataPoint, HistogramDataPoint) -> Bool = { lhs, rhs in
                if lhs.phase.rawValue != rhs.phase.rawValue {
                    return lhs.phase.rawValue < rhs.phase.rawValue
                }
                if lhs.operation.rawValue != rhs.operation.rawValue {
                    return lhs.operation.rawValue < rhs.operation.rawValue
                }
                return lhs.outcome.rawValue < rhs.outcome.rawValue
            }
            rpcPoints.sort(by: sortOrder)
            phasePoints.sort(by: sortOrder)

            let sidebarSample = latestSidebarSample.flatMap { latest in
                latest.observedAt.duration(to: monotonicNow()) < Self.sidebarFreshness ? latest.sample : nil
            }
            return Snapshot(
                serviceVersion: serviceVersion,
                startTimeUnixNano: startTimeUnixNano,
                timeUnixNano: timeUnixNano,
                explicitBounds: Self.explicitBounds,
                rpcDataPoints: rpcPoints,
                phaseDataPoints: phasePoints,
                sidebarSample: sidebarSample,
                attachDataPoints: Self.conversationPoints(attachSeries),
                selectionDataPoints: Self.conversationPoints(selectionSeries),
                slowDataPoints: slowSeries.sorted { $0.key < $1.key }.map { SlowDataPoint(key: $0.key, count: $0.value) }
            )
        }
    }

    /// Starts periodic OTLP export if an exporter is configured.
    public func startExporting() {
        exporter?.start()
    }

    /// Stops periodic OTLP export if an exporter is configured.
    public func stopExporting() {
        exporter?.stop()
    }

    /// Quit-path bounded best-effort flush and teardown.
    public func flushAndStopBlocking(
        timeout: TimeInterval = OTLPMetricsExporter.defaultQuitFlushTimeout
    ) {
        exporter?.flushAndStopBlocking(timeout: timeout)
    }

    /// Returns the OTLP upper-inclusive bucket index for `durationSeconds`:
    /// bucket `i` holds `(bounds[i-1], bounds[i]]`, and bucket `bounds.count`
    /// holds `(bounds.last, +Inf)`.
    static func bucketIndex(for durationSeconds: Double) -> Int {
        for (index, bound) in explicitBounds.enumerated() where durationSeconds <= bound {
            return index
        }
        return explicitBounds.count
    }

    static func elapsedSeconds(
        from started: ContinuousClock.Instant,
        to ended: ContinuousClock.Instant
    ) -> Double {
        let parts = started.duration(to: ended).components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1_000_000_000_000_000_000
        guard seconds.isFinite else { return 0 }
        return max(0, seconds)
    }

    static func unixNanoseconds(from date: Date) -> UInt64 {
        let interval = date.timeIntervalSince1970
        guard interval.isFinite, interval > 0 else { return 0 }
        let wholeSeconds = floor(interval)
        let fracSeconds = interval - wholeSeconds
        let secU64 = UInt64(wholeSeconds)
        let nanoU64 = UInt64((fracSeconds * 1_000_000_000).rounded())
        let (prod, overflow1) = secU64.multipliedReportingOverflow(by: 1_000_000_000)
        if overflow1 { return UInt64.max }
        let (sum, overflow2) = prod.addingReportingOverflow(nanoU64)
        return overflow2 ? UInt64.max : sum
    }
}
