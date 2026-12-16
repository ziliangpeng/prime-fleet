import CFNetwork
import Foundation

/// Validated HTTP endpoint. Connection addresses are always numeric loopback.
public struct OTLPMetricsEndpoint: Equatable, Sendable {
    public let url: URL

    private init(url: URL) {
        self.url = url
    }

    public static func parse(_ raw: String) -> OTLPMetricsEndpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F }),
            var components = URLComponents(string: trimmed, encodingInvalidCharacters: false),
            components.scheme?.lowercased() == "http",
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil,
            let rawHost = components.percentEncodedHost?.lowercased(),
            let hostRange = components.rangeOfHost
        else { return nil }
        if trimmed[hostRange.upperBound...].hasPrefix(":") {
            guard let port = components.port, (1...65535).contains(port) else { return nil }
        }
        let host: String
        switch rawHost {
        case "localhost", "127.0.0.1": host = "127.0.0.1"
        case "[::1]": host = rawHost
        default: return nil
        }
        components.scheme = "http"
        components.percentEncodedHost = host
        components.port = components.port
        guard let url = components.url else { return nil }
        return OTLPMetricsEndpoint(url: url)
    }
}

/// Raw HTTP response returned by `OTLPMetricsTransport`.
public struct OTLPHTTPResponse: Equatable, Sendable {
    public let statusCode: Int
    public let contentType: String?
    public let retryAfter: String?
    public let body: Data

    public init(
        statusCode: Int,
        contentType: String? = nil,
        retryAfter: String? = nil,
        body: Data = Data()
    ) {
        self.statusCode = statusCode
        self.contentType = contentType
        self.retryAfter = retryAfter
        self.body = body
    }
}

/// Pluggable HTTP transport for OTLP/HTTP protobuf exports.
public protocol OTLPMetricsTransport: Sendable {
    /// Start the POST before returning, without waiting for the response.
    /// The returned operation waits for the result and handles cancellation.
    func startPost(
        body: Data,
        to endpoint: OTLPMetricsEndpoint,
        timeout: TimeInterval
    ) -> @Sendable () async throws -> OTLPHTTPResponse
}

public extension OTLPMetricsTransport {
    func post(body: Data, to endpoint: OTLPMetricsEndpoint, timeout: TimeInterval) async throws -> OTLPHTTPResponse {
        try Task.checkCancellation()
        let result = startPost(body: body, to: endpoint, timeout: timeout)
        return try await result()
    }
}

/// Hardened ephemeral `URLSession` transport: no cookies, no cache, no
/// credentials, proxies explicitly disabled, and HTTP redirects refused.
public final class URLSessionOTLPTransport: OTLPMetricsTransport, @unchecked Sendable {
    enum TransportError: Error, Equatable {
        case nonHTTPResponse
        case timedOut
        case responseTooLarge
    }

