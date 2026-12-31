import Darwin
import Foundation
import os
import Testing
@testable import FleetCore

struct ControlTestDirectory {
    let url: URL
    var path: String { url.appendingPathComponent("control.sock").path }
    var stateURL: URL { url.appendingPathComponent("state.json") }

    init() throws {
        var template = Array("/tmp/pf-ctl.XXXXXX".utf8CString)
        url = try template.withUnsafeMutableBufferPointer { buffer in
            guard let name = mkdtemp(buffer.baseAddress!) else { throw TestSocketError.posix(errno) }
            return URL(fileURLWithPath: String(cString: name), isDirectory: true)
        }
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

private func statPath(_ path: String) -> stat? {
    var value = stat()
    return lstat(path, &value) == 0 ? value : nil
}

enum TestSocketError: Error, Equatable { case posix(Int32), failed, timeout }

// Same stall guard as the view-model tests; this is not the production HTTP deadline.
private let controlTestStallSeconds = 55

private func onSocketIOQueue<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { resume in
        DispatchQueue.global(qos: .userInitiated).async { resume.resume(with: Result(catching: operation)) }
    }
}

struct ControlTestClient: Sendable {
    let fd: Int32

    private init(_ path: String) throws {
        var address = try ControlSocketServer.address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw TestSocketError.posix(errno) }
        do {
            guard ControlSocketServer.configure(fd) else { throw TestSocketError.posix(errno) }
            var flag: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw TestSocketError.posix(errno)
            }
            guard ControlSocketServer.withAddress(&address, { Darwin.connect(fd, $0, $1) }) < 0 else {
                self.fd = fd
                return
            }
            guard errno == EINPROGRESS else { throw TestSocketError.posix(errno) }
            guard try ControlHTTP.ready(fd, events: Int16(POLLOUT), by: .now.advanced(by: .seconds(controlTestStallSeconds))) else {
                throw TestSocketError.timeout
            }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0 else {
                throw TestSocketError.posix(errno)
            }
            guard error == 0 else { throw TestSocketError.posix(error) }
            self.fd = fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private func sendBlocking(_ text: String) throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(controlTestStallSeconds))
        try Array(text.utf8).withUnsafeBytes { buffer in
            guard let bytes = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                guard try ControlHTTP.ready(fd, events: Int16(POLLOUT), by: deadline) else { throw TestSocketError.timeout }
                let sent = Darwin.send(fd, bytes + offset, buffer.count - offset, 0)
                if sent < 0 && [EINTR, EAGAIN].contains(errno) { continue }
                guard sent > 0 else { throw TestSocketError.posix(errno) }
                offset += sent
            }
        }
    }

    private func responseBlocking() throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(controlTestStallSeconds))
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while try ControlHTTP.ready(fd, events: Int16(POLLIN), by: deadline) {
            let n = recv(fd, &chunk, chunk.count, 0)
            if n < 0 && [EINTR, EAGAIN].contains(errno) { continue }
            if n < 0 && errno != ECONNRESET { throw TestSocketError.posix(errno) }
            if n <= 0 { return String(decoding: result, as: UTF8.self) }
            result.append(contentsOf: chunk.prefix(n))
        }
        throw TestSocketError.timeout
    }

    func close() { Darwin.close(fd) }

    static func connect(_ path: String, sending text: String? = nil) async throws -> Self {
        try await onSocketIOQueue {
            let client = try Self(path)
            do {
                if let text { try client.sendBlocking(text) }
                return client
            } catch {
                client.close()
                throw error
            }
        }
    }

    func send(_ text: String) async throws {
        try await onSocketIOQueue { try sendBlocking(text) }
    }

    func response() async throws -> String {
        try await onSocketIOQueue { try responseBlocking() }
    }

    static func request(_ path: String, _ text: String = get) async throws -> String {
        try await onSocketIOQueue {
            let client = try Self(path)
            defer { client.close() }
            try client.sendBlocking(text)
            return try client.responseBlocking()
        }
    }

    static let get = "GET /v1/status HTTP/1.1\r\nHost: localhost\r\n\r\n"
}

private final class CountingControlServer: Sendable {
    let server: ControlSocketServer
    private let routes: OSAllocatedUnfairLock<[ControlRoute]>
    var received: [ControlRoute] { routes.withLock { $0 } }

