import CFNetwork
import Foundation
import os
import Testing
@testable import FleetCore

#if canImport(Darwin)
import Darwin
#endif

// MARK: - Test helpers

/// Closes the client connection immediately after accept without sending hello.
private final class ImmediateCloseDaemon: FakeSocketDaemon, @unchecked Sendable {
    init() throws { try super.init(pathPrefix: "pf-metrics-close") }
    override func helloLine() -> String { "" }
    override func afterGreeting(fd: Int32) {
        shutdown(fd, Int32(SHUT_RDWR))
    }
}

/// Sends an unknown protocol name in daemon_hello.
private final class WrongProtocolDaemon: FakeSocketDaemon, @unchecked Sendable {
    init() throws { try super.init(pathPrefix: "pf-metrics-proto") }
    override func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"wrong.protocol","version":7}}"# + "\n"
    }
}

/// Greets normally, then supports configurable behaviors per command for
/// testing timeout, mid-RPC disconnect, and attach snapshot failures/timeouts.
private final class SyntheticMetricsDaemon: FakeSocketDaemon, @unchecked Sendable {
    enum Behavior: Sendable {
        case ignore
        case closeOnCommand
        case attachStreamHang
        case attachStreamDisconnect
        case attachStreamFail
        case attachInline
    }

    private let behavior: Behavior

    init(behavior: Behavior) throws {
        self.behavior = behavior
        try super.init(pathPrefix: "pf-metrics-syn")
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            let type = envelope["command"]?["type"]?.stringValue
        else { return }

        switch behavior {
        case .ignore:
            return
        case .closeOnCommand:
            shutdown(fd, Int32(SHUT_RDWR))
        case .attachStreamHang:
            guard type == "attach" else { return }
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-1","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"},"messages":[]},"snapshotStream":{"id":"snap-hang","messageCount":1}}}"# + "\n"
            )
        case .attachStreamDisconnect:
            guard type == "attach" else { return }
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-1","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"},"messages":[]},"snapshotStream":{"id":"snap-drop","messageCount":1}}}"# + "\n"
            )
            Thread.sleep(forTimeInterval: 0.05)
            shutdown(fd, Int32(SHUT_RDWR))
        case .attachStreamFail:
            guard type == "attach" else { return }
            let combined = [
                #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-1","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"},"messages":[]},"snapshotStream":{"id":"snap-fail","messageCount":1}}}"#,
                #"{"type":"session_snapshot_failed","activeSessionId":"fake-1","snapshotId":"snap-fail","error":"secret-error-text-must-not-leak"}"#,
            ].joined(separator: "\n") + "\n"
            writeAll(fd, combined)
        case .attachInline:
            guard type == "attach" else { return }
            writeAll(
                fd,
                #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":{"activeSessionId":"fake-1","snapshot":{"state":{"sessionFile":"/tmp/fake-1.jsonl"},"messages":[{"role":"user","content":"secret-inline-payload"}]},"lastEventSequence":1}}"# + "\n"
            )
        }
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var monotonic = ContinuousClock.now

    init(_ start: Date) {
        self.current = start
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func set(_ date: Date) {
        lock.withLock { current = date }
    }

    func monotonicNow() -> ContinuousClock.Instant {
        lock.withLock { monotonic }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
            monotonic = monotonic.advanced(by: .seconds(seconds))
        }
    }

    func advanceMonotonic(by seconds: TimeInterval) {
        lock.withLock { monotonic = monotonic.advanced(by: .seconds(seconds)) }
    }
}

private final class StubOTLPTransport: OTLPMetricsTransport, @unchecked Sendable {
    enum StubError: Error {
        case connectionRefused
    }

    struct CapturedRequest: Sendable {
        let body: Data
        let endpoint: URL
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private var _requests: [CapturedRequest] = []
    private var _activeCount = 0
    private var _maxConcurrent = 0
    private let handler: @Sendable (Int, CapturedRequest) async throws -> OTLPHTTPResponse

    init(
        handler: @escaping @Sendable (Int, CapturedRequest) async throws -> OTLPHTTPResponse
    ) {
        self.handler = handler
    }

    var requests: [CapturedRequest] { lock.withLock { _requests } }
    var maxConcurrent: Int { lock.withLock { _maxConcurrent } }

    func startPost(
        body: Data, to endpoint: OTLPMetricsEndpoint, timeout: TimeInterval
    ) -> @Sendable () async throws -> OTLPHTTPResponse {
        let req = CapturedRequest(body: body, endpoint: endpoint.url, timeout: timeout)
        let attemptIndex: Int = lock.withLock {
            _requests.append(req)
            _activeCount += 1
            if _activeCount > _maxConcurrent { _maxConcurrent = _activeCount }
            return _requests.count - 1
        }
        return { [self] in
            defer { lock.withLock { _activeCount -= 1 } }
            return try await handler(attemptIndex, req)
        }
    }
}

/// Builds a protobuf `ExportMetricsServiceResponse` with `partial_success`
/// (field 1 -> field 1 varint `rejected_data_points`, field 2 string `error_message`).
private func encodeExportResponse(
    rejectedDataPoints: Int64,
    errorMessage: String,
    includeUnknownField: Bool = false
) -> Data {
    func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v))
    }

    var partial = Data()
    if rejectedDataPoints != 0 {
        partial.append(0x08) // field 1, varint
        appendVarint(UInt64(bitPattern: rejectedDataPoints), to: &partial)
    }
    if !errorMessage.isEmpty {
        let utf8 = Data(errorMessage.utf8)
        partial.append(0x12) // field 2, len
        appendVarint(UInt64(utf8.count), to: &partial)
        partial.append(utf8)
    }
    if includeUnknownField {
        partial.append(0x18) // unknown field 3, varint
        appendVarint(42, to: &partial)
    }

    var response = Data()
    if includeUnknownField {
        response.append(0x2D) // unknown field 5, fixed32
        response.append(contentsOf: [1, 2, 3, 4])
    }
    response.append(0x0A) // field 1, len
    appendVarint(UInt64(partial.count), to: &response)
    response.append(partial)
    return response
}

/// Minimal in-process POSIX loopback HTTP/1.1 server for testing real
/// `URLSessionOTLPTransport` behavior (headers, body, no-redirect).
private final class LoopbackHTTPTestServer: @unchecked Sendable {
    struct ReceivedRequest: Sendable {
        let requestLine: String
        let headers: [String: String]
        let body: Data
    }

    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var _requests: [ReceivedRequest] = []
    private let responseStatus: String
    private let responseHeaders: [(String, String)]
    private let responseBody: Data
    private let chunked: Bool
    private let byteDelay: TimeInterval

    let port: UInt16

    var requests: [ReceivedRequest] { lock.withLock { _requests } }

    init(
        status: String = "200 OK",
        headers: [(String, String)] = [("Content-Type", "application/x-protobuf")],
        body: Data = Data(),
        chunked: Bool = false,
        byteDelay: TimeInterval = 0
    ) throws {
        self.responseStatus = status
        self.responseHeaders = headers
        self.responseBody = body
        self.chunked = chunked
        self.byteDelay = byteDelay

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        guard listen(fd, 8) == 0 else {
            close(fd)
            throw POSIXError(.EIO)
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &boundLen)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        let worker = Thread { self.serveLoop() }
        worker.name = "pf-otlp-test-http"
        worker.start()
    }

