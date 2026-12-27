import Darwin
import Dispatch
import Foundation

/// A blocking caller waits for a result, not for the owner to clean up. Only
/// the owner queue ever observes or operates on the child PID and pipe FDs.
struct ChildProcessRunner: Sendable {
    struct Output: Sendable {
        let stdout: Data
        let stderr: Data
        let status: Int32
    }

    enum Failure: Error, Equatable {
        case timedOut, outputLimit, system(Int32)
    }

    struct Command: Sendable {
        let executable: String
        let arguments: [String]
        let environment: [String: String]
    }

    struct Calls: Sendable {
        var spawn: @Sendable (Command, Int32, Int32) -> Result<pid_t, Failure> = ChildProcessRunner.spawn
        var reap: @Sendable (pid_t) -> Result<Int32?, Failure> = { pid in
            var status: Int32 = 0
            let waited = waitpid(pid, &status, WNOHANG)
            if waited == pid { return .success(status) }
            if waited == 0 { return .success(nil) }
            return .failure(.system(errno))
        }
        var signal: @Sendable (pid_t, Int32) -> Void = { _ = kill($0, $1) }
        var read: @Sendable (Int32, UnsafeMutableRawBufferPointer) -> Result<Int, Failure> = { fd, buffer in
            let count = Darwin.read(fd, buffer.baseAddress!, buffer.count)
            return count < 0 ? .failure(.system(errno)) : .success(count)
        }
        var close: @Sendable (Int32) -> Void = { _ = Darwin.close($0) }
        var watchExit: @Sendable (pid_t, DispatchQueue, @escaping @Sendable () -> Void) -> (@Sendable () -> Void) = {
            pid, queue, onExit in
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler(handler: onExit)
            source.activate()
            return { source.cancel() }
        }
    }

    /// DispatchTime is uptime on macOS: it advances while awake, not during sleep.
    struct Clock: Sendable {
        var now: @Sendable () -> DispatchTime = { .now() }
        var schedule: @Sendable (DispatchTime, @escaping @Sendable () -> Void) -> Void = { time, action in
            deadlineQueue.asyncAfter(deadline: time, execute: action)
        }
    }

    static let limitSeconds = 10
    private static let deadlineQueue = DispatchQueue(label: "primefleet.discovery.deadline", qos: .utility)
    private static let outputLimit = 1_048_576
    var calls = Calls()
    var clock = Clock()

    /// `limit` is the completion bound for this run (deadline = now + limit);
    /// the default matches `limitSeconds`. Injecting a shorter bound lets
    /// tests exercise the real deadline path without 10 s of wall clock.
    func run(
        _ command: Command,
        limit: DispatchTimeInterval = .seconds(limitSeconds)
    ) throws -> Output {
        let slot = Slot(deadline: clock.now() + limit, now: clock.now)
        let owner = Owner(calls: calls, clock: clock, slot: slot)
        clock.schedule(slot.deadline) { [weak owner] in owner?.expire() }
        owner.queue.async { owner.start(command) }
        return try slot.wait().get()
    }

    private final class Slot: @unchecked Sendable {
        let deadline: DispatchTime
        private let now: @Sendable () -> DispatchTime
        private let lock = NSLock()
        private let ready = DispatchSemaphore(value: 0)
        private var result: Result<Output, Failure>?

        init(deadline: DispatchTime, now: @escaping @Sendable () -> DispatchTime) {
            self.deadline = deadline
            self.now = now
        }

        var pending: Bool { lock.withLock { result == nil } }

        @discardableResult
        func finish(_ value: Result<Output, Failure>) -> Bool {
            let won = lock.withLock {
                guard result == nil else { return false }
                result = now() >= deadline ? .failure(.timedOut) : value
                return true
            }
            if won { ready.signal() }
            return won
        }

        func wait() -> Result<Output, Failure> {
            ready.wait()
            return lock.withLock { result! }
        }
    }

    private final class Owner: @unchecked Sendable {
        let queue = DispatchQueue(label: "primefleet.discovery.child", qos: .utility)
        private let calls: Calls
        private let clock: Clock
        private let slot: Slot
        private var pid: pid_t?
        private var cancelExitWatch: (@Sendable () -> Void)?
        private var exitEventReceived = false
        private var status: Int32?
        private var stopping = false
        private var reads: [DispatchSourceRead?] = [nil, nil]
        private var output = [Data(), Data()]

        init(calls: Calls, clock: Clock, slot: Slot) {
            self.calls = calls
            self.clock = clock
            self.slot = slot
        }

        func expire() {
            if slot.finish(.failure(.timedOut)) { queue.async { self.stop() } }
        }

        func start(_ command: Command) {
            guard slot.pending, clock.now() < slot.deadline else { expire(); return }
            do {
                let launched = try launch(command).get()
                pid = launched
                cancelExitWatch = calls.watchExit(launched, queue) { self.handleExitEvent() }
                if !slot.pending { stop() } else { checkExit() }
            } catch let failure as Failure {
                fail(failure)
            } catch {
                fail(.system(EIO))
            }
        }

        private func launch(_ command: Command) throws -> Result<pid_t, Failure> {
            let stdout = try makePipe(at: 0)
            defer { calls.close(stdout) }
            let stderr = try makePipe(at: 1)
            defer { calls.close(stderr) }
            guard slot.pending, clock.now() < slot.deadline else { return .failure(.timedOut) }
            return calls.spawn(command, stdout, stderr)
        }

