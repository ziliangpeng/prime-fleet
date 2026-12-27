import Foundation
import Testing
@testable import FleetCore

// The discovered-socket-path cache (issue #183): discovery runs
// `prime-agent status --json`, a full subprocess round-trip that every
// roster poll and every attach/send/create/status action used to pay. The
// cache must key per resolved CLI (parallel fake CLIs never collide), reuse
// a path only while the socket file still exists, invalidate on demand, and
// recover with one re-discovery + retry when a connect fails against a
// stale path. Serialized because the cache is process-wide: a parallel
// `clearSocketPathCache` from one test would drop another test's entry.
// All CLIs here are fake bash scripts in temp directories; no real CLI or
// daemon is ever contacted.

@Suite(.serialized)
struct DaemonSocketCacheTests {
    /// A temp home like `DaemonDiscoveryTests`'s, with its own fake CLI.
    private func makeTempHome() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("pf-sockcache-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A fake `prime-agent` in `<home>/.local/bin` that counts its
    /// invocations in `countFile` and reports whatever socket path is
    /// currently written in `socketFile`, so a test can move the daemon to a
    /// new path without rewriting the script.
    private func makeCountingCLI(home: URL, countFile: URL, socketFile: URL) throws -> URL {
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("prime-agent")
        let script = """
        #!/bin/bash
        count=$(cat "\(countFile.path)" 2>/dev/null || echo 0)
        echo $((count + 1)) > "\(countFile.path)"
        echo '[{"isDefault": true, "socketPath": "'$(cat "\(socketFile.path)")'"}]'
        """
        try Data(script.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return cli
    }

    /// The environment a Finder/Dock launch inherits (minimal GUI PATH).
    private func guiEnvironment(home: URL) -> [String: String] {
        ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path]
    }

    private func cliInvocationCount(_ file: URL) -> Int {
        let text = try? String(contentsOf: file, encoding: .utf8)
        return text.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
    }

    /// A short unique socket path (well under the sockaddr_un limit) with a
    /// plain file created at it, so the cache's file-exists check passes
    /// while nothing is actually listening there.
    private func makeStaleSocketFile() throws -> String {
        let path = "/tmp/pf-sockcache-\(UUID().uuidString.prefix(8)).sock"
        try Data().write(to: URL(fileURLWithPath: path))
        return path
    }

    private func removeFile(atPath path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    /// Point the fake CLI's reported socket path at `path`.
    private func reportSocketPath(_ path: String, to file: URL) throws {
        try path.write(to: file, atomically: true, encoding: .utf8)
    }

    /// One fake CLI home: the CLI, its invocation counter, and the file the
    /// CLI reads its reported socket path from.
    private struct Fixture {
        let cli: URL
        let countFile: URL
        let socketFile: URL
    }

    private func makeFixture() throws -> Fixture {
        let home = makeTempHome()
        let countFile = home.appendingPathComponent("calls.txt")
        let socketFile = home.appendingPathComponent("socket.txt")
        let cli = try makeCountingCLI(home: home, countFile: countFile, socketFile: socketFile)
        return Fixture(cli: cli, countFile: countFile, socketFile: socketFile)
    }

    @Test func cachedSocketPathInvokesCLIOnceWhileSocketFileExists() throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let stale = try makeStaleSocketFile()
        try reportSocketPath(stale, to: fixture.socketFile)

        let environment = guiEnvironment(home: fixture.cli.deletingLastPathComponent())
        let first = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path,
            homeDirectory: fixture.cli.deletingLastPathComponent(),
            environment: environment
        )
        let second = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path,
            homeDirectory: fixture.cli.deletingLastPathComponent(),
            environment: environment
        )
        #expect(first == stale)
        #expect(second == stale)
        #expect(cliInvocationCount(fixture.countFile) == 1)
        removeFile(atPath: stale)
    }

    @Test func removedSocketFileForcesFreshDiscovery() throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let home = fixture.cli.deletingLastPathComponent()
        let environment = guiEnvironment(home: home)

        let old = try makeStaleSocketFile()
        try reportSocketPath(old, to: fixture.socketFile)
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        #expect(cliInvocationCount(fixture.countFile) == 1)

        // The daemon moved and its old socket file is gone: the cached entry
        // is no longer usable, so the next call re-runs discovery.
        let fresh = try makeStaleSocketFile()
        try reportSocketPath(fresh, to: fixture.socketFile)
        removeFile(atPath: old)
        let discovered = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        #expect(discovered == fresh)
        #expect(cliInvocationCount(fixture.countFile) == 2)
        removeFile(atPath: fresh)
    }

    @Test func invalidateCachedSocketPathForcesFreshDiscovery() throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let home = fixture.cli.deletingLastPathComponent()
        let environment = guiEnvironment(home: home)

        let old = try makeStaleSocketFile()
        try reportSocketPath(old, to: fixture.socketFile)
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)

        // Invalidation drops the entry even though the old socket file still
        // exists (a daemon restart leaving a stale file behind).
        let fresh = try makeStaleSocketFile()
        try reportSocketPath(fresh, to: fixture.socketFile)
        DaemonDiscovery.invalidateCachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        let discovered = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        #expect(discovered == fresh)
        #expect(cliInvocationCount(fixture.countFile) == 2)

        // Invalidating a CLI with nothing cached is a no-op.
        DaemonDiscovery.invalidateCachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        removeFile(atPath: old)
        removeFile(atPath: fresh)
    }

    @Test func cacheIsKeyedPerCLIAndClearDropsAllEntries() throws {
        DaemonDiscovery.clearSocketPathCache()
        let first = try makeFixture()
        let second = try makeFixture()
        let firstHome = first.cli.deletingLastPathComponent()
        let secondHome = second.cli.deletingLastPathComponent()
        let firstEnvironment = guiEnvironment(home: firstHome)
        let secondEnvironment = guiEnvironment(home: secondHome)

        let firstPath = try makeStaleSocketFile()
        let secondPath = try makeStaleSocketFile()
        try reportSocketPath(firstPath, to: first.socketFile)
        try reportSocketPath(secondPath, to: second.socketFile)

        // Two different fake CLIs cache independently: neither sees the
        // other's entry, so parallel tests with different fake CLIs cannot
        // collide.
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: first.cli.path, homeDirectory: firstHome, environment: firstEnvironment)
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: second.cli.path, homeDirectory: secondHome, environment: secondEnvironment)
        #expect(
            try DaemonDiscovery.cachedSocketPath(
                cliPath: first.cli.path, homeDirectory: firstHome, environment: firstEnvironment)
                == firstPath)
        #expect(
            try DaemonDiscovery.cachedSocketPath(
                cliPath: second.cli.path, homeDirectory: secondHome, environment: secondEnvironment)
                == secondPath)
        #expect(cliInvocationCount(first.countFile) == 1)
        #expect(cliInvocationCount(second.countFile) == 1)

        // Clearing drops both: each CLI is invoked again.
        DaemonDiscovery.clearSocketPathCache()
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: first.cli.path, homeDirectory: firstHome, environment: firstEnvironment)
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: second.cli.path, homeDirectory: secondHome, environment: secondEnvironment)
        #expect(cliInvocationCount(first.countFile) == 2)
        #expect(cliInvocationCount(second.countFile) == 2)
        removeFile(atPath: firstPath)
        removeFile(atPath: secondPath)
    }

    @Test func connectRetriesOnceOnStaleCachedSocket() throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let home = fixture.cli.deletingLastPathComponent()
        let environment = guiEnvironment(home: home)
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init())
        trace.end(.queueWait)

        // Seed the cache with a path whose file exists but nothing listens
        // on (a daemon that restarted elsewhere, leaving a stale file).
        let stale = try makeStaleSocketFile()
        try reportSocketPath(stale, to: fixture.socketFile)
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        #expect(cliInvocationCount(fixture.countFile) == 1)

        // The daemon is now live at a new path, which the CLI reports.
        let server = try FakeSocketDaemon(pathPrefix: "pf-sockcache")
        defer { server.stop() }
        try reportSocketPath(server.socketPath, to: fixture.socketFile)

        // Connect fails against the stale path, invalidates the cache,
        // re-discovers the new path, and succeeds on the one retry.
        let client = try DaemonDiscovery.connect(
            cliPath: fixture.cli.path,
            clientId: "test-cache-retry",
            timeout: 5,
            homeDirectory: home,
            environment: environment,
            trace: trace
        )
        defer { client.disconnect() }
        #expect(client.socketPath == server.socketPath)
        #expect(cliInvocationCount(fixture.countFile) == 2)
        #expect(metrics.snapshot().attachDataPoints.count == 5)
        expectTrace(metrics, .socketConnect, .first, .connectFailed)
        expectTrace(metrics, .discovery, .second)
        expectTrace(metrics, .socketConnect, .second)
        expectTrace(metrics, .hello, .second)
        removeFile(atPath: stale)
    }

    @Test func connectSurfacesErrorWhenRediscoveryReportsSamePath() throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let home = fixture.cli.deletingLastPathComponent()
        let environment = guiEnvironment(home: home)
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init())
        trace.end(.queueWait)

        // The CLI keeps reporting the same dead path: the same-path retry
        // round still runs (a daemon restart re-creates its fixed socket)
        // and also fails, so the connect error surfaces with the retry
        // observable in metrics.
        let stale = try makeStaleSocketFile()
        try reportSocketPath(stale, to: fixture.socketFile)
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)

        do {
            _ = try DaemonDiscovery.connect(
                cliPath: fixture.cli.path,
                clientId: "test-cache-same-path",
                timeout: 5,
                homeDirectory: home,
                environment: environment,
                trace: trace
            )
            Issue.record("expected connect to fail against the dead socket")
        } catch let error as DaemonClient.ClientError {
            guard case .connectFailed = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
        // One discovery for the cache seed, one for the invalidation retry.
        #expect(cliInvocationCount(fixture.countFile) == 2)
        let points = metrics.snapshot().attachDataPoints
        #expect(points.count == 5)
        expectTrace(metrics, .socketConnect, .first, .connectFailed)
        expectTrace(metrics, .discovery, .second)
        // The retry round attempted the same path again and failed too.
        expectTrace(metrics, .socketConnect, .second, .connectFailed)
        expectTrace(metrics, .total, nil, .connectFailed)
        removeFile(atPath: stale)
    }

    /// A fake `prime-agent` whose second invocation simulates a daemon
    /// restart at a fixed socket path: it flags the restart, waits until a
    /// real socket is bound at `socketPath` (the test-side listener), and
    /// only then reports that path. The first invocation reports the path
    /// immediately, while only a stale plain file sits there.
    private func makeRestartingCLI(
        home: URL, countFile: URL, socketPath: String, restartFlag: URL
    ) throws -> URL {
        let bin = home.appendingPathComponent(".local/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("prime-agent")
        let script = """
        #!/bin/bash
        count=$(cat "\(countFile.path)" 2>/dev/null || echo 0)
        echo $((count + 1)) > "\(countFile.path)"
        if [ "$((count + 1))" -ge 2 ]; then
            touch "\(restartFlag.path)"
            for _ in $(seq 1 200); do
                [ -S "\(socketPath)" ] && break
                sleep 0.05
            done
        fi
        echo '[{"isDefault": true, "socketPath": "\(socketPath)"}]'
        """
        try Data(script.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.path)
        return cli
    }

    /// Thread-safe holder for the test-side restarted daemon, so the test
    /// thread can stop what the restart thread bound.
    private final class RestartedDaemonHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var daemon: FakeSocketDaemon?

        func set(_ daemon: FakeSocketDaemon) {
            lock.withLock { self.daemon = daemon }
        }

        func stop() {
            lock.withLock {
                daemon?.stop()
                daemon = nil
            }
        }
    }

    @Test func connectRetriesSamePathWhenDaemonRestartsAtFixedSocket() throws {
        DaemonDiscovery.clearSocketPathCache()
        let home = makeTempHome()
        let countFile = home.appendingPathComponent("calls.txt")
        let restartFlag = home.appendingPathComponent("restart.flag")
        let stale = try makeStaleSocketFile()
        let cli = try makeRestartingCLI(
            home: home, countFile: countFile, socketPath: stale, restartFlag: restartFlag
        )
        let environment = guiEnvironment(home: home)
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init())
        trace.end(.queueWait)

        // A daemon restart mid-session, observed from the client as a dead
        // fixed socket path: the first attempt fails, and the CLI's second
        // invocation — the restart window — brings a live listener up at the
        // SAME fixed path before reporting it, so the same-path retry
        // connects instead of surfacing the first failure.
        let holder = RestartedDaemonHolder()
        defer { holder.stop() }
        let restartThread = Thread {
            let deadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: restartFlag.path), Date() < deadline {
                Thread.sleep(forTimeInterval: 0.01)
            }
            // The restarted daemon unlinks the stale file and re-creates its
            // fixed per-user socket.
            if let restarted = try? FakeSocketDaemon(pathPrefix: "pf-sockcache", path: stale) {
                holder.set(restarted)
            }
        }
        restartThread.name = "pf-sockcache-restart"
        restartThread.start()

        let client = try DaemonDiscovery.connect(
            cliPath: cli.path,
            clientId: "test-cache-restart",
            timeout: 5,
            homeDirectory: home,
            environment: environment,
            trace: trace
        )
        defer { client.disconnect() }
        #expect(client.socketPath == stale)
        #expect(cliInvocationCount(countFile) == 2)
        let points = metrics.snapshot().attachDataPoints
        // Unlike the seeded-cache retry test, the first discovery also runs
        // the CLI here, so its round-one point is present too.
        #expect(points.count == 6)
        expectTrace(metrics, .discovery, .first)
        expectTrace(metrics, .socketConnect, .first, .connectFailed)
        expectTrace(metrics, .discovery, .second)
        expectTrace(metrics, .socketConnect, .second)
        expectTrace(metrics, .hello, .second)
        removeFile(atPath: stale)
    }

    @Test func explicitSocketPathBypassesCacheAndCLI() throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let home = fixture.cli.deletingLastPathComponent()
        let environment = guiEnvironment(home: home)
        let metrics = DaemonRPCMetrics()
        let trace = AttachTrace(metrics: metrics, trigger: .selection, clock: .init())
        trace.end(.queueWait)

        let server = try FakeSocketDaemon(pathPrefix: "pf-sockcache")
        defer { server.stop() }

        // An explicit path connects directly: the fake CLI is never run and
        // the cache is not seeded with anything.
        let client = try DaemonDiscovery.connect(
            cliPath: fixture.cli.path,
            explicitSocketPath: server.socketPath,
            clientId: "test-cache-explicit",
            timeout: 5,
            homeDirectory: home,
            environment: environment,
            trace: trace
        )
        defer { client.disconnect() }
        #expect(client.socketPath == server.socketPath)
        #expect(cliInvocationCount(fixture.countFile) == 0)
        #expect(metrics.snapshot().attachDataPoints.count == 3)
        expectTrace(metrics, .socketConnect, .first)
        expectTrace(metrics, .hello, .first)

        // Proof the cache stayed empty: the first cached lookup still runs
        // the CLI.
        let stale = try makeStaleSocketFile()
        try reportSocketPath(stale, to: fixture.socketFile)
        let discovered = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path, homeDirectory: home, environment: environment)
        #expect(discovered == stale)
        #expect(cliInvocationCount(fixture.countFile) == 1)
        removeFile(atPath: stale)
    }

    private func expectTrace(
        _ metrics: DaemonRPCMetrics, _ phase: AttachPhase, _ round: ConnectRound?,
        _ outcome: DaemonRPCMetrics.Outcome = .ok, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        #expect(metrics.snapshot().attachDataPoint(phase: phase, trigger: .selection, round: round,
                                                  outcome: outcome)?.count == 1,
                sourceLocation: sourceLocation)
    }

    @Test func rpcMetricsSkipsDiscoveryCacheHitsAndRecordsStaleRetry() async throws {
        DaemonDiscovery.clearSocketPathCache()
        let fixture = try makeFixture()
        let home = fixture.cli.deletingLastPathComponent()
        let environment = guiEnvironment(home: home)

        let metrics = DaemonRPCMetrics()

        let stale = try makeStaleSocketFile()
        defer { removeFile(atPath: stale) }
        try reportSocketPath(stale, to: fixture.socketFile)

        // Cold miss records one discovery subprocess; warm hit records none.
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path,
            homeDirectory: home,
            environment: environment,
            metrics: metrics
        )
        _ = try DaemonDiscovery.cachedSocketPath(
            cliPath: fixture.cli.path,
            homeDirectory: home,
            environment: environment,
            metrics: metrics
        )

        // Move daemon to live server and connect: stale socket fails connect,
        // re-discovers, and succeeds on retry.
        let server = try FakeSocketDaemon(pathPrefix: "pf-sockcache-metrics")
        defer { server.stop() }
        try reportSocketPath(server.socketPath, to: fixture.socketFile)

        let client = try DaemonDiscovery.connect(
            cliPath: fixture.cli.path,
            clientId: "test-cache-metrics",
            timeout: 5,
            homeDirectory: home,
            environment: environment,
            metrics: metrics
        )
        client.disconnect()

        let snap = metrics.snapshot()
        #expect(snap.rpcDataPoints.isEmpty)
        #expect(snap.dataPoint(operation: .discover, phase: .discovery, outcome: .ok)?.count == 2)
        #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .connectFailed)?.count == 1)
        #expect(snap.dataPoint(operation: .connect, phase: .socketConnect, outcome: .ok)?.count == 1)
        #expect(snap.dataPoint(operation: .connect, phase: .helloHandshake, outcome: .ok)?.count == 1)
        #expect(snap.phaseDataPoints.count == 4)

        let encoded = OTLPMetricsEncoder.encode(snap)
        #expect(!encoded.isEmpty)
        #expect(encoded.range(of: Data(stale.utf8)) == nil)
        #expect(encoded.range(of: Data(server.socketPath.utf8)) == nil)
    }
}