    func stop() {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            // Wake accept without closing its fd from a second thread.
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private func serveLoop() {
        defer { close(listenFD) }
        while !lock.withLock({ stopped }) {
            let clientFD = accept(listenFD, nil, nil)
            if clientFD < 0 { continue }
            if !lock.withLock({ stopped }) {
                var yes: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                handleClient(clientFD)
            }
            close(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        var contentLength = 0

        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if headerEnd == nil, let range = buffer.range(of: separator) {
                headerEnd = range
                let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                for line in headerText.components(separatedBy: "\r\n").dropFirst() {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2 && parts[0].lowercased() == "content-length" {
                        contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let range = headerEnd, buffer.count - range.upperBound >= contentLength {
                break
            }
        }

        if let range = headerEnd {
            let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
            let lines = headerText.components(separatedBy: "\r\n")
            let requestLine = lines.first ?? ""
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                if parts.count == 2 {
                    headers[parts[0].trimmingCharacters(in: .whitespaces).lowercased()] =
                        parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
            let bodyStart = range.upperBound
            let bodyEnd = min(buffer.count, bodyStart + contentLength)
            let body = Data(buffer[bodyStart..<bodyEnd])
            lock.withLock {
                _requests.append(ReceivedRequest(requestLine: requestLine, headers: headers, body: body))
            }
        }

        var reply = "HTTP/1.1 \(responseStatus)\r\n"
        for (k, v) in responseHeaders {
            reply += "\(k): \(v)\r\n"
        }
        reply += chunked ? "Transfer-Encoding: chunked\r\n" : "Content-Length: \(responseBody.count)\r\n"
        reply += "Connection: close\r\n\r\n"
        guard write(Data(reply.utf8), fd) else { return }
        if chunked {
            if !responseBody.isEmpty {
                var chunk = Data("\(String(responseBody.count, radix: 16))\r\n".utf8)
                chunk.append(responseBody)
                chunk.append(Data("\r\n".utf8))
                guard write(chunk, fd) else { return }
            }
            _ = write(Data("0\r\n\r\n".utf8), fd)
        } else if byteDelay > 0 {
            for byte in responseBody {
                guard write(Data([byte]), fd) else { return }
                Thread.sleep(forTimeInterval: byteDelay)
            }
        } else {
            _ = write(responseBody, fd)
        }
    }

    private func write(_ bytes: Data, _ fd: Int32) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return bytes.isEmpty }
            var sent = 0
            while sent < raw.count {
                let wrote = send(fd, base.advanced(by: sent), raw.count - sent, 0)
                guard wrote > 0 else { return false }
                sent += wrote
            }
            return true
        }
    }
}

// MARK: - Instrumented callsite tests (DaemonClient / DaemonDiscovery)

@Test func rpcMetricsRecordsSuccessesRefusalsAndContentFreeOTLPPayload() async throws {
    let server = try FakeDaemonServer()
    defer { server.stop() }

    let metrics = DaemonRPCMetrics(serviceVersion: "0.1.0")
    let client = DaemonClient(
        socketPath: server.socketPath,
        clientId: "prime-fleet-test-client",
        metrics: metrics
    )
    try client.connect(timeout: 5)
    defer { client.disconnect() }

    _ = try await client.listSessions(all: true)
    _ = try await client.attach(activeSessionId: "fake-1")
    _ = try await client.prompt(
        activeSessionId: "fake-session-id-secret",
        message: "SUPER_SECRET_USER_PAYLOAD_TEXT"
    )
    do {
        try await client.kill(activeSessionId: "missing-session-id-secret")
        Issue.record("expected daemonRefusal")
    } catch DaemonClient.ClientError.daemonRefusal {}
    try await client.detach(activeSessionId: "fake-session-id-secret")

    let snap = metrics.snapshot()
    #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .attach, phase: .attachSnapshot, outcome: .ok)?.count == 1)
    #expect(snap.phaseDataPoints.count == 3)

    #expect(snap.dataPoint(operation: .list, phase: .rpc, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .attach, phase: .rpc, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .prompt, phase: .rpc, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .kill, phase: .rpc, outcome: .daemonRefusal)?.count == 1)
    #expect(snap.dataPoint(operation: .detach, phase: .rpc, outcome: .ok)?.count == 1)
    #expect(snap.rpcDataPoints.count == 5)

    // Verify attribute allowlist & error.type omission on success.
    let allowedRPCKeys: Set<String> = ["rpc.system.name", "rpc.method", "error.type"]
    let allowedPhaseKeys: Set<String> = [
        "primefleet.daemon.phase",
        "primefleet.daemon.operation",
        "error.type",
    ]
    let validOperations = Set(DaemonRPCMetrics.Operation.allCases.map(\.rawValue))
    let validPhases = Set(DaemonRPCMetrics.Phase.allCases.map(\.rawValue))
    let validErrorOutcomes = Set(
        DaemonRPCMetrics.Outcome.allCases.filter { $0 != .ok }.map(\.rawValue)
    )

    for point in snap.rpcDataPoints {
        #expect(point.bucketCounts.reduce(0, +) == point.count)
        #expect(point.sumSeconds >= 0 && point.sumSeconds.isFinite)
        let dict = Dictionary(uniqueKeysWithValues: point.attributes)
        #expect(Set(dict.keys).isSubset(of: allowedRPCKeys))
        #expect(dict["rpc.system.name"] == "prime_agent_daemon")
        #expect(validOperations.contains(dict["rpc.method"] ?? ""))
        if point.outcome == .ok {
            #expect(dict["error.type"] == nil)
        } else {
            #expect(validErrorOutcomes.contains(dict["error.type"] ?? ""))
        }
    }
    for point in snap.phaseDataPoints {
        #expect(point.bucketCounts.reduce(0, +) == point.count)
        #expect(point.sumSeconds >= 0 && point.sumSeconds.isFinite)
        let dict = Dictionary(uniqueKeysWithValues: point.attributes)
        #expect(Set(dict.keys).isSubset(of: allowedPhaseKeys))
        #expect(validPhases.contains(dict["primefleet.daemon.phase"] ?? ""))
        #expect(validOperations.contains(dict["primefleet.daemon.operation"] ?? ""))
        if point.outcome == .ok {
            #expect(dict["error.type"] == nil)
        } else {
            #expect(validErrorOutcomes.contains(dict["error.type"] ?? ""))
        }
    }

    // Encoded protobuf payload must contain zero secrets, IDs, paths, or forbidden resource keys.
    let payload = OTLPMetricsEncoder.encode(snap)
    #expect(!payload.isEmpty)
    for forbidden in [
        "SUPER_SECRET_USER_PAYLOAD_TEXT",
        "fake-1",
        "fake-session-id-secret",
        "missing-session-id-secret",
        "no such session",
        server.socketPath,
        "prime-fleet-test-client",
        "service.instance.id",
        "server.address",
    ] {
        #expect(
            payload.range(of: Data(forbidden.utf8)) == nil,
            "encoded OTLP payload leaked forbidden string: \(forbidden)"
        )
    }
    let uuidRegex = try NSRegularExpression(
        pattern: #"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#
    )
    let requestIdRegex = try NSRegularExpression(pattern: #"daemon_\d+"#)
    let ascii = String(decoding: payload, as: UTF8.self)
    let asciiRange = NSRange(ascii.startIndex..., in: ascii)
    #expect(uuidRegex.firstMatch(in: ascii, range: asciiRange) == nil)
    #expect(requestIdRegex.firstMatch(in: ascii, range: asciiRange) == nil)
}

@Test func rpcMetricsRecordsInlineAttachSnapshotSuccess() async throws {
    let server = try SyntheticMetricsDaemon(behavior: .attachInline)
    defer { server.stop() }

    let metrics = DaemonRPCMetrics()
    let client = DaemonClient(socketPath: server.socketPath, metrics: metrics)
    try client.connect(timeout: 5)
    defer { client.disconnect() }

    let snapshot = try await client.attach(activeSessionId: "fake-1")
    #expect(snapshot.messages.count == 1)

    let snap = metrics.snapshot()
    #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .attach, phase: .rpc, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .attach, phase: .attachSnapshot, outcome: .ok)?.count == 1)
    let encoded = OTLPMetricsEncoder.encode(snap)
    #expect(encoded.range(of: Data("secret-inline-payload".utf8)) == nil)
}

@Test func rpcMetricsRecordsConnectAndHandshakeFailures() async throws {
    let metrics = DaemonRPCMetrics()

    let deadClient = DaemonClient(
        socketPath: "/tmp/pf-metrics-missing-\(UUID().uuidString).sock",
        metrics: metrics
    )
    do {
        try deadClient.connect(timeout: 1)
        Issue.record("expected connectFailed")
    } catch DaemonClient.ClientError.connectFailed {}

    let silent = try SilentDaemon()
    defer { silent.stop() }
    let timeoutClient = DaemonClient(socketPath: silent.socketPath, metrics: metrics)
    do {
        try timeoutClient.connect(timeout: 0.15)
        Issue.record("expected handshakeTimeout")
    } catch DaemonClient.ClientError.handshakeTimeout {}

    let closer = try ImmediateCloseDaemon()
    defer { closer.stop() }
    let closedClient = DaemonClient(socketPath: closer.socketPath, metrics: metrics)
    do {
        try closedClient.connect(timeout: 1)
        Issue.record("expected connectionClosed")
    } catch DaemonClient.ClientError.connectionClosed {}

    let wrongProto = try WrongProtocolDaemon()
    defer { wrongProto.stop() }
    let protoClient = DaemonClient(socketPath: wrongProto.socketPath, metrics: metrics)
    do {
        try protoClient.connect(timeout: 1)
        Issue.record("expected unknownProtocol")
    } catch DaemonClient.ClientError.unknownProtocol {}

    let snap = metrics.snapshot()
    #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .connectFailed)?.count == 1)
    #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .ok)?.count == 3)
    let handshakeTimeout = try #require(
        snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .timeout)
    )
    #expect(handshakeTimeout.count == 1)
    #expect(handshakeTimeout.sumSeconds >= 0.1)
    #expect(snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .connectionClosed)?.count == 1)
    #expect(snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .protocolError)?.count == 1)
}

@Test func rpcMetricsRecordsRPCTimeoutDisconnectAndCancellation() async throws {
    let ignoreServer = try SyntheticMetricsDaemon(behavior: .ignore)
    defer { ignoreServer.stop() }
    let timeoutMetrics = DaemonRPCMetrics()
    let timeoutClient = DaemonClient(socketPath: ignoreServer.socketPath, metrics: timeoutMetrics)
    try timeoutClient.connect(timeout: 2)
    defer { timeoutClient.disconnect() }

    do {
        _ = try await timeoutClient.listSessions(all: true, timeout: 0.12)
        Issue.record("expected requestTimeout")
    } catch DaemonClient.ClientError.requestTimeout {}

    let cancelTask = Task {
        _ = try await timeoutClient.getSessionStats(activeSessionId: "fake-1", timeout: 5)
    }
    try await Task.sleep(nanoseconds: 40_000_000)
    cancelTask.cancel()
    do {
        _ = try await cancelTask.value
        Issue.record("expected CancellationError")
    } catch is CancellationError {}

    let snap = timeoutMetrics.snapshot()
    let listTimeout = try #require(snap.dataPoint(operation: .list, phase: .rpc, outcome: .timeout))
    #expect(listTimeout.count == 1)
    #expect(listTimeout.sumSeconds >= 0.1)
    #expect(snap.dataPoint(operation: .getSessionStats, phase: .rpc, outcome: .cancelled)?.count == 1)

    let dropServer = try SyntheticMetricsDaemon(behavior: .closeOnCommand)
    defer { dropServer.stop() }
    let dropMetrics = DaemonRPCMetrics()
    let dropClient = DaemonClient(socketPath: dropServer.socketPath, metrics: dropMetrics)
    try dropClient.connect(timeout: 2)
    defer { dropClient.disconnect() }

    do {
        _ = try await dropClient.listSessions(all: true, timeout: 2)
        Issue.record("expected connectionClosed")
    } catch DaemonClient.ClientError.connectionClosed {}

    let dropSnap = dropMetrics.snapshot()
    #expect(dropSnap.dataPoint(operation: .list, phase: .rpc, outcome: .connectionClosed)?.count == 1)
}

@Test func rpcMetricsRecordsAttachSnapshotTimeoutDisconnectAndFailure() async throws {
    let hangServer = try SyntheticMetricsDaemon(behavior: .attachStreamHang)
    defer { hangServer.stop() }
    let hangMetrics = DaemonRPCMetrics()
    let hangClient = DaemonClient(socketPath: hangServer.socketPath, metrics: hangMetrics)
    try hangClient.connect(timeout: 2)
    defer { hangClient.disconnect() }

    do {
        _ = try await hangClient.attach(activeSessionId: "fake-1", timeout: 0.12)
        Issue.record("expected attach_snapshot timeout")
    } catch DaemonClient.ClientError.requestTimeout {}
    #expect(hangMetrics.snapshot().dataPoint(operation: .attach, phase: .attachSnapshot, outcome: .timeout)?.count == 1)

    let dropServer = try SyntheticMetricsDaemon(behavior: .attachStreamDisconnect)
    defer { dropServer.stop() }
    let dropMetrics = DaemonRPCMetrics()
    let dropClient = DaemonClient(socketPath: dropServer.socketPath, metrics: dropMetrics)
    try dropClient.connect(timeout: 2)
    defer { dropClient.disconnect() }

    do {
        _ = try await dropClient.attach(activeSessionId: "fake-1", timeout: 2)
        Issue.record("expected connectionClosed")
    } catch DaemonClient.ClientError.connectionClosed {}
    #expect(dropMetrics.snapshot().dataPoint(operation: .attach, phase: .attachSnapshot, outcome: .connectionClosed)?.count == 1)

    let failServer = try SyntheticMetricsDaemon(behavior: .attachStreamFail)
    defer { failServer.stop() }
    let failMetrics = DaemonRPCMetrics()
    let failClient = DaemonClient(socketPath: failServer.socketPath, metrics: failMetrics)
    let clock = ConversationTimingClock(after: { _, _ in })
    let trace = AttachTrace(metrics: failMetrics, trigger: .selection, clock: clock)
    trace.end(.queueWait)
    try failClient.connect(timeout: 2, trace: trace)
    defer { failClient.disconnect() }

    do {
        _ = try await failClient.attach(activeSessionId: "fake-1", timeout: 2, trace: trace)
        Issue.record("expected snapshotFailed")
    } catch DaemonClient.ClientError.snapshotFailed {}
    let failSnap = failMetrics.snapshot()
    #expect(failSnap.dataPoint(operation: .attach, phase: .attachSnapshot, outcome: .snapshotFailed)?.count == 1)
    let encoded = OTLPMetricsEncoder.encode(failSnap)
    let attachMetric = "primefleet.attach.phase.duration"
    let traced = try checkOTLP(encoded, gauge: false,
                              histograms: ["rpc.client.call.duration", "primefleet.daemon.client.phase.duration"],
                              conversation: [attachMetric])
    let phases = try #require(traced[attachMetric])
    #expect(Set(phases.compactMap { $0.attributes["primefleet.attach.phase"] })
        == ["queue_wait", "socket_connect", "hello", "attach_response", "snapshot_stream", "total"])
    for phase in ["snapshot_stream", "total"] {
        #expect(phases.contains { $0.attributes["primefleet.attach.phase"] == phase
            && $0.attributes["error.type"] == "snapshot_failed" && $0.count == 1 })
    }
    for forbidden in ["fake-1", "/tmp/fake-1.jsonl", "snap-fail", "secret-error-text-must-not-leak", failServer.socketPath] {
        #expect(encoded.range(of: Data(forbidden.utf8)) == nil)
    }
}

