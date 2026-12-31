import Darwin
import Foundation

public enum ControlSocketConfiguration {
    public static let enabledKey = "agentControlEnabled"

    public static func isEnabled(isDemo: Bool, defaults: UserDefaults) -> Bool {
        isDemo || defaults.bool(forKey: enabledKey)
    }

    public static func path(
        stateURL: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let override = environment["PRIME_FLEET_CONTROL_SOCKET"], !override.isEmpty {
            return URL(fileURLWithPath: override).path
        }
        return stateURL.deletingLastPathComponent().appendingPathComponent("control.sock").path
    }
}

enum ControlSocketError: Error, CustomStringConvertible {
    case invalidPath, pathInUse, stopped
    case posix(String, Int32)

    var description: String {
        switch self {
        case .invalidPath: "Invalid or overlong control socket path"
        case .pathInUse: "Control socket path ownership could not be established"
        case .stopped: "Control server already stopped"
        case let .posix(step, code): "Control socket \(step) failed (errno \(code))"
        }
    }
}

/// Queue owns descriptors and lifecycle; workers own connection I/O.
public final class ControlSocketServer: @unchecked Sendable {
    private struct Listener {
        let source: any DispatchSourceRead
        let identity: ControlSocketLease.Identity
        let lease: ControlSocketLease
    }

    private let queue = DispatchQueue(label: "prime-fleet-control")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let path: String
    private let readTimeout: Duration
    private let snapshot: @MainActor @Sendable (ControlRoute) -> ControlSnapshot
    private let didParse: @Sendable () -> Void
    private let didFinish: @Sendable () -> Void
    private let stopped = NSLock()
    private var stoppedValue = false  // guarded by stopped, including inside the MainActor hop
    private var listener: Listener?
    private var clients: Set<Int32> = []

    public convenience init(path: String, reads: ControlReads) {
        self.init(path: path, readTimeout: .seconds(5), snapshot: reads.snapshot)
    }

    init(path: String, readTimeout: Duration, didParse: @escaping @Sendable () -> Void = {},
         didFinish: @escaping @Sendable () -> Void = {}, snapshot: @escaping @MainActor @Sendable (ControlRoute) -> ControlSnapshot) {
        self.path = path
        self.readTimeout = readTimeout
        self.snapshot = snapshot
        self.didParse = didParse
        self.didFinish = didFinish
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    public func start() async throws {
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            queue.async { resume.resume(with: Result { try self.startListening() }) }
        }
    }