    private final class SessionDelegate: NSObject, URLSessionDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }

    // All callbacks for a request run on the session's serial delegate queue.
    private final class RequestDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let result: AsyncThrowingStream<OTLPHTTPResponse, any Error>.Continuation
        private var response: HTTPURLResponse?
        private var body = Data()
        private var earlyResult: Result<OTLPHTTPResponse, any Error>?

        init(result: AsyncThrowingStream<OTLPHTTPResponse, any Error>.Continuation) {
            self.result = result
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            // Rejection lets URLSession replay the unauthenticated POST. Cancel
            // instead and retain only the status of the response that caused it.
            if let status = (challenge.failureResponse as? HTTPURLResponse)?.statusCode {
                earlyResult = .success(OTLPHTTPResponse(statusCode: status))
            }
            completionHandler(.cancelAuthenticationChallenge, nil)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                earlyResult = .failure(TransportError.nonHTTPResponse)
                completionHandler(.cancel)
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                earlyResult = .success(OTLPHTTPResponse(
                    statusCode: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After")
                ))
                completionHandler(.cancel)
                return
            }
            guard http.expectedContentLength <= Int64(OTLPMetricsEncoder.maxResponseBytes) else {
                earlyResult = .failure(TransportError.responseTooLarge)
                completionHandler(.cancel)
                return
            }
            self.response = http
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard data.count <= OTLPMetricsEncoder.maxResponseBytes - body.count else {
                earlyResult = .failure(TransportError.responseTooLarge)
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let earlyResult {
                switch earlyResult {
                case let .success(response): finish(response)
                case let .failure(error): result.finish(throwing: error)
                }
            } else if let error {
                result.finish(throwing: (error as? URLError)?.code == .timedOut ? TransportError.timedOut : error)
            } else if let response {
                finish(OTLPHTTPResponse(
                    statusCode: response.statusCode,
                    contentType: response.value(forHTTPHeaderField: "Content-Type"),
                    body: body
                ))
            } else {
                result.finish(throwing: TransportError.nonHTTPResponse)
            }
        }

        private func finish(_ response: OTLPHTTPResponse) {
            result.yield(response)
            result.finish()
        }
    }

    private let session: URLSession

    var sessionConfiguration: URLSessionConfiguration {
        session.configuration
    }

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        // Explicitly disable all system/environment HTTP, HTTPS, SOCKS, PAC, and WPAD proxies.
        config.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesSOCKSEnable as String: 0,
            kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0,
        ]
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = OTLPMetricsExporter.defaultExportTimeout

        self.session = URLSession(configuration: config, delegate: SessionDelegate(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func startPost(
        body: Data,
        to endpoint: OTLPMetricsEndpoint,
        timeout: TimeInterval
    ) -> @Sendable () async throws -> OTLPHTTPResponse {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Accept")
        request.httpBody = body

        let deadline = ContinuousClock.now.advanced(by: .seconds(min(timeout, OTLPMetricsExporter.defaultExportTimeout)))
        let (responses, result) = AsyncThrowingStream<OTLPHTTPResponse, any Error>.makeStream()
        let task = session.dataTask(with: request)
        task.delegate = RequestDelegate(result: result)
        task.resume()

        return {
            defer { task.cancel() }
            return try await withThrowingTaskGroup(of: OTLPHTTPResponse.self) { group in
                group.addTask {
                    var iterator = responses.makeAsyncIterator()
                    guard let response = try await iterator.next() else { throw CancellationError() }
                    return response
                }
                group.addTask {
                    try await ContinuousClock().sleep(until: deadline)
                    throw TransportError.timedOut
                }
                defer { group.cancelAll() }
                guard let response = try await group.next() else { throw CancellationError() }
                return response
            }
        }
    }
}

/// Classification of one OTLP export attempt.
public enum OTLPExportOutcome: Equatable, Sendable {
    case skippedEmpty
    case skippedInFlight
    case skippedBackoff
    case skippedCancelled
    case success
    case partialSuccess(rejectedDataPoints: Int64)
    case malformedSuccessResponse
    case retryableHTTPStatus(Int, retryAfter: TimeInterval?)
    case nonRetryableHTTPStatus(Int)
    case transportError
}

/// Periodic, single-flight, non-blocking OTLP/HTTP protobuf exporter for
/// cumulative `DaemonRPCMetrics` snapshots.
///
/// Backpressure & failure handling design:
/// - At most one export request is in flight; overlapping ticks are skipped.
/// - Rejected requests are never replayed or queued: each allowed periodic tick
///   builds and exports a fresh cumulative snapshot at the current timestamp.
/// - OTLP/HTTP retryable status codes (429, 502, 503, 504) honor `Retry-After`
///   (delta-seconds and HTTP-date) and apply bounded exponential backoff before
///   the next fresh cumulative snapshot.
/// - Non-retryable 3xx/4xx/5xx (including 400, 408, 413, 415, 500) and HTTP 2xx
///   `partial_success` responses are never retried; the rejected request is dropped
///   immediately, and future ticks only emit fresh cumulative snapshots.
public final class OTLPMetricsExporter: @unchecked Sendable {
    public static let defaultExportInterval: TimeInterval = 60.0
    public static let defaultExportTimeout: TimeInterval = 10.0
    public static let defaultQuitFlushTimeout: TimeInterval = 0.25
    static let maxRetryAfterSeconds: TimeInterval = 3600.0
    static let maxBackoffMultiplier: Double = 4.0
    /// OTLP/HTTP specification retryable HTTP status codes (429, 502, 503, 504).
    static let retryableStatusCodes: Set<Int> = [429, 502, 503, 504]

    public struct Stats: Equatable, Sendable {
        public var attempts: Int = 0
        public var successes: Int = 0
        public var partialSuccesses: Int = 0
        public var malformedSuccessResponses: Int = 0
        public var retryableFailures: Int = 0
        public var nonRetryableFailures: Int = 0
        public var transportErrors: Int = 0
        public var skippedEmpty: Int = 0
        public var skippedInFlight: Int = 0
        public var skippedBackoff: Int = 0
        public var lastOutcome: OTLPExportOutcome?
    }

    public let endpoint: OTLPMetricsEndpoint
    public let exportInterval: TimeInterval
    public let exportTimeout: TimeInterval

    private let transport: any OTLPMetricsTransport
    private let snapshotProvider: @Sendable () -> DaemonRPCMetrics.Snapshot
    private let wallNow: @Sendable () -> Date
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private let queue = DispatchQueue(label: "PrimeFleet.otlp-metrics-exporter", qos: .utility)

    private let lock = NSLock()
    private var periodicTimer: (generation: UUID, source: DispatchSourceTimer)?

    var periodicGeneration: UUID? {
        lock.withLock { periodicTimer?.generation }
    }
    private struct Reservation: Equatable, Sendable {
        let id = UUID()
        let generation: UUID?
    }

    private enum Attempt {
        case preparing(Reservation)
        case posting
    }

    private var attempt: Attempt?
    private var inFlightWaiters: [DispatchSemaphore] = []
    private var consecutiveRetryableFailures = 0
    private var nextAllowedExportAt: ContinuousClock.Instant?

    private var isCoolingDownLocked: Bool {
        guard let nextAllowedExportAt else { return false }
        return monotonicNow() < nextAllowedExportAt
    }

    private var _stats = Stats()

    public var stats: Stats {
        lock.withLock { _stats }
    }

    public init(
        endpoint: OTLPMetricsEndpoint,
        transport: any OTLPMetricsTransport = URLSessionOTLPTransport(),
        exportInterval: TimeInterval = OTLPMetricsExporter.defaultExportInterval,
        exportTimeout: TimeInterval = OTLPMetricsExporter.defaultExportTimeout,
        wallNow: @escaping @Sendable () -> Date = { Date() },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        snapshotProvider: @escaping @Sendable () -> DaemonRPCMetrics.Snapshot
    ) {
        self.endpoint = endpoint
        self.transport = transport
        self.exportInterval = max(0.05, exportInterval)
        self.exportTimeout = max(0.05, exportTimeout)
        self.wallNow = wallNow
        self.monotonicNow = monotonicNow
        self.snapshotProvider = snapshotProvider
    }

    deinit {
        stop()
    }

    /// Starts periodic exports on a background utility queue. Idempotent.
    public func start() {
        lock.withLock {
            guard periodicTimer == nil else { return }
            let generation = UUID()
            let source = DispatchSource.makeTimerSource(queue: queue)
            let intervalNanos = UInt64(exportInterval * 1_000_000_000)
            let leewayNanos = min(intervalNanos / 10, 1_000_000_000)
            source.schedule(
                deadline: .now() + .nanoseconds(Int(clamping: intervalNanos)),
                repeating: .nanoseconds(Int(clamping: intervalNanos)),
                leeway: .nanoseconds(Int(clamping: leewayNanos))
            )
            source.setEventHandler { [weak self] in
                Task.detached(priority: .utility) { [weak self] in
                    await self?.exportPeriodicTick(generation: generation)
                }
            }
            periodicTimer = (generation, source)
            source.resume()
        }
    }

    /// Stops periodic exports. A POST already started may finish.
    public func stop() {
        lock.withLock { stopPeriodicLocked() }
    }

    private func stopPeriodicLocked() {
        periodicTimer?.source.cancel()
        periodicTimer = nil
        if case let .preparing(reservation) = attempt, reservation.generation != nil {
            attempt = nil
        }
    }

    func exportPeriodicTick(generation: UUID) async {
        let decision: StartDecision? = lock.withLock {
            guard periodicTimer?.generation == generation else { return nil }
            return reserveExportLocked(generation: generation)
        }
        if case let .proceed(reservation) = decision {
            _ = await sendReserved(reservation, timeout: exportTimeout)
        }
    }

    private enum StartDecision {
        case proceed(Reservation)
        case skip(OTLPExportOutcome)
    }

    private func reserveExportLocked(generation: UUID? = nil) -> StartDecision {
        if attempt != nil {
            _stats.skippedInFlight += 1
            _stats.lastOutcome = .skippedInFlight
            return .skip(.skippedInFlight)
        }
        if isCoolingDownLocked {
            _stats.skippedBackoff += 1
            _stats.lastOutcome = .skippedBackoff
            return .skip(.skippedBackoff)
        }
        let reservation = Reservation(generation: generation)
        attempt = .preparing(reservation)
        return .proceed(reservation)
    }

    /// Performs a single non-overlapping export attempt of the current snapshot.
    @discardableResult
    public func exportNow(timeout: TimeInterval? = nil) async -> OTLPExportOutcome {
        switch lock.withLock({ reserveExportLocked() }) {
        case let .proceed(reservation): await sendReserved(reservation, timeout: timeout ?? exportTimeout)
        case let .skip(outcome): outcome
        }
    }

    private enum Handoff {
        case start(@Sendable () async throws -> OTLPHTTPResponse)
        case empty
        case cancelled
    }

    private func sendReserved(_ reservation: Reservation, timeout: TimeInterval) async -> OTLPExportOutcome {
        let snapshot = snapshotProvider()
        let payload = snapshot.isEmpty ? nil : OTLPMetricsEncoder.encode(snapshot)
        let handoff: Handoff = lock.withLock {
            guard case let .preparing(current) = attempt, current == reservation else { return .cancelled }
            guard !Task.isCancelled,
                  reservation.generation == nil || reservation.generation == periodicTimer?.generation
            else {
                finishAttemptLocked()
                return .cancelled
            }
            guard let payload else {
                _stats.skippedEmpty += 1
                _stats.lastOutcome = .skippedEmpty
                finishAttemptLocked()
                return .empty
            }
            // Validation and starting the POST are one operation relative to stop().
            let result = transport.startPost(body: payload, to: endpoint, timeout: max(0.05, timeout))
            attempt = .posting
            _stats.attempts += 1
            return .start(result)
        }
        switch handoff {
        case .cancelled:
            return .skippedCancelled
        case .empty:
            return .skippedEmpty
        case let .start(result):
            let outcome: OTLPExportOutcome
            do {
                outcome = classifyResponse(try await result())
            } catch URLSessionOTLPTransport.TransportError.responseTooLarge {
                outcome = .malformedSuccessResponse
            } catch {
                outcome = .transportError
            }
            lock.withLock {
                applyOutcomeLocked(outcome)
                finishAttemptLocked()
            }
            return outcome
        }
    }

    private func finishAttemptLocked() {
        attempt = nil
        for waiter in inFlightWaiters { waiter.signal() }
        inFlightWaiters.removeAll()
    }

    /// Invalidate periodic ticks and wait for an active POST or one final export.
    public func flushAndStopBlocking(
        timeout: TimeInterval = OTLPMetricsExporter.defaultQuitFlushTimeout
    ) {
        let bound = max(0.01, timeout)
        let deadline = DispatchTime.now() + bound

        enum FlushAction {
            case noop
            case waitInFlight(DispatchSemaphore)
            case sendNow(Reservation)
        }

        let action: FlushAction = lock.withLock {
            stopPeriodicLocked()
            if attempt != nil {
                let sem = DispatchSemaphore(value: 0)
                inFlightWaiters.append(sem)
                return .waitInFlight(sem)
            }
            guard case let .proceed(reservation) = reserveExportLocked() else { return .noop }
            return .sendNow(reservation)
        }

        switch action {
        case .noop:
            return
        case let .waitInFlight(sem):
            _ = sem.wait(timeout: deadline)
        case let .sendNow(reservation):
            let sem = DispatchSemaphore(value: 0)
            let task = Task.detached(priority: .utility) { [weak self] in
                _ = await self?.sendReserved(reservation, timeout: bound)
                sem.signal()
            }
            if sem.wait(timeout: deadline) == .timedOut {
                task.cancel()
            }
        }
    }

    // MARK: - Response classification & Retry-After parsing

    private func classifyResponse(_ response: OTLPHTTPResponse) -> OTLPExportOutcome {
        if (200..<300).contains(response.statusCode) {
            if response.body.isEmpty {
                return .success
            }
            if let contentType = response.contentType, !Self.isProtobufContentType(contentType) {
                return .malformedSuccessResponse
            }
            do {
                let partial = try OTLPMetricsEncoder.decodeExportResponse(response.body)
                if partial.hasPartialSuccess {
                    return .partialSuccess(rejectedDataPoints: partial.rejectedDataPoints)
                }
                return .success
            } catch {
                return .malformedSuccessResponse
            }
        }
        if Self.retryableStatusCodes.contains(response.statusCode) {
            let retryAfter = parseRetryAfter(response.retryAfter)
            return .retryableHTTPStatus(response.statusCode, retryAfter: retryAfter)
        }
        return .nonRetryableHTTPStatus(response.statusCode)
    }

    private func applyOutcomeLocked(_ outcome: OTLPExportOutcome) {
        _stats.lastOutcome = outcome
        switch outcome {
        case .success:
            _stats.successes += 1
            consecutiveRetryableFailures = 0
            nextAllowedExportAt = nil
        case .partialSuccess:
            _stats.partialSuccesses += 1
            // Per OTLP spec, partial success is NOT retried and resets retry backoff.
            consecutiveRetryableFailures = 0
            nextAllowedExportAt = nil
        case .malformedSuccessResponse:
            _stats.malformedSuccessResponses += 1
            // HTTP 2xx is never retried.
            consecutiveRetryableFailures = 0
            nextAllowedExportAt = nil
        case let .retryableHTTPStatus(_, retryAfter):
            _stats.retryableFailures += 1
            consecutiveRetryableFailures += 1
            let backoff = backoffDelay(consecutiveFailures: consecutiveRetryableFailures)
            let delay = max(retryAfter ?? 0, backoff)
            beginCooldownLocked(for: delay)
        case .transportError:
            _stats.transportErrors += 1
            consecutiveRetryableFailures += 1
            let backoff = backoffDelay(consecutiveFailures: consecutiveRetryableFailures)
            beginCooldownLocked(for: backoff)
        case .nonRetryableHTTPStatus:
            _stats.nonRetryableFailures += 1
            // Non-retryable errors do not retry the dropped payload and do not
            // enter Retry-After retry backoff; the next regular tick sends fresh state.
            consecutiveRetryableFailures = 0
            nextAllowedExportAt = nil
        case .skippedEmpty, .skippedInFlight, .skippedBackoff, .skippedCancelled:
            break
        }
    }

    private func beginCooldownLocked(for delay: TimeInterval) {
        nextAllowedExportAt = delay > 0 ? monotonicNow().advanced(by: .seconds(delay)) : nil
    }

    private func backoffDelay(consecutiveFailures: Int) -> TimeInterval {
        // First retryable failure attempts again on the next regular interval;
        // repeated consecutive failures apply capped exponential backoff.
        guard consecutiveFailures >= 2 else { return 0 }
        let exponent = min(consecutiveFailures - 1, 4)
        let multiplier = min(pow(2.0, Double(exponent)), Self.maxBackoffMultiplier)
        return exportInterval * multiplier
    }

    static func isProtobufContentType(_ header: String) -> Bool {
        let mediaType = header
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return mediaType == "application/x-protobuf"
    }

    /// Parses RFC 9110 `Retry-After` as either non-negative delta-seconds or an
    /// HTTP-date (IMF-fixdate, RFC 850, or asctime).
    private func parseRetryAfter(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
            let seconds = TimeInterval(trimmed)
        {
            return min(max(0, seconds), Self.maxRetryAfterSeconds)
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss 'GMT'",
            "EEEE, dd-MMM-yy HH:mm:ss 'GMT'",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                let delta = date.timeIntervalSince(wallNow())
                return min(max(0, delta), Self.maxRetryAfterSeconds)
            }
        }
        return nil
    }
}