        private func makePipe(at index: Int) throws -> Int32 {
            var fds: [Int32] = [-1, -1]
            guard pipe(&fds) == 0 else { throw Failure.system(errno) }
            do {
                for i in fds.indices {
                    if fds[i] <= STDERR_FILENO {
                        let moved = fcntl(fds[i], F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                        guard moved >= 0 else { throw Failure.system(errno) }
                        calls.close(fds[i])
                        fds[i] = moved
                    } else if fcntl(fds[i], F_SETFD, FD_CLOEXEC) < 0 {
                        throw Failure.system(errno)
                    }
                }
                guard fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0 else { throw Failure.system(errno) }
            } catch {
                fds.forEach(calls.close)
                throw error
            }
            let fd = fds[0]
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            let close = calls.close
            source.setCancelHandler { close(fd) }
            source.setEventHandler { self.drain(index); self.checkExit() }
            reads[index] = source
            source.activate()
            return fds[1]
        }

        private func drain(_ index: Int) {
            guard let source = reads[index] else { return }
            var buffer = [UInt8](repeating: 0, count: 16_384)
            // Nonblocking plus the combined cap bounds even the drain after
            // exit when a descendant is still writing to an inherited pipe.
            while slot.pending {
                switch buffer.withUnsafeMutableBytes({ calls.read(Int32(source.handle), $0) }) {
                case let .success(count) where count > 0:
                    guard output[0].count + output[1].count + count <= outputLimit else {
                        fail(.outputLimit)
                        return
                    }
                    output[index].append(contentsOf: buffer.prefix(count))
                case .success:
                    closeReader(index)
                    return
                case .failure(.system(EINTR)):
                    continue
                case .failure(.system(EAGAIN)):
                    return
                case let .failure(error):
                    fail(error)
                    return
                }
            }
        }

        private func closeReader(_ index: Int) {
            reads[index]?.cancel()
            reads[index] = nil
        }

        private func closeReaders() { for index in reads.indices { closeReader(index) } }

        /// Returns true only while a known, unreaped child can still exist.
        private func childRemains() -> Bool {
            guard let pid else { return false }
            while true {
                switch calls.reap(pid) {
                case .success(nil): return true
                case let .success(waitStatus?):
                    status = waitStatus
                    clearChild()
                    return false
                case .failure(.system(EINTR)): continue
                case let .failure(error):
                    clearChild()
                    slot.finish(.failure(error))
                    closeReaders()
                    return false
                }
            }
        }

        private func clearChild() {
            pid = nil
            cancelExitWatch?()
            cancelExitWatch = nil
        }

        private func handleExitEvent() {
            guard !exitEventReceived else { return }
            exitEventReceived = true
            checkExit(reprobeIfRunning: true)
        }

        private func checkExit(reprobeIfRunning: Bool = false) {
            if childRemains() {
                // Darwin's exit notification can arrive before waitpid can
                // reap. There may be no further pipe events, even after KILL.
                if reprobeIfRunning {
                    clock.schedule(clock.now() + .milliseconds(1)) { [weak self] in
                        guard let self else { return }
                        self.queue.async { self.checkExit(reprobeIfRunning: true) }
                    }
                }
                return
            }
            guard let status, !stopping, slot.pending else { return }
            for index in reads.indices { drain(index) }
            closeReaders()
            slot.finish(.success(Output(stdout: output[0], stderr: output[1], status: status)))
        }

        private func fail(_ reason: Failure) {
            slot.finish(.failure(reason))
            stop()
        }

        private func stop() {
            guard !stopping else { return }
            stopping = true
            closeReaders()
            guard childRemains(), let pid else { return }
            calls.signal(pid, SIGTERM)
            clock.schedule(clock.now() + .seconds(1)) { [weak self] in
                guard let self else { return }
                self.queue.async {
                    if self.childRemains(), let pid = self.pid { self.calls.signal(pid, SIGKILL) }
                }
            }
        }
    }

    private static func spawn(_ command: Command, stdout: Int32, stderr: Int32) -> Result<pid_t, Failure> {
        func check(_ code: Int32) throws(Failure) {
            guard code == 0 else { throw .system(code) }
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        do {
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
            try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
            try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))

            var mask = sigset_t()
            sigemptyset(&mask)
            var defaults = sigset_t()
            sigfillset(&defaults)
            sigdelset(&defaults, SIGKILL)
            sigdelset(&defaults, SIGSTOP)
            try check(posix_spawnattr_setsigmask(&attributes, &mask))
            try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
            try check(posix_spawnattr_setflags(&attributes, Int16(
                POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
            )))

            var argv = ([command.executable] + command.arguments).map { strdup($0) } + [nil]
            var envp = command.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
            defer { argv.forEach { free($0) }; envp.forEach { free($0) } }
            guard !argv.dropLast().contains(nil), !envp.dropLast().contains(nil) else { return .failure(.system(ENOMEM)) }
            var child: pid_t = 0
            try check(posix_spawn(&child, command.executable, &actions, &attributes, &argv, &envp))
            return .success(child)
        } catch {
            return .failure(error)
        }
    }
}
