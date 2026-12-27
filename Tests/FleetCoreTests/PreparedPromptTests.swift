import Foundation
import Testing
@testable import FleetCore

@Suite struct PreparedPromptTests {
    private final class TestState: @unchecked Sendable {
        private let lock = NSLock()
        private var instant = ContinuousClock.now
        private var encodes: [Bool] = []
        private var duplications = 0

        func now() -> ContinuousClock.Instant { lock.withLock { instant } }
        func advance(_ seconds: Int) { lock.withLock { instant += .seconds(seconds) } }
        func encode(_ envelope: JSONValue) throws -> Data {
            lock.withLock { encodes.append(Thread.isMainThread) }
            return try JSONEncoder().encode(envelope)
        }
        var encoderRanOnMain: [Bool] { lock.withLock { encodes } }
        func duplicate(_ fd: Int32) -> Int32 {
            lock.withLock { duplications += 1 }
            return dup(fd)
        }
        var duplicationCount: Int { lock.withLock { duplications } }
    }

    private final class BlockedQueue: Sendable {
        let queue = DispatchQueue(label: "test.prepared-prompt")
        private let entered = TestSignal()
        private let release = DispatchSemaphore(value: 0)

        func block() async {
            queue.async { [entered, release] in
                entered.signal()
                // An ordering barrier, with a watchdog only to break a
                // deadlock if a regression starts synchronously waiting here.
                if release.wait(timeout: .now() + .seconds(30)) == .timedOut {
                    Issue.record("submission blocked on a transport queue")
                }
            }
            await entered.wait()
        }