@Test func rpcMetricsRecordsUncachedDiscoveryOutcomes() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-rpc-disc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    func makeCLI(name: String, body: String) throws -> String {
        let url = tempDir.appendingPathComponent(name)
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    let metrics = DaemonRPCMetrics()
    let env = ["PATH": "/usr/bin:/bin", "HOME": tempDir.path]

    do {
        _ = try DaemonDiscovery.socketPath(
            cliPath: tempDir.appendingPathComponent("missing-cli").path,
            homeDirectory: tempDir,
            environment: env,
            metrics: metrics
        )
        Issue.record("expected cliNotFound")
    } catch DaemonDiscovery.DiscoveryError.cliNotFound {}

    let failCLI = try makeCLI(name: "fail-cli", body: "echo 'secret stderr' >&2; exit 2")
    do {
        _ = try DaemonDiscovery.socketPath(
            cliPath: failCLI,
            homeDirectory: tempDir,
            environment: env,
            metrics: metrics
        )
        Issue.record("expected cliFailed")
    } catch DaemonDiscovery.DiscoveryError.cliFailed {}

    let emptyCLI = try makeCLI(name: "empty-cli", body: "echo '[]'")
    do {
        _ = try DaemonDiscovery.socketPath(
            cliPath: emptyCLI,
            homeDirectory: tempDir,
            environment: env,
            metrics: metrics
        )
        Issue.record("expected noDaemon")
    } catch DaemonDiscovery.DiscoveryError.noDaemon {}

    let badCLI = try makeCLI(name: "bad-cli", body: "echo 'not-json'")
    do {
        _ = try DaemonDiscovery.socketPath(
            cliPath: badCLI,
            homeDirectory: tempDir,
            environment: env,
            metrics: metrics
        )
        Issue.record("expected badReport")
    } catch DaemonDiscovery.DiscoveryError.badReport {}

    let fakeSocket = "/tmp/pf-rpc-disc-ok-\(UUID().uuidString.prefix(8)).sock"
    let okCLI = try makeCLI(
        name: "ok-cli",
        body: #"echo '[{"isDefault": true, "socketPath": "\#(fakeSocket)"}]'"#
    )
    let discovered = try DaemonDiscovery.socketPath(
        cliPath: okCLI,
        homeDirectory: tempDir,
        environment: env,
        metrics: metrics
    )
    #expect(discovered == fakeSocket)

    let snap = metrics.snapshot()
    #expect(snap.dataPoint(operation: .discover, phase: .discovery, outcome: .cliNotFound)?.count == 1)
    #expect(snap.dataPoint(operation: .discover, phase: .discovery, outcome: .cliFailed)?.count == 1)
    #expect(snap.dataPoint(operation: .discover, phase: .discovery, outcome: .noDaemon)?.count == 1)
    #expect(snap.dataPoint(operation: .discover, phase: .discovery, outcome: .badReport)?.count == 1)
    #expect(snap.dataPoint(operation: .discover, phase: .discovery, outcome: .ok)?.count == 1)

    let encoded = OTLPMetricsEncoder.encode(snap)
    #expect(encoded.range(of: Data("secret stderr".utf8)) == nil)
    #expect(encoded.range(of: Data(fakeSocket.utf8)) == nil)
    #expect(encoded.range(of: Data(tempDir.path.utf8)) == nil)
}