    public func stop() {
        let first = stopped.withLock {
            guard !stoppedValue else { return false }
            stoppedValue = true
            return true
        }
        // A concurrent second stop still waits for the queue so returning
        // from stop means the named endpoint is gone.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            if first || listener != nil { stopListening() }
        } else {
            queue.sync { if first || listener != nil { stopListening() } }
        }
    }

    private var isStopped: Bool { stopped.withLock { stoppedValue } }

    private func stopListening() {
        if let listener {
            _ = listener.lease.removeSocket(path, matching: listener.identity)
            listener.source.cancel() // Cancel handler alone closes fd and lease.
            self.listener = nil
        }
        for fd in clients { shutdown(fd, SHUT_RDWR) }
    }

    private func startListening() throws {
        guard !isStopped else { throw ControlSocketError.stopped }
        guard listener == nil else { return }
        var address = try Self.address(path)
        try FileManager.default.createDirectory(
            at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let lease = try ControlSocketLease(socketPath: path)
        var fd: Int32 = -1
        var bound: ControlSocketLease.Identity?
        do {
            if let existing = ControlSocketLease.statPath(path) {
                let identity = ControlSocketLease.Identity(existing)
                guard existing.st_mode & S_IFMT == S_IFSOCK, existing.st_uid == geteuid(),
                      lease.proves(identity), Self.probeRefused(&address),
                      lease.removeSocket(path, matching: identity) else { throw ControlSocketError.pathInUse }
            }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw ControlSocketError.posix("create listener", errno) }
            guard Self.configure(fd), lease.isCurrent else {
                throw ControlSocketError.posix("configure listener", errno)
            }
            let result = Self.withAddress(&address) { bind(fd, $0, $1) }
            guard result == 0 else { throw ControlSocketError.posix("bind", errno) }
            guard let value = ControlSocketLease.statPath(path), value.st_mode & S_IFMT == S_IFSOCK,
                  value.st_uid == geteuid() else { throw ControlSocketError.pathInUse }
            let identity = ControlSocketLease.Identity(value)
            bound = identity
            try lease.record(identity)
            guard lease.isCurrent, chmod(path, 0o600) == 0,
                  let checked = ControlSocketLease.statPath(path), ControlSocketLease.Identity(checked) == identity,
                  checked.st_mode & 0o7777 == 0o600 else { throw ControlSocketError.pathInUse }
            guard listen(fd, 8) == 0 else { throw ControlSocketError.posix("listen", errno) }
            let handle = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: handle, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptBatch(handle) }
            source.setCancelHandler { close(handle); close(lease.fd) }
            listener = Listener(source: source, identity: identity, lease: lease)
            source.activate()
        } catch {
            if let bound { _ = lease.removeSocket(path, matching: bound) }
            if fd >= 0 { close(fd) }
            close(lease.fd)
            throw error
        }
    }

    private func acceptBatch(_ fd: Int32) {
        for _ in 0..<16 {
            guard !isStopped else { return }
            let client = accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                return
            }
            var uid: uid_t = 0
            var gid: gid_t = 0
            var noSignal: Int32 = 1
            guard clients.count < 8, getpeereid(client, &uid, &gid) == 0, uid == geteuid(),
                  Self.configure(client),
                  setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)) == 0
            else { close(client); continue }
            clients.insert(client)
            DispatchQueue.global(qos: .userInitiated).async { self.receive(client) }
        }
    }

    private func receive(_ fd: Int32) {
        do {
            guard let route = try ControlHTTP.read(fd, timeout: readTimeout) else { finish(fd); return }
            didParse()
            Task { @MainActor in
                guard !self.isStopped else { self.finish(fd); return }
                let result = self.snapshot(route)
                DispatchQueue.global(qos: .userInitiated).async {
                    do { ControlHTTP.sendResponse(fd, body: try result.encode()) }
                    catch { self.sendError(.internalError, to: fd) }
                    self.finish(fd)
                }
            }
        } catch {
            if !isStopped { sendError(error as? ControlHTTPError ?? .badRequest, to: fd) }
            finish(fd)
        }
    }

    private func finish(_ fd: Int32) {
        queue.async {
            self.clients.remove(fd)
            close(fd)
            self.didFinish()
        }
    }

    private func sendError(_ error: ControlHTTPError, to fd: Int32) {
        let body = Data("{\"error\":\"\(error.status.1)\"}".utf8)
        ControlHTTP.sendResponse(fd, body: body, error: error)
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes[0] == 47, !bytes.contains(0),
              bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ControlSocketError.invalidPath
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    static func withAddress<T>(
        _ address: inout sockaddr_un, _ perform: (UnsafePointer<sockaddr>, socklen_t) -> T
    ) -> T {
        withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                perform($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    static func configure(_ fd: Int32) -> Bool {
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
    }

    private static func probeRefused(_ address: inout sockaddr_un) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard configure(fd) else { return false }
        guard withAddress(&address, { connect(fd, $0, $1) }) < 0 else { return false }
        let code = errno
        guard code == EINPROGRESS else { return code == ECONNREFUSED }
        guard (try? ControlHTTP.ready(fd, events: Int16(POLLOUT), by: .now.advanced(by: .milliseconds(250)))) == true
        else { return false }
        var status: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &status, &length) == 0 && status == ECONNREFUSED
    }
}