        func unblock() { release.signal() }
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func preparesOffMainOnceAndSubmitsWithoutWaitingForEitherQueue() async throws {
        let daemon = try FakeDaemonServer()
        defer { daemon.stop() }
        let stateQueue = BlockedQueue()
        let writer = BlockedQueue()
        let state = TestState()
        let metrics = DaemonRPCMetrics()
        let client = DaemonClient(socketPath: daemon.socketPath, metrics: metrics, socketWrite: Darwin.write, queue: stateQueue.queue,
                                  writeQueue: writer.queue, preparedNow: state.now, encodePrepared: state.encode)
        try client.connect()
        defer { client.disconnect() }

        let text = String(repeating: "Hello from a fake bot.\n", count: 20_000)
        let prepared = try await client.prepare(activeSessionId: "fake-1", message: text, behavior: .steer)
        #expect(state.encoderRanOnMain == [false])
        state.advance(45)
        _ = try await client.listResponse(all: false, timeout: 10)
        #expect(daemon.commands().compactMap { $0["command"]?["type"]?.stringValue } == ["list"])
        #expect(metrics.snapshot().dataPoint(operation: .prompt, phase: .rpc, outcome: .ok) == nil)

        await writer.block()
        defer { writer.unblock() }
        await stateQueue.block()
        defer { stateQueue.unblock() }
        let gate = EventGate(activeSessionId: "fake-1", onEvent: { _ in }, onDisconnect: {})
        gate.setEventGenerations(current: "current", prior: [])
        var receipt: DaemonClient.RequestReceipt?
        #expect(gate.handoffIfNotRevoked {
            receipt = client.submit(prepared)
            return receipt != nil
        })
        #expect(client.submit(prepared) == nil)
        state.advance(2)
        gate.receiveDisconnect()
        #expect(!gate.handoffIfNotRevoked { true })
        // The MainActor could submit and its gate is free again while
        // neither transport queue has made progress.
        #expect(daemon.commands().count == 1)
        stateQueue.unblock()
        writer.unblock()
        let response = try await client.waitForResponse(try #require(receipt), timeout: 10)
        #expect(response.isExplicitResponse && response.success)
        #expect(state.encoderRanOnMain == [false])
        let commands = daemon.commands()
        #expect(commands.count == 2)
        let prompt = try #require(commands.last?["command"])
        #expect(prompt["type"] == .string("prompt"))
        #expect(prompt["message"] == .string(text))
        #expect(prompt["activeSessionId"] == .string("fake-1"))
        #expect(prompt["streamingBehavior"] == .string("steer"))
        let measure = metrics.snapshot().dataPoint(operation: .prompt, phase: .rpc, outcome: .ok)
        #expect(measure?.count == 1)
        #expect(measure?.sumSeconds == 2)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func discardCannotSendOrRegisterAPrompt() async throws {
        let daemon = try FakeDaemonServer()
        defer { daemon.stop() }
        let state = TestState()
        let metrics = DaemonRPCMetrics()
        let client = DaemonClient(socketPath: daemon.socketPath, metrics: metrics, socketWrite: Darwin.write, queue: .init(label: "test.state"),
                                  writeQueue: .init(label: "test.writer"), duplicatePreparedSocket: state.duplicate)
        try client.connect()
        defer { client.disconnect() }
        let prepared = try await client.prepare(activeSessionId: "fake-1", message: "Never send me.", behavior: .followUp)
        client.discard(prepared)
        #expect(client.submit(prepared) == nil)
        _ = try await client.listResponse(all: false, timeout: 10)
        #expect(daemon.commands().compactMap { $0["command"]?["type"]?.stringValue } == ["list"])
        #expect(state.duplicationCount == 0)
        #expect(!metrics.snapshot().rpcDataPoints.contains { $0.operation == .prompt })
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func rpcDeadlineCountsFromSubmitEvenIfWriterAndWaiterHaveNotRun() async throws {
        let daemon = try FakeDaemonServer()
        defer { daemon.stop() }
        let writer = BlockedQueue()
        let state = TestState()
        let metrics = DaemonRPCMetrics()
        let client = DaemonClient(socketPath: daemon.socketPath, metrics: metrics, socketWrite: Darwin.write, queue: .init(label: "test.state"),
                                  writeQueue: writer.queue, preparedNow: state.now)
        try client.connect()
        defer { client.disconnect() }
        let prompt = try await client.prepare(activeSessionId: "fake-1", message: "Hello", behavior: .steer)
        await writer.block()
        defer { writer.unblock() }
        let receipt = try #require(client.submit(prompt))
        state.advance(11)
        do {
            _ = try await client.waitForResponse(receipt, timeout: 10)
            Issue.record("expected a prompt response timeout")
        } catch let DaemonClient.ClientError.requestTimeout(command) {
            #expect(command == "prompt")
        }
        #expect(metrics.snapshot().dataPoint(operation: .prompt, phase: .rpc, outcome: .timeout)?.sumSeconds == 11)
        #expect(daemon.commands().isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) @MainActor func queuedWriterWontDuplicateAClosedSocketDescriptor() async throws {
        let daemon = try FakeDaemonServer()
        defer { daemon.stop() }
        let writer = BlockedQueue()
        let state = TestState()
        let client = DaemonClient(socketPath: daemon.socketPath, socketWrite: Darwin.write, queue: .init(label: "test.state"),
                                  writeQueue: writer.queue, duplicatePreparedSocket: state.duplicate)
        try client.connect()
        defer { client.disconnect() }
        let prompt = try await client.prepare(activeSessionId: "fake-1", message: "Never send me.", behavior: .steer)
        await writer.block()
        defer { writer.unblock() }
        let receipt = try #require(client.submit(prompt))
        client.disconnect()
        writer.unblock()
        do {
            _ = try await client.waitForResponse(receipt, timeout: 10)
            Issue.record("writer accepted a closed connection")
        } catch DaemonClient.ClientError.connectionClosed {}
        // A bare fd may be recycled at once. Assert the writer didn't even
        // attempt dup, rather than forcing reuse of an fd in a shared process.
        #expect(state.duplicationCount == 0)
        #expect(daemon.commands().isEmpty)
    }
}
