import Darwin

/// An untrusted UID must not be able to replace any component used by bind,
/// or create, rename, or remove entries in the selected parent directory.
/// Root and our own UID are trusted; same-user processes are not sandboxed.
struct ControlSocketDirectory: Sendable {
    let fd: Int32
    let name: String

    init(path: String, createMissing: Bool = true, allowStickyParent: Bool = false) throws {
        guard var parts = ControlSocketConfiguration.components(path), let name = parts.popLast()
        else { throw ControlSocketError.invalidPath }
        var current = open("/", Self.flags)
        guard current >= 0 else { throw ControlSocketError.posix("open socket root", errno) }
        do {
            // These aliases are standard on macOS. Verify them at the trusted
            // root before traversing the real directories with O_NOFOLLOW.
            var value = try Self.verified(current, allowSticky: false)
            if let first = parts.first, first == "tmp" || first == "var",
               let alias = Self.stat(current, first), alias.st_mode & S_IFMT == S_IFLNK {
                var target = [UInt8](repeating: 0, count: 16)
                let count = target.withUnsafeMutableBytes { bytes in
                    readlinkat(current, first, bytes.baseAddress!, bytes.count)
                }
                guard alias.st_uid == 0, count > 0,
                      target.prefix(count).elementsEqual("private/\(first)".utf8) else {
                    throw ControlSocketError.unsafeDirectory
                }
                parts.insert("private", at: 0)
            }
            for (index, part) in parts.enumerated() {
                var next = openat(current, part, Self.flags)
                if next < 0 && errno == ENOENT && createMissing {
                    // Do not create in a shared writable ancestor. Its next
                    // component must already belong to a trusted UID.
                    guard value.st_mode & 0o022 == 0 else { throw ControlSocketError.unsafeDirectory }
                    if mkdirat(current, part, 0o700) != 0 && errno != EEXIST {
                        throw ControlSocketError.posix("create socket directory", errno)
                    }
                    next = openat(current, part, Self.flags)
                }
                guard next >= 0 else { throw ControlSocketError.posix("open socket directory", errno) }
                close(current)
                current = next
                value = try Self.verified(current, allowSticky: index < parts.count - 1 || allowStickyParent)
            }
        } catch {
            close(current)
            throw error
        }
        self.fd = current
        self.name = name
    }

    static let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func verified(_ fd: Int32, allowSticky: Bool) throws -> Darwin.stat {
        var value = Darwin.stat()
        guard fstat(fd, &value) == 0, value.st_uid == 0 || value.st_uid == geteuid(),
              value.st_mode & 0o022 == 0 || (allowSticky && value.st_mode & S_ISVTX != 0),
              hasOnlyDenyACL(fd) else { throw ControlSocketError.unsafeDirectory }
        return value
    }

    static func hasOnlyDenyACL(_ fd: Int32) -> Bool {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT || errno == ENOTSUP }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var position = ACL_FIRST_ENTRY
        while acl_get_entry(acl, position.rawValue, &entry) == 0 {
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(entry, &tag) == 0, tag == ACL_EXTENDED_DENY else { return false }
            position = ACL_NEXT_ENTRY
        }
        return errno == EINVAL // Darwin reports end-of-ACL as EINVAL.
    }

    var socket: Darwin.stat? { Self.stat(fd, name) }

    func matches(path: String) -> Bool {
        guard let current = try? Self(path: path, createMissing: false) else { return false }
        defer { close(current.fd) }
        var pinned = Darwin.stat()
        var visible = Darwin.stat()
        return fstat(fd, &pinned) == 0 && fstat(current.fd, &visible) == 0
            && ControlSocketLease.Identity(pinned) == ControlSocketLease.Identity(visible)
    }

    func removeSocket(matching identity: ControlSocketLease.Identity) -> Bool {
        guard socket.map(ControlSocketLease.Identity.init) == identity else { return false }
        return unlinkat(fd, name, 0) == 0
    }

    static func stat(_ fd: Int32, _ name: String) -> Darwin.stat? {
        var value = Darwin.stat()
        return fstatat(fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0 ? value : nil
    }
}