@Test func rpcMetricsLabelCardinalityAndCommandMappingAreFiniteAndExhaustive() {
    #expect(DaemonRPCMetrics.Phase.allCases.count == 5)
    #expect(DaemonRPCMetrics.Operation.allCases.count == 21)
    #expect(DaemonRPCMetrics.Outcome.allCases.count == 13)

    let snakeRegex = try! NSRegularExpression(pattern: #"^[a-z]+(_[a-z]+)*$"#)
    func assertFiniteSnakeCase(_ values: [String]) {
        #expect(Set(values).count == values.count)
        for v in values {
            let range = NSRange(v.startIndex..., in: v)
            #expect(snakeRegex.firstMatch(in: v, range: range) != nil, "non-snake_case label: \(v)")
        }
    }
    assertFiniteSnakeCase(DaemonRPCMetrics.Phase.allCases.map(\.rawValue))
    assertFiniteSnakeCase(DaemonRPCMetrics.Operation.allCases.map(\.rawValue))
    assertFiniteSnakeCase(DaemonRPCMetrics.Outcome.allCases.map(\.rawValue))

    let allCommands: [DaemonCommand] = [
        .list(all: true),
        .create(sessionPath: nil, config: nil),
        .attach(activeSessionId: "s", capabilities: [], resumeCursor: nil),
        .detach(activeSessionId: "s"),
        .prompt(activeSessionId: "s", message: "m", behavior: nil, queueIfBusy: nil),
        .steer(activeSessionId: "s", message: "m"),
        .followUp(activeSessionId: "s", message: "m"),
        .kill(activeSessionId: "s"),
        .deleteSavedSession(sessionPath: "/tmp/fake.jsonl"),
        .listSavedSessions,
        .getAvailableModels(activeSessionId: "s"),
        .setModel(activeSessionId: "s", provider: "p", modelId: "m"),
        .setThinkingLevel(activeSessionId: "s", level: "medium"),
        .cronList(activeSessionId: "s", includeInactive: false),
        .getRlmChildren(activeSessionId: "s"),
        .getSessionStats(activeSessionId: "s"),
        .getCommands(activeSessionId: "s"),
        .startSideQuestion(activeSessionId: "s", sideQuestionId: "q", question: "?", previousTurns: []),
        .abortSideQuestion(activeSessionId: "s", sideQuestionId: "q"),
    ]
    for cmd in allCommands {
        #expect(DaemonRPCMetrics.Operation(command: cmd).rawValue == cmd.type)
    }
}

@Test func rpcMetricsProductionListerWiresMetrics() async throws {
    let server = try FakeDaemonServer()
    defer { server.stop() }

    let metrics = DaemonRPCMetrics()
    let lister = DaemonSessionLister(socketPath: server.socketPath, metrics: metrics)
    let sessions = try await lister.listSessions()
    #expect(sessions.count == 1)

    let snap = metrics.snapshot()
    #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .ok)?.count == 1)
    #expect(snap.dataPoint(operation: .list, phase: .rpc, outcome: .ok)?.count == 1)
}

private actor InventorySessionLister: SessionLister {
    enum Failure: Error { case unavailable }
    private(set) var calls = 0
    private var result: Result<[DaemonSessionInfo], Failure> = .failure(.unavailable)

    func setResult(_ result: Result<[DaemonSessionInfo], Failure>) { self.result = result }

    func listSessions() async throws -> [DaemonSessionInfo] {
        calls += 1
        return try result.get()
    }
}

@Test @MainActor func sidebarInventoryOmitsUnknownAndStaleCountsAndKeepsObservationTimeAcrossBackoff() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let epoch = Date(timeIntervalSince1970: 1_797_000_000)
    let clock = MutableClock(epoch)
    let transport = StubOTLPTransport { attempt, _ in
        attempt == 0 ? OTLPHTTPResponse(statusCode: 503, retryAfter: "90") : OTLPHTTPResponse(statusCode: 200)
    }
    let metrics = DaemonRPCMetrics(
        endpoint: endpoint,
        transport: transport,
        now: clock.now,
        monotonicNow: clock.monotonicNow
    )
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lister = InventorySessionLister()
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: FleetFile(url: dir.appendingPathComponent("fleet.json")), lister: lister),
        attacher: EmptyTranscriptAttacher(),
        rpcMetrics: metrics
    )
    defer { vm.stop() }
    let exporter = try #require(metrics.exporter)

    #expect(await vm.refreshNow().failure != nil)
    #expect(metrics.snapshot().sidebarSample == nil)
    #expect(await exporter.exportNow() == .skippedEmpty)
    #expect(transport.requests.isEmpty)

    await lister.setResult(.success([]))
    #expect(await vm.refreshNow().failure == nil)
    let sample = try #require(metrics.snapshot().sidebarSample)
    for tab in SidebarListKind.allCases {
        #expect(sample.inventory[tab] == .init(total: 0, visible: 0, online: 0, running: 0, unread: 0))
    }
    #expect(sample.timeUnixNano == 1_797_000_000_000_000_000)
    #expect(await exporter.exportNow() == .retryableHTTPStatus(503, retryAfter: 90))
    let selectionMetric = "primefleet.selection.phase.duration"
    let firstRequest = try #require(transport.requests.first?.body)
    let firstSelectionPoints = try checkOTLP(firstRequest, gauge: true, histograms: [],
                                             gaugeTime: sample.timeUnixNano, expectZeros: true,
                                             conversation: [selectionMetric])
    let firstRoster = try #require(firstSelectionPoints[selectionMetric]?.first)
    #expect(firstSelectionPoints[selectionMetric]?.count == 1)
    #expect(firstRoster.count == 1)
    #expect(firstRoster.attributes == ["primefleet.selection.phase": "first_roster", "primefleet.selection.start": "launch",
                                       "primefleet.selection.source": "none"])

    // A changed successful roster is applied to the UI, but sampling is not yet due.
    clock.advance(by: 59)
    await lister.setResult(.success([DaemonSessionInfo(activeSessionId: "fake-root", lifecycle: "draft")]))
    #expect(await vm.refreshNow().failure == nil)
    #expect(vm.tabCounts(for: .sessions).total == 1)
    #expect(metrics.snapshot().sidebarSample == sample)
    #expect(await exporter.exportNow() == .skippedBackoff)

    // The failed refresh reuses last-good data and has a new fetchedAt, but does not redate the gauge.
    clock.advance(by: 31)
    await lister.setResult(.failure(.unavailable))
    let fallback = await vm.refreshNow()
    #expect(fallback.failure != nil)
    #expect(fallback.sessions.count == 1)
    #expect(metrics.snapshot().sidebarSample == sample)
    #expect(await exporter.exportNow() == .success)
    let reexport = try #require(transport.requests.last?.body)
    let reexportedSelectionPoints = try checkOTLP(reexport, gauge: true, histograms: [],
                                                  gaugeTime: sample.timeUnixNano, expectZeros: true,
                                                  conversation: [selectionMetric])
    #expect(reexportedSelectionPoints == firstSelectionPoints)

    clock.advance(by: 90)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)
    #expect(metrics.snapshot().sidebarSample == nil)
    #expect(await exporter.exportNow() == .success)
    let histogramOnly = try #require(transport.requests.last?.body)
    try checkOTLP(histogramOnly, gauge: false, histograms: ["rpc.client.call.duration"], conversation: [selectionMetric])

    await lister.setResult(.success([DaemonSessionInfo(activeSessionId: "fake-root", lifecycle: "draft")]))
    #expect(await vm.refreshNow().failure == nil)
    #expect(metrics.snapshot().sidebarSample?.timeUnixNano == 1_797_000_180_000_000_000)
    #expect(metrics.snapshot().sidebarSample?.inventory[.sessions].visible == 1)
    #expect(await exporter.exportNow() == .success)
    let mixed = try #require(transport.requests.last?.body)
    try checkOTLP(mixed, gauge: true, histograms: ["rpc.client.call.duration"], gaugeTime: 1_797_000_180_000_000_000,
                  conversation: [selectionMetric])
    #expect(await lister.calls == 5)
    #expect(transport.requests.count == 4)
}

@Test @MainActor func sidebarInventoryOTLPPayloadExcludesRosterIdentitiesAndContent() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let metrics = DaemonRPCMetrics(endpoint: endpoint, transport: transport)
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let fleetURL = dir.appendingPathComponent("fleet.json")
    try Data(#"{"version":1,"bots":[{"name":"bot-alpha","sessionId":"fake-bot-durable-id","status":"active","labels":["fake-custom-label"]}]}"#.utf8)
        .write(to: fleetURL)
    let fakePath = dir.appendingPathComponent("fake-saved-session.jsonl").path
    let lister = InventorySessionLister()
    await lister.setResult(.success([
        DaemonSessionInfo(activeSessionId: "fake-bot-active-id", sessionId: "fake-bot-durable-id"),
        DaemonSessionInfo(
            activeSessionId: "fake-session-active-id",
            sessionId: "fake-session-durable-id",
            name: "fake-session-display-name",
            firstMessage: "Hello from a fake session.",
            sessionFile: fakePath,
            answerPreview: "A fake answer preview.",
            workingDirectory: dir.path
        ),
    ]))
    let vm = FleetViewModel(
        store: StateStore(url: dir.appendingPathComponent("state.json")),
        rosterService: RosterService(fleetFile: FleetFile(url: fleetURL), lister: lister),
        attacher: EmptyTranscriptAttacher(),
        rpcMetrics: metrics
    )
    defer { vm.stop() }

    #expect(await vm.refreshNow().failure == nil)
    let sample = try #require(metrics.snapshot().sidebarSample)
    #expect(sample.inventory[.bots].visible == 1)
    #expect(sample.inventory[.sessions].visible == 1)
    #expect(await metrics.exporter?.exportNow() == .success)
    let body = try #require(transport.requests.first?.body)
    try checkOTLP(body, gauge: true, histograms: [], gaugeTime: sample.timeUnixNano,
                  conversation: ["primefleet.selection.phase.duration"])
    for forbidden in [
        "bot-alpha", "fake-custom-label", "fake-bot-active-id", "fake-bot-durable-id",
        "fake-session-active-id", "fake-session-durable-id", "fake-session-display-name",
        "Hello from a fake session.", "A fake answer preview.", "fake-saved-session.jsonl", dir.path,
    ] {
        #expect(body.range(of: Data(forbidden.utf8)) == nil)
    }
}

@Test @MainActor func sidebarGaugeAgeIgnoresWallClockJumpsAndExpiresAtMonotonicBoundary() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let epoch = Date(timeIntervalSince1970: 1_700_000_000)
    let clock = MutableClock(epoch)
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let metrics = DaemonRPCMetrics(endpoint: endpoint, transport: transport, now: clock.now, monotonicNow: clock.monotonicNow)
    let exporter = try #require(metrics.exporter)
    metrics.sampleSidebarInventory {
        SidebarInventory { _ in .init(total: 0, visible: 0, online: 0, running: 0, unread: 0) }
    }
    let original = try #require(metrics.snapshot().sidebarSample)
    #expect(original.timeUnixNano == 1_700_000_000_000_000_000)

    clock.set(epoch.addingTimeInterval(3600))
    clock.advanceMonotonic(by: 60)
    #expect(await exporter.exportNow() == .success)
    let forwardBody = try #require(transport.requests.last?.body)
    try checkOTLP(forwardBody, gauge: true, histograms: [], gaugeTime: original.timeUnixNano, expectZeros: true)

    clock.set(epoch.addingTimeInterval(-3600))
    clock.advanceMonotonic(by: 119)
    #expect(await exporter.exportNow() == .success)
    #expect(transport.requests.last?.body == forwardBody)
    clock.advanceMonotonic(by: 1)
    #expect(metrics.snapshot().sidebarSample == nil)
    #expect(await exporter.exportNow() == .skippedEmpty)

    clock.set(epoch)
    #expect(metrics.snapshot().sidebarSample == nil)
    #expect(transport.requests.count == 2)
}

// MARK: - Histogram aggregation & boundary tests

