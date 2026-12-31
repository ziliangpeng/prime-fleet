import Darwin
import Foundation

/// Darwin has no public bindat. Bind in a newly created private directory,
/// then move that exact socket into the pinned destination without replacing anything.
struct ControlSocketStage {
    private static let root = "/private/tmp"
    private static let listenerName = "listener"
    private static let probeName = "probe"
    private let rootFD: Int32
    private let name: String
    private let fd: Int32
    private let identity: ControlSocketLease.Identity

    init() throws {
        let root = try ControlSocketDirectory(path: Self.root + "/stage", createMissing: false, allowStickyParent: true)
        let name = "pf-control-" + UUID().uuidString
        do {
            guard mkdirat(root.fd, name, 0o700) == 0 else {
                throw ControlSocketError.posix("create staging directory", errno)
            }
            do {
                let fd = openat(root.fd, name, ControlSocketDirectory.flags)
                guard fd >= 0 else { throw ControlSocketError.posix("open staging directory", errno) }
                do {
                    let value = try ControlSocketDirectory.verified(fd, allowSticky: false)
                    guard value.st_mode & 0o7777 == 0o700, value.st_uid == geteuid() else {
                        throw ControlSocketError.unsafeDirectory
                    }
                    self.fd = fd
                    identity = .init(value)
                } catch {
                    close(fd)
                    throw error
                }
            } catch {
                unlinkat(root.fd, name, AT_REMOVEDIR)
                throw error
            }
        } catch {
            close(root.fd)
            throw error
        }
        rootFD = root.fd
        self.name = name
    }

    var listenerPath: String { path(Self.listenerName) }

    func closeDirectory() {
        defer { close(fd); close(rootFD) }
        if ControlSocketDirectory.stat(rootFD, name).map(ControlSocketLease.Identity.init) == identity {
            unlinkat(rootFD, name, AT_REMOVEDIR)
        }
    }

    func listenerIdentity() throws -> ControlSocketLease.Identity {
        guard let value = ControlSocketDirectory.stat(fd, Self.listenerName),
              value.st_mode & S_IFMT == S_IFSOCK, value.st_uid == geteuid() else {
            throw ControlSocketError.pathInUse
        }
        return .init(value)
    }

    func secureListener(matching identity: ControlSocketLease.Identity) throws {
        guard try listenerIdentity() == identity,
              fchmodat(fd, Self.listenerName, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
              let checked = ControlSocketDirectory.stat(fd, Self.listenerName),
              ControlSocketLease.Identity(checked) == identity,
              checked.st_mode & 0o7777 == 0o600 else { throw ControlSocketError.pathInUse }
    }

    func removeListener(matching identity: ControlSocketLease.Identity) {
        if (try? listenerIdentity()) == identity { unlinkat(fd, Self.listenerName, 0) }
    }

    func publish(to directory: ControlSocketDirectory, matching identity: ControlSocketLease.Identity) throws {
        guard try listenerIdentity() == identity else { throw ControlSocketError.pathInUse }
        guard renameatx_np(fd, Self.listenerName, directory.fd, directory.name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EXDEV { throw ControlSocketError.crossVolume }
            throw ControlSocketError.posix("publish listener", errno)
        }
    }

    func probe(directory: ControlSocketDirectory, matching identity: ControlSocketLease.Identity,
               refused: (inout sockaddr_un) -> Bool) throws -> Bool {
        // Probe the same inode we are considering for removal, not a new
        // socket that might appear at the destination's public spelling.
        guard linkat(directory.fd, directory.name, fd, Self.probeName, 0) == 0 else {
            if errno == EXDEV { throw ControlSocketError.crossVolume }
            throw ControlSocketError.posix("link stale candidate for probe", errno)
        }
        defer { unlinkat(fd, Self.probeName, 0) }
        guard ControlSocketDirectory.stat(fd, Self.probeName).map(ControlSocketLease.Identity.init) == identity else {
            return false
        }
        var address = try ControlSocketServer.address(path(Self.probeName))
        return refused(&address)
    }

    private func path(_ leaf: String) -> String { Self.root + "/" + name + "/" + leaf }
}