    init(path: String, timeout: Duration = .seconds(controlTestStallSeconds), willBind: @escaping @Sendable (String) throws -> Void = { _ in },
         didParse: @escaping @Sendable () -> Void = {},
         didEnqueue: @escaping @Sendable () -> Void = {},
         didFinish: @escaping @Sendable () -> Void = {}) {
        let routes = OSAllocatedUnfairLock(initialState: [ControlRoute]())
        self.routes = routes
        server = ControlSocketServer(path: path, readTimeout: timeout, willBind: willBind,
                                     didParse: didParse, didEnqueue: didEnqueue, didFinish: didFinish) { route in
            routes.withLock { $0.append(route) }
            return .rows(.init(visibleTab: .bots, rows: []))
        }
    }
}

private struct ProvenanceListener {
    let fd: Int32
    let lease: ControlSocketLease?
    let identity: ControlSocketLease.Identity

    init(path: String, marked: Bool) throws {
        var address = try ControlSocketServer.address(path)
        let directory = try ControlSocketDirectory(path: path)
        defer { close(directory.fd) }
        let lease = try marked ? ControlSocketLease(directory: directory) : nil
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        do {
            guard fd >= 0, ControlSocketServer.configure(fd),
                  ControlSocketServer.withAddress(&address, { bind(fd, $0, $1) }) == 0,
                  let stat = statPath(path), chmod(path, 0o600) == 0 else {
                throw TestSocketError.posix(errno)
            }
            let identity = ControlSocketLease.Identity(stat)
            try lease?.record(identity)
            guard listen(fd, 1) == 0 else { throw TestSocketError.posix(errno) }
            self.fd = fd
            self.lease = lease
            self.identity = identity
        } catch {
            if fd >= 0 { close(fd) }
            if let lease { close(lease.fd) }
            throw error
        }
    }

    func crash() {
        close(fd)
        if let lease { close(lease.fd) }
    }
}