@Test func histogramExplicitBoundariesAreUpperInclusiveAndCumulative() throws {
    #expect(DaemonRPCMetrics.explicitBounds == [
        0.0001, 0.00025, 0.0005, 0.001, 0.0025, 0.005,
        0.01, 0.025, 0.05, 0.1, 0.25, 0.5,
        1.0, 2.5, 5.0, 10.0, 30.0, 60.0,
    ])
    #expect(DaemonRPCMetrics.explicitBounds.count == 18)

    let metrics = DaemonRPCMetrics()
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: -1.0)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: .nan)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.0001)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 5.0)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 5.001)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 60.0)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 60.001)

    metrics.record(operation: .list, phase: .rpc, outcome: .timeout, durationSeconds: 30.02)
    metrics.record(operation: .connect, phase: .helloHandshake, outcome: .timeout, durationSeconds: 15.05)

    let snap1 = metrics.snapshot()
    let okPoint = try #require(snap1.dataPoint(operation: .list, phase: .rpc, outcome: .ok))
    #expect(okPoint.count == 7)
    #expect(okPoint.bucketCounts.count == 19)
    #expect(okPoint.bucketCounts[0] == 3)
    #expect(okPoint.bucketCounts[14] == 1)
    #expect(okPoint.bucketCounts[15] == 1)
    #expect(okPoint.bucketCounts[17] == 1)
    #expect(okPoint.bucketCounts[18] == 1)
    #expect(okPoint.bucketCounts.reduce(0, +) == okPoint.count)
    #expect(abs(okPoint.sumSeconds - (0.0001 + 5.0 + 5.001 + 60.0 + 60.001)) < 1e-9)
    #expect(!okPoint.attributes.contains { $0.0 == "error.type" })

    let rpcTimeout = try #require(snap1.dataPoint(operation: .list, phase: .rpc, outcome: .timeout))
    #expect(rpcTimeout.bucketCounts[17] == 1)
    #expect(rpcTimeout.attributes.contains { $0 == ("error.type", "timeout") })

    let hsTimeout = try #require(snap1.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .timeout))
    #expect(hsTimeout.bucketCounts[16] == 1)
    #expect(hsTimeout.attributes.contains { $0 == ("error.type", "timeout") })

    // Cumulative monotonicity: further observations only increase counts and sum.
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 2.5)
    let snap2 = metrics.snapshot()
    let okPoint2 = try #require(snap2.dataPoint(operation: .list, phase: .rpc, outcome: .ok))
    #expect(okPoint2.count == okPoint.count + 1)
    #expect(okPoint2.sumSeconds > okPoint.sumSeconds)
    for i in 0..<19 {
        #expect(okPoint2.bucketCounts[i] >= okPoint.bucketCounts[i])
    }
}

// MARK: - Conversation timing metrics

@Test(arguments: ["primefleet.attach.phase.duration", "primefleet.selection.phase.duration", "primefleet.attach.slow"])
func conversationMetricExportsOnItsOwn(_ name: String) async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let clock = MutableClock(Date(timeIntervalSince1970: 1_797_000_000))
    let metrics = DaemonRPCMetrics(endpoint: endpoint, transport: transport, now: clock.now)
    let exporter = try #require(metrics.exporter)
    #expect(metrics.snapshot().isEmpty)
    #expect(await exporter.exportNow() == .skippedEmpty)

    let expected: Set<OTLPConversationPoint>
    switch name {
    case "primefleet.attach.phase.duration":
        metrics.recordAttach(phase: .socketConnect, trigger: .userRetry, round: .first, outcome: .connectFailed,
                             seconds: 0.025)
        metrics.recordAttach(phase: .socketConnect, trigger: .userRetry, round: .second, outcome: .ok, seconds: 0.25)
        metrics.recordAttach(phase: .total, trigger: .userRetry, round: .first, outcome: .ok, seconds: 5.0)
        metrics.recordAttach(phase: .total, trigger: .userRetry, outcome: .ok, seconds: 10.0)
        expected = [
            .init(attributes: ["primefleet.attach.phase": "socket_connect", "primefleet.attach.trigger": "user_retry",
                               "primefleet.connect.round": "first", "error.type": "connect_failed"], count: 1,
                  sumSeconds: 0.025),
            .init(attributes: ["primefleet.attach.phase": "socket_connect", "primefleet.attach.trigger": "user_retry",
                               "primefleet.connect.round": "second"], count: 1, sumSeconds: 0.25),
            .init(attributes: ["primefleet.attach.phase": "total", "primefleet.attach.trigger": "user_retry"], count: 2,
                  sumSeconds: 15),
        ]
        let point = try #require(metrics.snapshot().attachDataPoint(phase: .total, trigger: .userRetry, outcome: .ok))
        #expect(point.bucketCounts[14] == 1)
        #expect(point.bucketCounts[15] == 1)
    case "primefleet.selection.phase.duration":
        metrics.recordSelection(phase: .wake, start: .offline, result: .transcript, outcome: .ok, seconds: 2.5)
        metrics.recordSelection(phase: .visibleTotal, start: .launch, result: .offlineIdle, outcome: .ok, seconds: 0.5)
        metrics.recordSelection(phase: .liveTotal, start: .online, source: .memory, outcome: .cancelled, seconds: 0.25)
        expected = [
            .init(attributes: ["primefleet.selection.phase": "wake", "primefleet.selection.start": "offline",
                               "primefleet.selection.source": "none"],
                  count: 1, sumSeconds: 2.5),
            .init(attributes: ["primefleet.selection.phase": "visible_total", "primefleet.selection.start": "launch",
                               "primefleet.selection.result": "offline_idle", "primefleet.selection.source": "none"], count: 1, sumSeconds: 0.5),
            .init(attributes: ["primefleet.selection.phase": "live_total", "primefleet.selection.start": "online",
                               "error.type": "cancelled", "primefleet.selection.source": "memory"], count: 1, sumSeconds: 0.25),
        ]
    default:
        metrics.recordSlow(phase: .mainResume, trigger: .selection)
        metrics.recordSlow(phase: .mainResume, trigger: .selection)
        metrics.recordSlow(phase: .wake, trigger: .wake)
        expected = [
            .init(attributes: ["primefleet.attach.phase": "main_resume", "primefleet.attach.trigger": "selection"],
                  count: 2),
            .init(attributes: ["primefleet.attach.phase": "wake", "primefleet.attach.trigger": "wake"], count: 1),
        ]
    }

    #expect(!metrics.snapshot().isEmpty)
    #expect(await exporter.exportNow() == .success)
    clock.advance(by: 60)
    #expect(await exporter.exportNow() == .success)
    #expect(transport.requests.count == 2)
    for request in transport.requests {
        let points = try checkOTLP(request.body, gauge: false, histograms: [], conversation: [name])
        #expect(points == [name: expected])
    }
}

@Test func attachTimingSeriesCardinalityIsBelowOneThousand() {
    let metrics = DaemonRPCMetrics()
    for phase in AttachPhase.allCases {
        for trigger in AttachTrigger.allCases {
            for round in [nil] + ConnectRound.allCases.map(Optional.some) {
                for outcome in DaemonRPCMetrics.Outcome.allCases {
                    metrics.recordAttach(phase: phase, trigger: trigger, round: round, outcome: outcome, seconds: 1)
                }
            }
        }
    }
    let points = metrics.snapshot().attachDataPoints
    #expect(points.count == 975) // (9 ordinary phases + 3 connect phases * 2 rounds) * 5 triggers * 13 outcomes
    #expect(!points.contains { $0.key.phase == .wake })
    for point in points {
        switch point.key.phase {
        case .discovery, .socketConnect, .hello:
            #expect(point.key.round != nil)
            #expect(point.count == 1)
        default:
            #expect(point.key.round == nil)
            #expect(point.count == 3)
        }
    }
}

// MARK: - Endpoint validation & default-off wiring

@Test func endpointValidationAllowsOnlyLoopbackHTTP() {
    #expect(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics")?.url.absoluteString == "http://127.0.0.1:4318/v1/metrics")
    #expect(OTLPMetricsEndpoint.parse("http://localhost:4318/v1/metrics")?.url.host == "127.0.0.1")
    #expect(OTLPMetricsEndpoint.parse("  http://[::1]:4318/v1/metrics \n")?.url.port == 4318)
    #expect(OTLPMetricsEndpoint.parse("HTTP://LOCALHOST/v1/metrics")?.url.absoluteString == "http://127.0.0.1/v1/metrics")

    let invalid = [
        "",
        "   ",
        "https://127.0.0.1:4318/v1/metrics",
        "https://localhost:4318/v1/metrics",
        "ftp://127.0.0.1/v1/metrics",
        "http://example.com:4318/v1/metrics",
        "http://198.51.100.1:4318/v1/metrics",
        "http://203.0.113.10:4318/v1/metrics",
        "http://127.0.0.2:4318/v1/metrics",
        "http://0.0.0.0:4318/v1/metrics",
        "http://localhost.example.com:4318/v1/metrics",
        "http://localhost.:4318/v1/metrics",
        "http://user:pass@127.0.0.1:4318/v1/metrics",
        "http://127.0.0.1:4318/v1/metrics#frag",
        "http://127.0.0.1:4318/v1/metrics?",
        "http://127.0.0.1:4318/v1/metrics?query=1",
        "http://127.0.0.1:0/v1/metrics",
        "http://127.0.0.1:/v1/metrics",
        "http://127.0.0.1:999999999999999999999999/v1/metrics",
        "http://%6Cocalhost:4318/v1/metrics",
        "http://127.0.0.1:4318/v1/%ZZ",
        "http://127.0.0.1:4318/v1/metrics with space",
        "http://[::ffff:127.0.0.1]:4318/v1/metrics",
        "http://[localhost]:4318/v1/metrics",
        "not a url",
    ]
    for raw in invalid {
        #expect(OTLPMetricsEndpoint.parse(raw) == nil, "should reject endpoint: \(raw)")
    }
}

