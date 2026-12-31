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

        init?(record: Data) {
            guard let text = String(data: record, encoding: .ascii) else { return nil }
            let parts = text.dropLast().split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 5, parts[0] == "1", let device = dev_t(parts[1]), let inode = ino_t(parts[2]),
                  let seconds = Int(parts[3]), let nanoseconds = Int(parts[4]), (0..<1_000_000_000).contains(nanoseconds)
            else { return nil }
            self.device = device
            self.inode = inode
            birthSeconds = seconds
            birthNanoseconds = nanoseconds
            guard bytes == record else { return nil }
        }

        var bytes: Data {
            Data("1 \(device) \(inode) \(birthSeconds) \(birthNanoseconds)\n".utf8)
        }
    }

    let fd: Int32
    private let directory: ControlSocketDirectory
    private let path: String
    private let identity: Identity
    private let previous: Identity?

    init(directory: ControlSocketDirectory) throws {
        let path = directory.name + ".lock"
        let fd = openat(directory.fd, path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw ControlSocketError.posix("open lease", errno) }
        var value = stat()
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw ControlSocketError.posix("lock lease", errno)
            }
            guard fstat(fd, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
                  value.st_mode & 0o7777 == 0o600, value.st_uid == geteuid(), value.st_nlink == 1,
                  ControlSocketDirectory.stat(directory.fd, path).map(Identity.init) == Identity(value),
                  ControlSocketDirectory.hasOnlyDenyACL(fd) else { throw ControlSocketError.pathInUse }
            var buffer = [UInt8](repeating: 0, count: 128)
            let count = pread(fd, &buffer, buffer.count, 0)
            guard count >= 0, count < buffer.count else { throw ControlSocketError.pathInUse }
            if count == 0 {
                previous = nil
            } else {
                guard let parsed = Identity(record: Data(buffer.prefix(count))) else { throw ControlSocketError.pathInUse }
                previous = parsed
            }
        } catch {
            close(fd)
            throw error
        }
        self.directory = directory
        self.path = path
        self.fd = fd
        identity = Identity(value)
    }

    var isCurrent: Bool { ControlSocketDirectory.stat(directory.fd, path).map(Identity.init) == identity }

    func proves(_ socket: Identity) -> Bool { previous == socket }

    func record(_ socket: Identity) throws {
        let bytes = socket.bytes
        guard ftruncate(fd, 0) == 0,
              bytes.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == bytes.count else {
            throw ControlSocketError.posix("write lease", errno)
        }
    }

    func removeSocket(matching socket: Identity) -> Bool {
        guard isCurrent, directory.socket.map(Identity.init) == socket else { return false }
        return unlinkat(directory.fd, directory.name, 0) == 0
    }
}
