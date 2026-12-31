import Darwin
import Foundation

public enum ControlSocketConfiguration {
    public static let enabledKey = "agentControlEnabled"

    public static func isEnabled(isDemo: Bool, defaults: UserDefaults) -> Bool {
        isDemo || defaults.bool(forKey: enabledKey)
    }

    public static func path(
        stateURL: URL, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let override = environment["PRIME_FLEET_CONTROL_SOCKET"], !override.isEmpty {
            return validSocketPath(override) ? override : nil
        }
        let state = environment["PRIME_FLEET_STATE"].flatMap { $0.isEmpty ? nil : $0 } ?? stateURL.path
        guard let parts = components(state) else { return nil }
        let path = "/" + (parts.dropLast() + ["control.sock"]).joined(separator: "/")
        return validSocketPath(path) ? path : nil
    }

    static func components(_ path: String) -> [String]? {
        let bytes = path.utf8
        guard bytes.first == 47, !bytes.contains(0) else { return nil }
        let parts = bytes.dropFirst().split(separator: 47, omittingEmptySubsequences: false)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && !$0.elementsEqual([46]) && !$0.elementsEqual([46, 46]) })
        else { return nil }
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }

    static func validSocketPath(_ path: String) -> Bool {
        path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) && components(path) != nil
    }
}

enum ControlSocketError: Error, Equatable, CustomStringConvertible {
    case invalidPath, unsafeDirectory, pathInUse, crossVolume, stopped
    case posix(String, Int32)

    var description: String {
        switch self {
        case .invalidPath: "Invalid or overlong control socket path"
        case .unsafeDirectory: "Unsafe control socket directory"
        case .pathInUse: "Control socket path ownership could not be established"
        case .crossVolume: "Control socket must be on the same volume as /private/tmp"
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
        let directory: ControlSocketDirectory
    }

    private let queue = DispatchQueue(label: "prime-fleet-control")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let path: String
    private let readTimeout: Duration
    private let snapshot: @MainActor @Sendable (ControlRoute) -> ControlSnapshot
    private let willBind: @Sendable (String) throws -> Void
    private let didParse: @Sendable () -> Void
    private let didEnqueue: @Sendable () -> Void
    private let didFinish: @Sendable () -> Void
    private let stopped = NSLock()
    private var stoppedValue = false  // guarded by stopped, including inside the MainActor hop
    private var listener: Listener?
    private var clients: Set<Int32> = []

    public convenience init(path: String, reads: ControlReads) {
        self.init(path: path, readTimeout: .seconds(5), snapshot: reads.snapshot)
    }

    init(path: String, readTimeout: Duration, willBind: @escaping @Sendable (String) throws -> Void = { _ in },
         didParse: @escaping @Sendable () -> Void = {},
         didEnqueue: @escaping @Sendable () -> Void = {},
         didFinish: @escaping @Sendable () -> Void = {}, snapshot: @escaping @MainActor @Sendable (ControlRoute) -> ControlSnapshot) {
        self.path = path
        self.readTimeout = readTimeout
        self.snapshot = snapshot
        self.willBind = willBind
        self.didParse = didParse
        self.didEnqueue = didEnqueue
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
            _ = listener.directory.removeSocket(matching: listener.identity)
            listener.source.cancel() // Cancel handler alone closes fd and lease.
            self.listener = nil
        }
        for fd in clients { shutdown(fd, SHUT_RDWR) }
    }

    private func startListening() throws {
        guard !isStopped else { throw ControlSocketError.stopped }
        guard listener == nil else { return }
        guard ControlSocketConfiguration.validSocketPath(path) else { throw ControlSocketError.invalidPath }
        let directory = try ControlSocketDirectory(path: path)
        var lease: ControlSocketLease?
        var fd: Int32 = -1
        var published: ControlSocketLease.Identity?
        do {
            let held = try ControlSocketLease(directory: directory)
            lease = held
            let stage = try ControlSocketStage()
            defer { stage.closeDirectory() }
            if let existing = directory.socket {
                let identity = ControlSocketLease.Identity(existing)
                guard existing.st_mode & S_IFMT == S_IFSOCK, existing.st_uid == geteuid(), held.proves(identity),
                      try stage.probe(directory: directory, matching: identity, refused: Self.probeRefused),
                      directory.matches(path: path), held.removeStaleSocket(matching: identity)
                else { throw ControlSocketError.pathInUse }
            }
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw ControlSocketError.posix("create listener", errno) }
            guard Self.configure(fd) else { throw ControlSocketError.posix("configure listener", errno) }
            guard held.isCurrent, directory.matches(path: path) else { throw ControlSocketError.pathInUse }
            var address = try Self.address(stage.listenerPath)
            try willBind(stage.listenerPath)
            let result = Self.withAddress(&address) { bind(fd, $0, $1) }
            guard result == 0 else { throw ControlSocketError.posix("bind staged listener", errno) }
            let identity = try stage.listenerIdentity()
            defer { stage.removeListener(matching: identity) }
            try stage.secureListener(matching: identity)
            guard listen(fd, 8) == 0 else { throw ControlSocketError.posix("listen", errno) }
            guard held.isCurrent, directory.matches(path: path) else { throw ControlSocketError.pathInUse }
            // Record before publishing so even a crash immediately after
            // the rename leaves the named socket with a matching lease.
            try held.record(identity)
            try stage.publish(to: directory, matching: identity)
            published = identity
            guard held.isCurrent, directory.matches(path: path),
                  directory.socket.map(ControlSocketLease.Identity.init) == identity
            else { throw ControlSocketError.pathInUse }
            let handle = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: handle, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptBatch(handle) }
            source.setCancelHandler { close(handle); close(held.fd); close(directory.fd) }
            listener = Listener(source: source, identity: identity, directory: directory)
            source.activate()
        } catch {
            if let published { _ = directory.removeSocket(matching: published) }
            if fd >= 0 { close(fd) }
            if let lease { close(lease.fd) }
            close(directory.fd)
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
            didEnqueue()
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
        guard ControlSocketConfiguration.validSocketPath(path) else {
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