@Test @MainActor func makeProductionIsDefaultOffAndHonorsLoopbackOptIn() throws {
    let suiteName = "local.prime-fleet.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("pf-prod-metrics-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let stateStore = StateStore(url: tempDir.appendingPathComponent("state.json"))

    // 1. No UserDefaults setting -> completely off (nil metrics, zero exporter/timer/socket).
    let vmDefault = FleetViewModel.makeProduction(
        agentDirectory: tempDir,
        stateStore: stateStore,
        isDemoMode: false,
        userDefaults: defaults
    )
    #expect(vmDefault.rpcMetrics == nil)

    // 2. Non-loopback or https setting -> stays off.
    defaults.set("https://127.0.0.1:4318/v1/metrics", forKey: DaemonRPCMetrics.endpointDefaultsKey)
    let vmHTTPS = FleetViewModel.makeProduction(
        agentDirectory: tempDir,
        stateStore: stateStore,
        isDemoMode: false,
        userDefaults: defaults
    )
    #expect(vmHTTPS.rpcMetrics == nil)

    // 3. Valid loopback http setting -> opted in.
    defaults.set("http://127.0.0.1:4318/v1/metrics", forKey: DaemonRPCMetrics.endpointDefaultsKey)
    let vmOptIn = FleetViewModel.makeProduction(
        agentDirectory: tempDir,
        stateStore: stateStore,
        isDemoMode: false,
        userDefaults: defaults
    )
    #expect(vmOptIn.rpcMetrics?.exporter?.endpoint.url.absoluteString == "http://127.0.0.1:4318/v1/metrics")

    // 4. Demo mode stays off even when UserDefaults has a valid endpoint.
    let vmDemo = FleetViewModel.makeProduction(
        agentDirectory: tempDir,
        stateStore: stateStore,
        isDemoMode: true,
        userDefaults: defaults
    )
    #expect(vmDemo.rpcMetrics == nil)
}

@Test func defaultOffDoesNotConstructTransport() throws {
    let suiteName = "local.prime-fleet.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    var constructions = 0
    let makeTransport = {
        constructions += 1
        return StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    }
    for raw in [nil, "", "http://example.com/v1/metrics", "http://localhost/v1/metrics?x=y"] {
        defaults.set(raw, forKey: DaemonRPCMetrics.endpointDefaultsKey)
        #expect(DaemonRPCMetrics.makeFromUserDefaults(defaults, makeTransport: makeTransport) == nil)
        #expect(constructions == 0)
    }
    defaults.set("http://127.0.0.1:4318/v1/metrics", forKey: DaemonRPCMetrics.endpointDefaultsKey)
    #expect(DaemonRPCMetrics.makeFromUserDefaults(defaults, makeTransport: makeTransport) != nil)
    #expect(constructions == 1)
}

private func waitUntilMetricsRequest(
    _ receiver: LoopbackHTTPTestServer,
    timeout: TimeInterval = OTLPMetricsExporter.defaultExportTimeout
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if !receiver.requests.isEmpty {
            return true
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
    }
    return !receiver.requests.isEmpty
}

@Test @MainActor func productionOTLPUsesOnlyExistingDaemonRequestsAndDemoStaysSilent() async throws {
    let receiver = try LoopbackHTTPTestServer()
    defer { receiver.stop() }
    let suiteName = "local.prime-fleet.test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    func refreshAndFlush() async throws -> [JSONValue] {
        let server = try FakeDaemonServer()
        defer { server.stop() }
        let vm = FleetViewModel.makeProduction(
            agentDirectory: dir,
            stateStore: StateStore(url: dir.appendingPathComponent("state.json")),
            socketPath: server.socketPath,
            userDefaults: defaults
        )
        #expect(await vm.refreshNow().failure == nil)
        // This test checks that quit exports once over real HTTP. The production
        // 0.25 s quit bound stays in `restartAndMonotonicTimestampSemanticsAndBoundedQuitFlush`.
        vm.stopBlocking(metricsFlushTimeout: OTLPMetricsExporter.defaultExportTimeout)
        // Generated envelope IDs differ; compare every command payload and protocol field in order.
        return server.commands().map { envelope in
            .object(["command": envelope["command"] ?? .null, "protocol": envelope["protocol"] ?? .null])
        }
    }

    let off = try await refreshAndFlush()
    #expect(off.count == 1)
    #expect(off.first?["command"]?["type"]?.stringValue == "list")
    #expect(receiver.requests.isEmpty)

    defaults.set("http://localhost:\(receiver.port)/v1/metrics", forKey: DaemonRPCMetrics.endpointDefaultsKey)
    #expect(try await refreshAndFlush() == off)
    #expect(await waitUntilMetricsRequest(receiver))
    let body = try #require(receiver.requests.first?.body)
    try checkOTLP(body, gauge: true, histograms: ["rpc.client.call.duration", "primefleet.daemon.client.phase.duration"],
                  conversation: ["primefleet.selection.phase.duration"])
    #expect(receiver.requests.count == 1)

    // Exercise the same fixture factory used by the app, not the production factory's demo flag.
    let demo = try DemoEnvironment(agentDirectory: dir, stateURL: dir.appendingPathComponent("demo.json"))
    defer { demo.stop() }
    let demoVM = demo.makeViewModel()
    #expect(await demoVM.refreshNow().failure == nil)
    #expect(demoVM.rpcMetrics == nil)
    demoVM.stopBlocking()
    #expect(receiver.requests.count == 1)
}

@Test func rpcMetricsDoesNotChangeTheDaemonCommandSequence() async throws {
    func exercise(_ metrics: DaemonRPCMetrics?) async throws -> [JSONValue] {
        let server = try FakeDaemonServer()
        defer { server.stop() }
        let client = DaemonClient(socketPath: server.socketPath, metrics: metrics)
        try client.connect(timeout: 2)
        defer { client.disconnect() }
        _ = try await client.listSessions(all: true)
        _ = try await client.attach(activeSessionId: "fake-1")
        _ = try await client.prompt(activeSessionId: "fake-1", message: "Hello from a fake client.")
        do {
            try await client.kill(activeSessionId: "fake-missing")
            Issue.record("expected refusal")
        } catch DaemonClient.ClientError.daemonRefusal {}
        try await client.detach(activeSessionId: "fake-1")
        return server.commands().map { $0["command"] ?? .null }
    }
    let baseline = try await exercise(nil)
    #expect(baseline.compactMap { $0["type"]?.stringValue } == ["list", "attach", "prompt", "kill", "detach"])
    #expect(try await exercise(DaemonRPCMetrics()) == baseline)
}

// MARK: - Partial success, retries, backpressure, and restart semantics

@Test func exporterHandlesPartialSuccessWithoutRetrying() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let partialBody = encodeExportResponse(
        rejectedDataPoints: 2,
        errorMessage: "invalid attribute value",
        includeUnknownField: true
    )
    let warningOnlyBody = encodeExportResponse(rejectedDataPoints: 0, errorMessage: "soft warning")
    let zeroPartialBody = encodeExportResponse(rejectedDataPoints: 0, errorMessage: "")
    let corruptBody = Data([0x0A, 0x7F, 0x08]) // truncated length-delimited field

    let responses: [OTLPHTTPResponse] = [
        OTLPHTTPResponse(statusCode: 200, contentType: "application/x-protobuf", body: Data()),
        OTLPHTTPResponse(statusCode: 200, contentType: "application/x-protobuf", body: zeroPartialBody),
        OTLPHTTPResponse(statusCode: 200, contentType: "application/x-protobuf; charset=utf-8", body: partialBody),
        OTLPHTTPResponse(statusCode: 200, contentType: "application/x-protobuf", body: warningOnlyBody),
        OTLPHTTPResponse(statusCode: 200, contentType: "application/x-protobuf", body: corruptBody),
        OTLPHTTPResponse(statusCode: 200, contentType: "text/plain", body: Data("ok".utf8)),
    ]

    let transport = StubOTLPTransport { index, _ in
        responses[index]
    }
    let metrics = DaemonRPCMetrics(endpoint: endpoint, serviceVersion: "0.1.0", transport: transport)
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.05)

    let o0 = await exporter.exportNow()
    let o1 = await exporter.exportNow()
    let o2 = await exporter.exportNow()
    let o3 = await exporter.exportNow()
    let o4 = await exporter.exportNow()
    let o5 = await exporter.exportNow()

    #expect(o0 == .success)
    #expect(o1 == .success)
    #expect(o2 == .partialSuccess(rejectedDataPoints: 2))
    #expect(o3 == .partialSuccess(rejectedDataPoints: 0))
    #expect(o4 == .malformedSuccessResponse)
    #expect(o5 == .malformedSuccessResponse)

    // Exactly 1 HTTP call per exportNow: partial success and malformed 200 are never retried.
    #expect(transport.requests.count == 6)
    let stats = exporter.stats
    #expect(stats.successes == 2)
    #expect(stats.partialSuccesses == 2)
    #expect(stats.malformedSuccessResponses == 2)
    #expect(stats.retryableFailures == 0)
    #expect(metrics.snapshot().dataPoint(operation: .list, phase: .rpc, outcome: .ok)?.count == 1)
}