struct ControlServerTests {
    @Test func rawAdmissionRejectsWithoutCallingProvider() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let counted = CountingControlServer(path: dir.path)
        try await counted.server.start()
        defer { counted.server.stop() }
        let headerPrefix = "GET /v1/status HTTP/1.1\r\nHost: localhost\r\nX-Fill: "
        let unterminated = headerPrefix + String(repeating: "x", count: ControlHTTP.headerLimit - headerPrefix.utf8.count)
        let cases: [(String, String, Int)] = [
            ("bare LF", "GET /v1/status HTTP/1.1\nHost: localhost\r\n\r\n", 400),
            ("bare CR", "GET /v1/status HTTP/1.1\rHost: localhost\r\n\r\n", 400),
            ("bad method", "G@T /v1/status HTTP/1.1\r\nHost: localhost\r\n\r\n", 400),
            ("double space", "GET  /v1/status HTTP/1.1\r\nHost: localhost\r\n\r\n", 400),
            ("version", "GET /v1/status HTTP/1.0\r\nHost: localhost\r\n\r\n", 400),
            ("absolute URL", "GET http://localhost/v1/status HTTP/1.1\r\nHost: localhost\r\n\r\n", 400),
            ("bad percent escape", framed("Host: localhost", target: "/v1/rows?tab=%6Q"), 400),
            ("invalid status query UTF-8", framed("Host: localhost", target: "/v1/status?%FF"), 400),
            ("invalid rows query UTF-8", framed("Host: localhost", target: "/v1/rows?tab=%FF"), 400),
            ("invalid conversation query UTF-8", framed("Host: localhost", target: "/v1/conversation?last=%C3"), 400),
            ("non-origin target", framed("Host: localhost", target: "//localhost/v1/status"), 400),
            ("missing host", "GET /v1/status HTTP/1.1\r\n\r\n", 400),
            ("duplicate host", framed("Host: localhost\r\nhOSt: localhost"), 400),
            ("invalid host", framed("Host: localhost:bad"), 400),
            ("host list", framed("Host: localhost,localhost"), 400),
            ("folded header", framed("Host: localhost\r\n x-folded: yes"), 400),
            ("invalid name", framed("Host: localhost\r\nX Bad: value"), 400),
            ("invalid value", framed("Host: localhost\r\nX-Value: \u{0000}"), 400),
            ("chunked", framed("Host: localhost\r\nTransfer-Encoding: chunked"), 400),
            ("identity", framed("Host: localhost\r\ntRansfer-encoding: identity"), 400),
            ("empty TE and CL", framed("Host: localhost\r\nTransfer-Encoding:\r\nContent-Length: 0"), 400),
            ("duplicate CL", framed("Host: localhost\r\nContent-Length: 0\r\ncontent-length: 0"), 400),
            ("comma CL", framed("Host: localhost\r\nContent-Length: 0,0"), 400),
            ("signed CL", framed("Host: localhost\r\nContent-Length: +0"), 400),
            ("non-ASCII CL", framed("Host: localhost\r\nContent-Length: ٠"), 400),
            ("empty CL", framed("Host: localhost\r\nContent-Length:"), 400),
            ("declared body", framed("Host: localhost\r\nContent-Length: 65536"), 400),
            ("oversized body", framed("Host: localhost\r\nContent-Length: 65537"), 413),
            ("oversized header", unterminated, 413),
            ("non-GET", framed("Host: localhost\r\nContent-Length: 4", method: "POST"), 405)
        ]
        // No case sends a body or half-closes. A server that waits for a body
        // or for more header data would respond 408, not the expected status.
        for (label, request, status) in cases {
            let response = try await ControlTestClient.request(dir.path, request)
            #expect(response.hasPrefix("HTTP/1.1 \(status) "), "\(label)")
            #expect(counted.received.isEmpty, "\(label)")
        }
    }

    @Test func unknownRouteAndInvalidQueryAreDistinct() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let counted = CountingControlServer(path: dir.path)
        try await counted.server.start()
        defer { counted.server.stop() }
        #expect(try await ControlTestClient.request(dir.path, framed("Host: localhost", target: "/v1/absent"))
            .hasPrefix("HTTP/1.1 404 "))
        for target in ["/v1/status?tab=bots", "/v1/rows?tab=bad", "/v1/rows?tab=bots&tab=cron",
                       "/v1/conversation?last=-1", "/v1/conversation?last=", "/v1/conversation?count=10"] {
            #expect(try await ControlTestClient.request(dir.path, framed("Host: localhost", target: target))
                .hasPrefix("HTTP/1.1 400 "), "\(target)")
        }
        #expect(counted.received.isEmpty)
    }

    @Test func validAndPipelinedRequestsCallProviderOnceEach() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let counted = CountingControlServer(path: dir.path)
        try await counted.server.start()
        defer { counted.server.stop() }
        let ordinary = try await ControlTestClient.request(dir.path)
        #expect(ordinary.hasPrefix("HTTP/1.1 200 "))
        #expect(counted.received == [.status])
        let zero = framed("Host: [::1]:8080\r\nContent-Length: \t00", target: "/v1/conversation?last=9999999999999999999999999999")
        let pipelined = try await ControlTestClient.request(dir.path, zero + ControlTestClient.get)
        #expect(pipelined.hasPrefix("HTTP/1.1 200 "))
        #expect(pipelined.components(separatedBy: "HTTP/1.1 ").count == 2)
        #expect(counted.received == [.status, .conversation(100)])
    }

    @Test func partialClientExpiresWhileAnotherSucceeds() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let counted = CountingControlServer(path: dir.path, timeout: .milliseconds(700))
        try await counted.server.start()
        defer { counted.server.stop() }
        let partial = try await ControlTestClient.connect(dir.path, sending: "GET /v1/status HTTP/1.1\r\nHost: local")
        defer { partial.close() }
        #expect(try await ControlTestClient.request(dir.path).hasPrefix("HTTP/1.1 200 "))
        #expect(try await partial.response().hasPrefix("HTTP/1.1 408 "))
        #expect(counted.received == [.status])
    }

    @Test func refusesNinthSlotAndSurvivesLostClient() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let parsed = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let counted = CountingControlServer(path: dir.path, didParse: {
            parsed.signal()
            if release.wait(timeout: .now() + .seconds(controlTestStallSeconds)) != .success {
                Issue.record("Timed out waiting for the slot witness release")
            }
        }, didFinish: { finished.signal() })
        try await counted.server.start()
        var clients: [ControlTestClient] = []
        defer {
            clients.forEach { $0.close() }
            counted.server.stop()
            for _ in 0..<8 { release.signal() }
        }
        for _ in 0..<8 {
            let client = try await ControlTestClient.connect(dir.path)
            clients.append(client)
            try await client.send(ControlTestClient.get)
            try #require(await signalReceived(parsed))
        }
        let ninth = try await ControlTestClient.connect(dir.path)
        defer { ninth.close() }
        // The server can close an over-limit socket as soon as connect returns.
        try? await ninth.send(ControlTestClient.get)
        #expect(try await ninth.response().isEmpty)
        #expect(counted.received.isEmpty)
        clients.removeLast().close() // A response will race a closed peer.
        for _ in 0..<8 { release.signal() }
        for client in clients { #expect(try await client.response().hasPrefix("HTTP/1.1 200 ")) }
        for _ in 0..<8 { try #require(await signalReceived(finished)) }
        release.signal() // The recovery request also passes through didParse.
        #expect(try await ControlTestClient.request(dir.path).hasPrefix("HTTP/1.1 200 "))
        #expect(counted.received.count == 9)
    }

    @Test func liveSecondStartCannotTakeOver() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let first = CountingControlServer(path: dir.path)
        try await first.server.start()
        defer { first.server.stop() }
        let value = try #require(statPath(dir.path))
        #expect(value.st_mode & 0o7777 == 0o600)
        #expect(try await ControlTestClient.request(dir.path).hasPrefix("HTTP/1.1 200 "))
        let other = CountingControlServer(path: dir.path)
        defer { other.server.stop() }
        #expect(await !canStart(other.server))
        #expect(identity(dir.path) == ControlSocketLease.Identity(value))
        #expect(try await ControlTestClient.request(dir.path).hasPrefix("HTTP/1.1 200 "))
        #expect(first.received == [.status, .status])
        #expect(other.received.isEmpty)
    }

    @Test(arguments: [true, false]) func fullDarwinBacklogIsNotStale(marked: Bool) async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let original = try ProvenanceListener(path: dir.path, marked: marked)
        defer { original.crash() }
        var pending: [ControlTestClient] = []
        defer { pending.forEach { $0.close() } }
        var refused = false
        for _ in 0..<128 {
            do { pending.append(try await ControlTestClient.connect(dir.path)) }
            catch TestSocketError.posix(ECONNREFUSED) { refused = true; break }
        }
        try #require(refused)
        try #require(!pending.isEmpty)
        let later = CountingControlServer(path: dir.path)
        defer { later.server.stop() }
        #expect(await !canStart(later.server))
        #expect(identity(dir.path) == original.identity)
        let listenerFD = original.fd
        let pendingCount = pending.count
        try await onSocketIOQueue {
            for _ in 0..<pendingCount {
                let draining = try #require(try Self.accepted(listenerFD))
                close(draining)
            }
        }
        let fresh = try await ControlTestClient.connect(dir.path, sending: ControlTestClient.get)
        defer { fresh.close() }
        try await onSocketIOQueue {
            let peer = try #require(try Self.accepted(listenerFD))
            defer { close(peer) }
            try #require(ControlSocketServer.configure(peer))
            #expect(try ControlHTTP.read(peer, timeout: .seconds(1)) == .status)
            ControlHTTP.sendResponse(peer, body: Data("{}".utf8))
            shutdown(peer, SHUT_RDWR)
        }
        #expect(try await fresh.response().hasPrefix("HTTP/1.1 200 "))
        #expect(later.received.isEmpty)
    }

    @Test func staleIdentityIsReclaimedButUnknownAndReplacementArePreserved() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let marked = try ProvenanceListener(path: dir.path, marked: true)
        marked.crash()
        let counted = CountingControlServer(path: dir.path)
        try await counted.server.start()
        #expect(try await ControlTestClient.request(dir.path).hasPrefix("HTTP/1.1 200 "))
        // Replace the live pathname without touching its open fd, to prove
        // stop doesn't remove the different socket or overwrite its provenance.
        try #require(unlink(dir.path) == 0)
        let replacement = try ProvenanceListener(path: dir.path, marked: false)
        defer { replacement.crash() }
        counted.server.stop()
        #expect(identity(dir.path) == replacement.identity)
        let next = CountingControlServer(path: dir.path)
        #expect(await !canStart(next.server))
        #expect(identity(dir.path) == replacement.identity)

        let unknown = dir.url.appendingPathComponent("unmarked.sock").path
        let unmarked = try ProvenanceListener(path: unknown, marked: false)
        unmarked.crash()
        #expect(await !canStart(CountingControlServer(path: unknown).server))
        #expect(identity(unknown) == unmarked.identity)
    }

    @Test func unrelatedPathsArePreserved() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let file = dir.url.appendingPathComponent("file")
        let link = dir.url.appendingPathComponent("link")
        let bytes = Data("unrelated".utf8)
        try bytes.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        for url in [file, link] {
            let before = identity(url.path)
            #expect(await !canStart(CountingControlServer(path: url.path).server))
            #expect(identity(url.path) == before)
        }
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func refusesUnsafeParentAndLeavesUnrelatedLeaseUnchanged() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let unsafe = dir.url.appendingPathComponent("shared", isDirectory: true)
        let inside = unsafe.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let originalBytes = Data("unrelated file, not a lease".utf8)
        let original = URL(fileURLWithPath: dir.path + ".lock")
        try originalBytes.write(to: original)
        try #require(chmod(original.path, 0o600) == 0)
        let leaseIdentity = identity(original.path)
        #expect(await !canStart(CountingControlServer(path: dir.path).server))
        #expect(try Data(contentsOf: original) == originalBytes)
        #expect(identity(original.path) == leaseIdentity)
        #expect(identity(dir.path) == nil)

        let alias = dir.url.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: inside)
        #expect(await !canStart(CountingControlServer(path: alias.appendingPathComponent("control.sock").path).server))
        try #require(chmod(unsafe.path, 0o777) == 0)
        #expect(await !canStart(CountingControlServer(path: inside.appendingPathComponent("control.sock").path).server))
        try #require(chmod(unsafe.path, 0o1777) == 0)
        #expect(await !canStart(CountingControlServer(path: unsafe.appendingPathComponent("control.sock").path).server))
        #expect(try FileManager.default.contentsOfDirectory(atPath: inside.path).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: unsafe.path) == ["private"])
    }

    @Test func replacementDuringBindPreservesUnrelatedSocketAndLeavesNoOrphan() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let parent = dir.url.appendingPathComponent("initial", isDirectory: true)
        let moved = dir.url.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let path = parent.appendingPathComponent("control.sock").path
        let unrelatedPath = moved.appendingPathComponent("control.sock").path
        let stagePath = OSAllocatedUnfairLock<String?>(initialState: nil)
        let unrelated = OSAllocatedUnfairLock<ProvenanceListener?>(initialState: nil)
        defer { unrelated.withLock { $0?.crash() } }
        let candidate = CountingControlServer(path: path, willBind: { stage in
            try FileManager.default.moveItem(at: parent, to: moved)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            let other = try ProvenanceListener(path: unrelatedPath, marked: false)
            unrelated.withLock { $0 = other }
            try #require(chmod(unrelatedPath, 0o640) == 0)
            stagePath.withLock { $0 = stage }
        })
        defer { candidate.server.stop() }
        await #expect(throws: ControlSocketError.pathInUse) { try await candidate.server.start() }
        let staged = try #require(stagePath.withLock { $0 })
        let other = try #require(unrelated.withLock { $0 })
        #expect(identity(path) == nil)
        #expect(identity(path + ".lock") == nil)
        #expect(identity(unrelatedPath) == other.identity)
        #expect((statPath(unrelatedPath)?.st_mode ?? 0) & 0o7777 == 0o640)
        #expect(try Data(contentsOf: URL(fileURLWithPath: unrelatedPath + ".lock")).isEmpty)
        #expect(identity(staged) == nil)
        #expect(identity(URL(fileURLWithPath: staged).deletingLastPathComponent().path) == nil)
        #expect(candidate.received.isEmpty)
    }

    @Test func cleanupDoesNotFollowReplacedParent() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let parent = dir.url.appendingPathComponent("initial", isDirectory: true)
        let moved = dir.url.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let path = parent.appendingPathComponent("control.sock").path
        let original = CountingControlServer(path: path)
        try await original.server.start()
        defer { original.server.stop() }
        try FileManager.default.moveItem(at: parent, to: moved)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let replacement = try ProvenanceListener(path: path, marked: true)
        defer { replacement.crash() }
        original.server.stop()
        #expect(identity(path) == replacement.identity)
        #expect(identity(moved.appendingPathComponent("control.sock").path) == nil)
    }

    @Test func racingStartsOnlyAdmitOneOwner() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let a = CountingControlServer(path: dir.path)
        let b = CountingControlServer(path: dir.path)
        defer { a.server.stop(); b.server.stop() }
        let ready = DispatchSemaphore(value: 0)
        let barrier = DispatchSemaphore(value: 0)
        async let startedA = startAtBarrier(a.server, ready: ready, barrier: barrier)
        async let startedB = startAtBarrier(b.server, ready: ready, barrier: barrier)
        let firstReady = await signalReceived(ready)
        let secondReady = await signalReceived(ready)
        barrier.signal()
        barrier.signal()
        try #require(firstReady && secondReady)
        let (aWon, bWon) = await (startedA, startedB)
        try #require(aWon != bWon)
        let identityBefore = try #require(identity(dir.path))
        #expect(try await ControlTestClient.request(dir.path).hasPrefix("HTTP/1.1 200 "))
        #expect((aWon ? a : b).received == [.status])
        #expect((aWon ? b : a).received.isEmpty)
        #expect(identity(dir.path) == identityBefore)
    }

    @MainActor @Test func stopUnlinksBeforeQueuedMainActorReadRuns() async throws {
        let dir = try ControlTestDirectory()
        defer { dir.remove() }
        let parsed = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let queued = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let counted = CountingControlServer(path: dir.path, didParse: {
            parsed.signal()
            if release.wait(timeout: .now() + .seconds(controlTestStallSeconds)) != .success {
                Issue.record("Timed out waiting to enqueue the stopped read")
            }
        }, didEnqueue: { queued.signal() }, didFinish: { finished.signal() })
        try await counted.server.start()
        defer {
            counted.server.stop()
            release.signal()
        }
        let idle = try await ControlTestClient.connect(dir.path)
        defer { idle.close() }
        let inFlight = try await ControlTestClient.connect(dir.path)
        defer { inFlight.close() }
        try await inFlight.send(ControlTestClient.get)
        try #require(await signalReceived(parsed))
        try stopWithQueuedRead(counted.server, release: release, queued: queued)
        #expect(identity(dir.path) == nil)
        #expect(try await idle.response().isEmpty)
        #expect(try await inFlight.response().isEmpty)
        try #require(await signalReceived(finished)) // Idle client.
        try #require(await signalReceived(finished)) // Parsed request's MainActor hop completed.
        #expect(counted.received.isEmpty)
        let successor = CountingControlServer(path: dir.path)
        // A start is legal only once the source cancellation handler closes
        // the previous listener/lease, not merely after pathname removal.
        let deadline = ContinuousClock.now.advanced(by: .seconds(controlTestStallSeconds))
        while await !canStart(successor.server) {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(15))
        }
        defer { successor.server.stop() }
        let successorReply = try await ControlTestClient.request(dir.path)
        #expect(successorReply.hasPrefix("HTTP/1.1 200 "))
        #expect(counted.received.isEmpty)
    }

    @MainActor private func stopWithQueuedRead(_ server: ControlSocketServer, release: DispatchSemaphore,
                                              queued: DispatchSemaphore) throws {
        // Let the worker queue the task only after we enter this synchronous
        // actor segment, which prevents it from reaching the provider.
        release.signal()
        try #require(queued.wait(timeout: .now() + .seconds(controlTestStallSeconds)) == .success)
        server.stop()
    }

    private func signalReceived(_ semaphore: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { resume in
            DispatchQueue.global().async {
                resume.resume(returning: semaphore.wait(timeout: .now() + .seconds(controlTestStallSeconds)) == .success)
            }
        }
    }

    private func framed(_ headers: String, target: String = "/v1/status", method: String = "GET") -> String {
        "\(method) \(target) HTTP/1.1\r\n\(headers)\r\n\r\n"
    }

    private func canStart(_ server: ControlSocketServer) async -> Bool {
        do { try await server.start(); return true }
        catch { return false }
    }

    private func startAtBarrier(_ server: ControlSocketServer, ready: DispatchSemaphore,
                                barrier: DispatchSemaphore) async -> Bool {
        await withCheckedContinuation { resume in
            DispatchQueue.global().async {
                ready.signal()
                guard barrier.wait(timeout: .now() + .seconds(controlTestStallSeconds)) == .success else { resume.resume(returning: false); return }
                Task { resume.resume(returning: await canStart(server)) }
            }
        }
    }

    private func identity(_ path: String) -> ControlSocketLease.Identity? {
        statPath(path).map(ControlSocketLease.Identity.init)
    }

    private static func accepted(_ fd: Int32) throws -> Int32? {
        guard try ControlHTTP.ready(fd, events: Int16(POLLIN), by: .now.advanced(by: .seconds(controlTestStallSeconds))) else { return nil }
        let peer = accept(fd, nil, nil)
        return peer >= 0 ? peer : nil
    }
}
