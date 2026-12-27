import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#endif

@testable import FleetCore

// Shared lifecycle for the single-client fake Unix-socket daemons used by the
// tests (issue #37). Every fake daemon in this target is built on it, so there
// is exactly one implementation of the socket-server lifecycle:
//
// - a unique full-UUID socket path, so parallel test servers can never collide;
// - one serve thread that calls `accept()` at most once and only while the
//   server has not been stopped;
// - an idempotent `stop()` that closes the listening socket exactly once, and
//   only after the serve thread can no longer call `accept()` on it. A blocked
//   `accept()` is not woken by `shutdown()` on macOS, so `stop()` first
//   connects a throw-away client to wake it.
//
// fd numbers are reused quickly across parallel tests, so a stale close could
// hit another test's freshly created socket — the root cause of the flaky
// EBADF failures in #37. Single closer per fd prevents that.
//
// Subclasses speak the daemon protocol by overriding `helloLine()` and
// `handle(line:fd:)`.

class FakeSocketDaemon: @unchecked Sendable {
    let socketPath: String
    private let listenFD: Int32
    private let lock = NSLock()
    private var stopped = false
    private var acceptDone = false
    /// Tracks the serve thread until it has stopped accepting and reading.
    private let serveLifetime = DispatchGroup()

    /// `path` pins the server to a caller-chosen socket path (a daemon's
    /// fixed per-user socket); without it a unique path is generated.
    init(pathPrefix: String, path: String? = nil) throws {
        // Full UUID (still far below the sockaddr_un sun_path limit of 104
        // bytes on macOS) so parallel tests can never collide on one path.
        self.socketPath = path ?? "/tmp/\(pathPrefix)-\(UUID().uuidString).sock"
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.socketSetupError("socket") }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            let error = Self.socketSetupError(bound != 0 ? "bind" : "listen")
            close(fd)
            throw error
        }
        self.listenFD = fd

        serveLifetime.enter()
        let thread = Thread { [weak self, serveLifetime] in
            defer { serveLifetime.leave() }
            self?.serve()
        }
        thread.name = "\(pathPrefix)-serve"
        thread.start()
    }

    deinit { stop() }

    /// Idempotent teardown. The first call closes the listening socket (only
    /// once the serve thread can no longer touch it) and unlinks the path;
    /// later calls — including the `deinit` after a test's `defer` already
    /// stopped the daemon — do nothing, so the fd is closed exactly once (#37).
    func stop() {
        let firstStop: Bool = lock.withLock {
            if stopped { return false }
            stopped = true
            return true
        }
        guard firstStop else { return }
        // Close the listening socket only once the serve thread can no longer
        // call accept() on it (an fd number is reused quickly with parallel
        // tests; a stale close could hit another test's socket — issue #37).
        if !lock.withLock({ acceptDone }) {
            wakeServeThread()
        }
        if lock.withLock({ acceptDone }) || waitForServeExit(timeout: 2) {
            close(listenFD)
        }
        unlink(socketPath)
    }

    /// Wait until the server has finished dispatching all received lines.
    func waitForServeExit(timeout: TimeInterval) -> Bool {
        serveLifetime.wait(timeout: .now() + timeout) == .success
    }

    /// The `daemon_hello` JSONL line sent to the first connecting client.
    func helloLine() -> String {
        #"{"type":"daemon_hello","protocol":{"name":"prime-agent.daemon","version":7}}"# + "\n"
    }

    /// One received JSONL line. The default ignores it.
    func handle(line: String, fd: Int32) {}

    /// Called once after the greeting, before the serve loop starts reading.
    /// Override to stall the daemon (sleep before reading) so concurrent
    /// client writes block on a full socket buffer mid-message (#60).
    func afterGreeting(fd: Int32) {}

    /// Write the whole text to the fd, retrying short writes.
    func writeAll(_ fd: Int32, _ text: String) {
        let data = Data(text.utf8)
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = Darwin.write(fd, base.advanced(by: offset), buf.count - offset)
                if n <= 0 { return }
                offset += n
            }
        }
    }

    /// Setup failure with the failing syscall and its errno, so a failed
    /// socket/bind/listen is diagnosable instead of an opaque error code.
    private static func socketSetupError(_ step: String) -> NSError {
        let code = Int32(errno)
        return NSError(
            domain: "FakeSocketDaemon",
            code: 1,
            userInfo: [
                "step": step,
                "errno": Int(code),
                "strerror": String(cString: strerror(code)),
            ]
        )
    }

    /// Connect a throw-away client so a blocked `accept()` returns.
    private func wakeServeThread() {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
        }
        _ = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        close(fd)
    }

    /// Accept at most one client, greet it, and dispatch JSONL lines to
    /// `handle(line:fd:)` until the client disconnects. Never touches the
    /// listening fd after `accept()` returns, so `stop()` may close it then.
    private func serve() {
        guard !lock.withLock({ stopped }) else { return }
        let clientFD = accept(listenFD, nil, nil)
        let greetingAllowed = lock.withLock {
            acceptDone = true
            return !stopped
        }
        guard clientFD >= 0 else { return }
        defer { close(clientFD) }
        guard greetingAllowed else { return }
        #if canImport(Darwin)
        var noSignal: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        #endif

        writeAll(clientFD, helloLine())
        afterGreeting(fd: clientFD)

        var buffer = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[..<nl], as: UTF8.self)
                buffer.removeSubrange(...nl)
                handle(line: line, fd: clientFD)
            }
            let n = read(clientFD, &chunk, chunk.count)
            guard n > 0 else { break }
            buffer.append(contentsOf: chunk[..<n])
        }
    }
}

/// Fake daemon that answers one `attach` with a caller-scripted snapshot:
/// fixed lines written before the attach response, the response `data`, and
/// fixed lines written after it. `push` writes further lines once the attach
/// script has played out. The script is static per instance, so every test
/// controls its own frame order without sleeps (issue #331).
final class ScriptedSnapshotDaemon: FakeSocketDaemon, @unchecked Sendable {
    private let linesBeforeResponse: [String]
    private let responseData: String
    private let linesAfterResponse: [String]
    private let lock = NSLock()
    private var clientFD: Int32?

    init(
        linesBeforeResponse: [String] = [],
        responseData: String,
        linesAfterResponse: [String] = []
    ) throws {
        self.linesBeforeResponse = linesBeforeResponse
        self.responseData = responseData
        self.linesAfterResponse = linesAfterResponse
        try super.init(pathPrefix: "pf-script")
    }

    /// Write one more JSONL line to the connected client.
    func push(_ line: String) {
        let fd = lock.withLock { clientFD }
        if let fd {
            writeAll(fd, line + "\n")
        }
    }

    override func handle(line: String, fd: Int32) {
        guard let data = line.data(using: .utf8),
            let envelope = try? JSONDecoder().decode(JSONValue.self, from: data),
            let id = envelope["id"]?.stringValue,
            let type = envelope["command"]?["type"]?.stringValue
        else { return }
        lock.withLock { clientFD = fd }
        switch type {
        case "attach":
            // Lines before the response arrive while the client still buffers
            // snapshot frames; the reader thread is sequential, so a
            // non-snapshot line placed before the response line is provably
            // queued in the caller's event gate before the attach call can
            // return.
            let response = #"{"type":"response","id":"\#(id)","command":"attach","success":true,"data":\#(responseData)}"#
            writeAll(fd, (linesBeforeResponse + [response] + linesAfterResponse).joined(separator: "\n") + "\n")
        default:
            writeAll(fd, #"{"type":"response","id":"\#(id)","command":"\#(type)","success":true,"data":{}}"# + "\n")
        }
    }
}