@Test func exporterHonorsOTLPRetryableSetFreshSnapshotsBackoffAndSingleFlight() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let clock = MutableClock(Date(timeIntervalSince1970: 1_797_000_000))

    // 1. Empty aggregator sends zero requests.
    let emptyTransport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let emptyMetrics = DaemonRPCMetrics(
        endpoint: endpoint,
        transport: emptyTransport,
        exportInterval: 60,
        now: clock.now,
        monotonicNow: clock.monotonicNow
    )
    #expect(await emptyMetrics.exporter?.exportNow() == .skippedEmpty)
    #expect(emptyTransport.requests.isEmpty)

    // 2. OTLP/HTTP retryable set (429, 502, 503, 504), Retry-After (delta-seconds & HTTP-date),
    //    408/400 as non-retryable, and fresh cumulative snapshots (not payload replays).
    let httpDateFormatter = DateFormatter()
    httpDateFormatter.locale = Locale(identifier: "en_US_POSIX")
    httpDateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    httpDateFormatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    let retryDateHeader = httpDateFormatter.string(
        from: clock.now().addingTimeInterval(250)
    )

    let sequence: [@Sendable () throws -> OTLPHTTPResponse] = [
        // 0: 503 with Retry-After: 120 (exceeds 60s interval)
        { OTLPHTTPResponse(statusCode: 503, retryAfter: "120") },
        // 1: 429 with HTTP-date Retry-After
        { OTLPHTTPResponse(statusCode: 429, retryAfter: retryDateHeader) },
        // 2: 200 resets backoff
        { OTLPHTTPResponse(statusCode: 200) },
        // 3: transport error #1 -> no extra delay beyond regular interval
        { throw StubOTLPTransport.StubError.connectionRefused },
        // 4: transport error #2 -> triggers 2x interval backoff (120s)
        { throw StubOTLPTransport.StubError.connectionRefused },
        // 5: 408 is NOT in the OTLP/HTTP spec retryable set (429/502/503/504)
        { OTLPHTTPResponse(statusCode: 408, retryAfter: "999") },
        // 6: 400 non-retryable (dropped, never replayed)
        { OTLPHTTPResponse(statusCode: 400, retryAfter: "999") },
        // 7: 200 receives a fresh cumulative snapshot (distinct bytes from rejected request #6)
        { OTLPHTTPResponse(statusCode: 200) },
    ]
    let transport = StubOTLPTransport { index, _ in try sequence[index]() }
    let metrics = DaemonRPCMetrics(
        endpoint: endpoint,
        transport: transport,
        exportInterval: 60,
        now: clock.now,
        monotonicNow: clock.monotonicNow
    )
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)

    // Attempt 0: 503 Retry-After: 120
    #expect(await exporter.exportNow() == .retryableHTTPStatus(503, retryAfter: 120))
    clock.advance(by: 60)
    #expect(await exporter.exportNow() == .skippedBackoff)
    #expect(transport.requests.count == 1)

    // Advance past 120s -> attempt 1 gets 429 with HTTP-date Retry-After
    clock.advance(by: 70)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.03)
    let o1 = await exporter.exportNow()
    guard case let .retryableHTTPStatus(429, retryAfter: ra?) = o1 else {
        Issue.record("expected 429 with parsed HTTP-date Retry-After, got \(o1)")
        return
    }
    #expect(abs(ra - 120) <= 1.0)
    #expect(await exporter.exportNow() == .skippedBackoff)
    // Verify attempt 1 sent a fresh snapshot, not a replay of attempt 0.
    #expect(transport.requests[1].body != transport.requests[0].body)

    // Advance past HTTP-date -> attempt 2 succeeds and resets backoff.
    clock.advance(by: 130)
    #expect(await exporter.exportNow() == .success)

    // Attempt 3: 1st transport error -> next call allowed without extra backoff.
    #expect(await exporter.exportNow() == .transportError)
    // Attempt 4: 2nd consecutive transport error -> enters 2x interval (120s) backoff.
    #expect(await exporter.exportNow() == .transportError)
    let backoffStart = clock.now()
    clock.advanceMonotonic(by: 60)
    clock.set(backoffStart.addingTimeInterval(86400))
    #expect(await exporter.exportNow() == .skippedBackoff)

    // The monotonic window expires even if the wall clock moved backwards.
    clock.set(backoffStart.addingTimeInterval(-86400))
    clock.advanceMonotonic(by: 60)
    #expect(await exporter.exportNow() == .nonRetryableHTTPStatus(408))
    clock.set(backoffStart.addingTimeInterval(120))
    // Attempt 6 gets non-retryable 400 (dropped, never replayed).
    clock.advance(by: 60)
    #expect(await exporter.exportNow() == .nonRetryableHTTPStatus(400))
    let rejectedBody = transport.requests[6].body
    // Future tick exports a fresh cumulative snapshot with new timestamp & updated count.
    clock.advance(by: 60)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.04)
    #expect(await exporter.exportNow() == .success)
    #expect(transport.requests[7].body != rejectedBody)
    #expect(transport.requests.count == 8)
    #expect(exporter.stats.skippedBackoff == 3)
    #expect(exporter.stats.nonRetryableFailures == 2)

    // 3. Single-flight: overlapping export while one is in flight is skipped.
    let slowTransport = StubOTLPTransport { _, _ in
        try await Task.sleep(nanoseconds: 120_000_000)
        return OTLPHTTPResponse(statusCode: 200)
    }
    let slowMetrics = DaemonRPCMetrics(endpoint: endpoint, transport: slowTransport, now: clock.now)
    let slowExporter = try #require(slowMetrics.exporter)
    slowMetrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.01)

    async let first = slowExporter.exportNow()
    try await Task.sleep(nanoseconds: 25_000_000)
    let overlapping = await slowExporter.exportNow()
    let firstResult = await first

    #expect(firstResult == .success)
    #expect(overlapping == .skippedInFlight)
    #expect(slowTransport.maxConcurrent == 1)
    #expect(slowTransport.requests.count == 1)
}

@Test(arguments: [false, true], [false, true]) func retryAfterUsesOneMonotonicDeadline(
    useHTTPDate: Bool, flushAtDeadline: Bool
) async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let start = Date(timeIntervalSince1970: 1_700_000_000) // Tue, 14 Nov 2023 22:13:20 GMT
    let clock = MutableClock(start)
    let header = useHTTPDate ? "Tue, 14 Nov 2023 22:15:20 GMT" : "120"
    let transport = StubOTLPTransport { attempt, _ in
        attempt == 0 ? OTLPHTTPResponse(statusCode: 429, retryAfter: header) : OTLPHTTPResponse(statusCode: 200)
    }
    let metrics = DaemonRPCMetrics(
        endpoint: endpoint, transport: transport, now: clock.now, monotonicNow: clock.monotonicNow
    )
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)
    #expect(await exporter.exportNow() == .retryableHTTPStatus(429, retryAfter: 120))

    // A forward wall-clock jump must not release either entry point early.
    clock.set(start.addingTimeInterval(86400))
    clock.advanceMonotonic(by: 119)
    #expect(await exporter.exportNow() == .skippedBackoff)
    exporter.flushAndStopBlocking()
    #expect(transport.requests.count == 1)

    // A backwards jump must not extend the window. At the original deadline,
    // exercise each entry point independently, without first clearing the cooldown.
    clock.set(start.addingTimeInterval(-86400))
    clock.advanceMonotonic(by: 1)
    if flushAtDeadline {
        exporter.flushAndStopBlocking()
        #expect(exporter.stats.lastOutcome == .success)
    } else {
        #expect(await exporter.exportNow() == .success)
    }
    #expect(transport.requests.count == 2)
}

@Test func stoppedPeriodicGenerationsCannotExportAfterStopOrRestart() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let metrics = DaemonRPCMetrics(endpoint: endpoint, transport: transport, exportInterval: 3600)
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)
    exporter.start()
    let previous = try #require(exporter.periodicGeneration)
    exporter.stop()
    await exporter.exportPeriodicTick(generation: previous)
    #expect(transport.requests.isEmpty)

    exporter.start()
    defer { exporter.stop() }
    let current = try #require(exporter.periodicGeneration)
    #expect(current != previous)
    await exporter.exportPeriodicTick(generation: previous)
    #expect(transport.requests.isEmpty)
    await exporter.exportPeriodicTick(generation: current)
    #expect(transport.requests.count == 1)
}

@Test(.serialized, arguments: [false, true]) func stoppingInvalidatesTickWhileItPreparesSnapshot(quit: Bool) async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let metrics = DaemonRPCMetrics()
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)
    let snapshot = metrics.snapshot()
    let (started, entrance) = AsyncStream<Void>.makeStream()
    let release = DispatchSemaphore(value: 0)
    let onlyFirstSnapshot = OSAllocatedUnfairLock(initialState: true)
    let exporter = OTLPMetricsExporter(endpoint: endpoint, transport: transport, exportInterval: 3600) {
        if onlyFirstSnapshot.withLock({ first in defer { first = false }; return first }) {
            entrance.yield(())
            release.wait()
        }
        return snapshot
    }
    exporter.start()
    let generation = try #require(exporter.periodicGeneration)
    let oldTick = Task.detached { await exporter.exportPeriodicTick(generation: generation) }
    defer { entrance.finish(); release.signal(); exporter.stop() }
    var iterator = started.makeAsyncIterator()
    _ = await iterator.next()

    // The old tick has a reservation but is blocked before encoding and transport handoff.
    if quit {
        exporter.flushAndStopBlocking()
    } else {
        exporter.stop()
    }
    #expect(transport.requests.count == (quit ? 1 : 0))
    release.signal()
    await oldTick.value
    #expect(transport.requests.count == (quit ? 1 : 0))
    #expect(exporter.stats.attempts == (quit ? 1 : 0))
}

@Test func quitFlushAllowsOneFinalExportAndInvalidatesQueuedPeriodicTick() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let metrics = DaemonRPCMetrics(endpoint: endpoint, transport: transport, exportInterval: 3600)
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)
    exporter.start()
    let queued = try #require(exporter.periodicGeneration)
    exporter.flushAndStopBlocking()
    await exporter.exportPeriodicTick(generation: queued)
    #expect(exporter.periodicGeneration == nil)
    #expect(exporter.stats.lastOutcome == .success)
    #expect(transport.requests.count == 1)
}

