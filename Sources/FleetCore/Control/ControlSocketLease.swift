import Darwin
import Foundation

struct ControlSocketLease: Sendable {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ value: stat) {
            device = value.st_dev
            inode = value.st_ino
            birthSeconds = value.st_birthtimespec.tv_sec
            birthNanoseconds = value.st_birthtimespec.tv_nsec
        }

        var bytes: Data {
            Data("1 \(device) \(inode) \(birthSeconds) \(birthNanoseconds)\n".utf8)
        }
    }

    let fd: Int32
    private let path: String
    private let identity: Identity

    init(socketPath: String) throws {
        path = socketPath + ".lock"
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw ControlSocketError.posix("open lease", errno) }
        var value = stat()
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw ControlSocketError.posix("lock lease", errno)
            }
            guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
                  value.st_mode & 0o7777 == 0o600, value.st_uid == geteuid(), value.st_nlink == 1,
                  Self.statPath(path).map(Identity.init) == Identity(value) else {
                throw ControlSocketError.pathInUse
            }
        } catch {
            close(fd)
            throw error
        }
        self.fd = fd
        identity = Identity(value)
    }

    var isCurrent: Bool { Self.statPath(path).map(Identity.init) == identity }

    func proves(_ socket: Identity) -> Bool {
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = pread(fd, &bytes, bytes.count, 0)
        return count > 0 && count < bytes.count && Data(bytes.prefix(count)) == socket.bytes
    }

    func record(_ socket: Identity) throws {
        let bytes = socket.bytes
        guard ftruncate(fd, 0) == 0,
              bytes.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else {
            throw ControlSocketError.posix("write lease", errno)
        }
    }

    func removeSocket(_ path: String, matching socket: Identity) -> Bool {
        guard isCurrent, Self.statPath(path).map(Identity.init) == socket else { return false }
        return unlink(path) == 0
    }

    static func statPath(_ path: String) -> stat? {
        var value = stat()
        return lstat(path, &value) == 0 ? value : nil
    }
}