@Test func restartAndMonotonicTimestampSemanticsAndBoundedQuitFlush() throws {
    let clock = MutableClock(Date(timeIntervalSince1970: 1_797_000_100))

    // Process launch 1
    let launch1 = DaemonRPCMetrics(serviceVersion: "0.1.0", now: clock.now)
    launch1.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.25)
    clock.advance(by: 60)
    let snap1a = launch1.snapshot()
    #expect(snap1a.startTimeUnixNano == 1_797_000_100_000_000_000)
    #expect(snap1a.timeUnixNano == 1_797_000_160_000_000_000)
    #expect(snap1a.dataPoint(operation: .list, phase: .rpc, outcome: .ok)?.count == 1)

    // Backward wall-clock jump (NTP step): time_unix_nano never moves backward
    // and never becomes less than start_time_unix_nano.
    clock.set(Date(timeIntervalSince1970: 1_797_000_050))
    launch1.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.50)
    let snap1b = launch1.snapshot()
    #expect(snap1b.startTimeUnixNano == snap1a.startTimeUnixNano)
    #expect(snap1b.timeUnixNano == snap1a.timeUnixNano)
    #expect(snap1b.dataPoint(operation: .list, phase: .rpc, outcome: .ok)?.count == 2)

    // Process restart (launch 2): new start_time_unix_nano and zero-based counts.
    clock.set(Date(timeIntervalSince1970: 1_797_000_300))
    let launch2 = DaemonRPCMetrics(serviceVersion: "0.1.0", now: clock.now)
    #expect(launch2.snapshot().isEmpty)
    launch2.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.10)
    clock.advance(by: 10)
    let snap2 = launch2.snapshot()
    #expect(snap2.startTimeUnixNano > snap1a.startTimeUnixNano)
    #expect(snap2.timeUnixNano == 1_797_000_310_000_000_000)
    #expect(snap2.dataPoint(operation: .list, phase: .rpc, outcome: .ok)?.count == 1)

    // Bounded quit flush: delivers final snapshot, and never blocks past timeout on hang.
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let fastTransport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200) }
    let quitMetrics = DaemonRPCMetrics(endpoint: endpoint, transport: fastTransport, now: clock.now)
    quitMetrics.record(operation: .detach, phase: .rpc, outcome: .ok, durationSeconds: 0.01)
    quitMetrics.flushAndStopBlocking(timeout: OTLPMetricsExporter.defaultQuitFlushTimeout)
    #expect(fastTransport.requests.count == 1)

    let hangingTransport = StubOTLPTransport { _, _ in
        try await Task.sleep(nanoseconds: 5_000_000_000)
        return OTLPHTTPResponse(statusCode: 200)
    }
    let hangMetrics = DaemonRPCMetrics(endpoint: endpoint, transport: hangingTransport, now: clock.now)
    hangMetrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.01)
    let started = ContinuousClock.now
    hangMetrics.flushAndStopBlocking(timeout: 0.12)
    let elapsed = DaemonRPCMetrics.elapsedSeconds(from: started, to: .now)
    #expect(elapsed < 0.5)
}

// MARK: - Real loopback URLSession transport tests (headers, proxy, no redirects)

@Test func urlSessionTransportDisablesProxyCookiesCacheAndRefusesRedirects() async throws {
    let transport = URLSessionOTLPTransport()
    let config = transport.sessionConfiguration
    #expect(config.httpShouldSetCookies == false)
    #expect(config.httpCookieAcceptPolicy == .never)
    #expect(config.urlCache == nil)
    #expect(config.urlCredentialStorage == nil)
    #expect(config.waitsForConnectivity == false)

    let proxyDict = try #require(config.connectionProxyDictionary as? [String: Int])
    #expect(proxyDict[kCFNetworkProxiesHTTPEnable as String] == 0)
    #expect(proxyDict[kCFNetworkProxiesHTTPSEnable as String] == 0)
    #expect(proxyDict[kCFNetworkProxiesSOCKSEnable as String] == 0)
    #expect(proxyDict[kCFNetworkProxiesProxyAutoConfigEnable as String] == 0)
    #expect(proxyDict[kCFNetworkProxiesProxyAutoDiscoveryEnable as String] == 0)

    // 1. Real loopback POST with partial_success protobuf response.
    let partialReply = encodeExportResponse(rejectedDataPoints: 1, errorMessage: "dropped test point")
    let receiver = try LoopbackHTTPTestServer(
        status: "200 OK",
        headers: [("Content-Type", "application/x-protobuf")],
        body: partialReply
    )
    defer { receiver.stop() }

    let endpoint = try #require(
        OTLPMetricsEndpoint.parse("http://127.0.0.1:\(receiver.port)/v1/metrics")
    )
    let metrics = DaemonRPCMetrics(endpoint: endpoint, serviceVersion: "0.1.0", transport: transport)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.12)

    let outcome = await metrics.exporter?.exportNow()
    #expect(outcome == .partialSuccess(rejectedDataPoints: 1))
    #expect(receiver.requests.count == 1)
    let req = try #require(receiver.requests.first)
    #expect(req.requestLine == "POST /v1/metrics HTTP/1.1")
    #expect(req.headers["content-type"] == "application/x-protobuf")
    #expect(!req.body.isEmpty)

    // 2. Real HTTP 302 redirect MUST NOT be followed.
    let redirectTarget = try LoopbackHTTPTestServer(status: "200 OK")
    defer { redirectTarget.stop() }
    let redirector = try LoopbackHTTPTestServer(
        status: "302 Found",
        headers: [("Location", "http://127.0.0.1:\(redirectTarget.port)/stolen")]
    )
    defer { redirector.stop() }

    let redirectEndpoint = try #require(
        OTLPMetricsEndpoint.parse("http://127.0.0.1:\(redirector.port)/v1/metrics")
    )
    let redirectMetrics = DaemonRPCMetrics(endpoint: redirectEndpoint, transport: transport)
    redirectMetrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.05)

    let redirectOutcome = await redirectMetrics.exporter?.exportNow()
    #expect(redirectOutcome == .nonRetryableHTTPStatus(302))
    #expect(redirector.requests.count == 1)
    #expect(redirectTarget.requests.isEmpty)
}


@Test func exporterRejectsHTTPAuthenticationWithoutCredentialsOrRetryCooldown() async throws {
    let receiver = try LoopbackHTTPTestServer(
        status: "401 Unauthorized",
        headers: [("WWW-Authenticate", "Basic realm=\"fake-metrics\""), ("Retry-After", "120")]
    )
    defer { receiver.stop() }
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:\(receiver.port)/v1/metrics"))
    let metrics = DaemonRPCMetrics(endpoint: endpoint)
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)

    #expect(await exporter.exportNow() == .nonRetryableHTTPStatus(401))
    #expect(receiver.requests.count == 1)
    #expect(await exporter.exportNow() == .nonRetryableHTTPStatus(401))
    #expect(receiver.requests.count == 2)
    #expect(receiver.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
    #expect(exporter.stats.nonRetryableFailures == 2)
    #expect(exporter.stats.transportErrors == 0)
    #expect(exporter.stats.skippedBackoff == 0)
}

@Test func urlSessionTransportBoundsDeclaredAndChunkedSuccessBodies() async throws {
    let transport = URLSessionOTLPTransport()
    let limit = 64 * 1024
    for chunked in [false, true] {
        let receiver = try LoopbackHTTPTestServer(body: Data(count: limit + 1), chunked: chunked)
        defer { receiver.stop() }
        let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:\(receiver.port)/v1/metrics"))
        await #expect(throws: URLSessionOTLPTransport.TransportError.responseTooLarge) {
            try await transport.post(body: Data([1]), to: endpoint, timeout: 2)
        }
        #expect(receiver.requests.count == 1)
    }
}

@Test func urlSessionTransportTimesOutEvenWhenBytesKeepArriving() async throws {
    let receiver = try LoopbackHTTPTestServer(body: Data(count: 100), byteDelay: 0.05)
    defer { receiver.stop() }
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:\(receiver.port)/v1/metrics"))
    // HTTP idle timeout and the whole-request deadline may race under load.
    // Both must produce the same timeout classification.
    await #expect(throws: URLSessionOTLPTransport.TransportError.timedOut) {
        try await URLSessionOTLPTransport().post(body: Data([1]), to: endpoint, timeout: 0.35)
    }
    #expect(receiver.requests.count == 1)
}

@Test func urlSessionTransportReportsIdleTimeoutAsDeadlineTimeout() async throws {
    let receiver = try LoopbackHTTPTestServer(body: Data([1, 2]), byteDelay: 0.5)
    defer { receiver.stop() }
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:\(receiver.port)/v1/metrics"))
    await #expect(throws: URLSessionOTLPTransport.TransportError.timedOut) {
        try await URLSessionOTLPTransport().post(body: Data([1]), to: endpoint, timeout: 0.12)
    }
}

@Test func repeatedMaximumPartialRejectionsDoNotAccumulateOrRetainWarningText() async throws {
    let endpoint = try #require(OTLPMetricsEndpoint.parse("http://127.0.0.1:4318/v1/metrics"))
    let response = encodeExportResponse(rejectedDataPoints: .max, errorMessage: "fake untrusted warning")
    let transport = StubOTLPTransport { _, _ in OTLPHTTPResponse(statusCode: 200, body: response) }
    let metrics = DaemonRPCMetrics(endpoint: endpoint, transport: transport)
    let exporter = try #require(metrics.exporter)
    metrics.record(operation: .list, phase: .rpc, outcome: .ok, durationSeconds: 0.02)
    for _ in 0..<2 {
        #expect(await exporter.exportNow() == .partialSuccess(rejectedDataPoints: .max))
    }
    #expect(exporter.stats.partialSuccesses == 2)
    #expect(exporter.stats.lastOutcome == .partialSuccess(rejectedDataPoints: .max))
    #expect(!String(reflecting: exporter.stats).contains("fake untrusted warning"))
    #expect(transport.requests.count == 2)
}
