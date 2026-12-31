import CFNetwork
import Darwin
import Foundation

enum ControlRoute: Equatable, Sendable {
    case status
    case rows(SidebarListKind?)
    case conversation(Int)

    static func parse(_ target: String) -> Result<Self, ControlHTTPError> {
        guard let url = URLComponents(string: target) else { return .failure(.badRequest) }
        let hasQuery = url.percentEncodedQuery != nil
        if hasQuery && url.query == nil { return .failure(.badRequest) }
        let query = url.queryItems ?? []
        switch url.percentEncodedPath {
        case "/v1/status":
            return !hasQuery ? .success(.status) : .failure(.badRequest)
        case "/v1/rows":
            if !hasQuery { return .success(.rows(nil)) }
            guard query.count == 1, query[0].name == "tab", let value = query[0].value,
                  let tab = SidebarListKind(rawValue: value) else { return .failure(.badRequest) }
            return .success(.rows(tab))
        case "/v1/conversation":
            if !hasQuery { return .success(.conversation(20)) }
            guard query.count == 1, query[0].name == "last", let value = query[0].value,
                  !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else {
                return .failure(.badRequest)
            }
            let limit = value.utf8.reduce(0) { min(100, $0 * 10 + Int($1 - 48)) }
            return .success(.conversation(limit))
        default:
            return .failure(.notFound)
        }
    }
}

enum ControlHTTPError: Error {
    case badRequest, notFound, methodNotAllowed, timeout, tooLarge, internalError

    var status: (Int, String) {
        switch self {
        case .badRequest: (400, "Bad Request")
        case .notFound: (404, "Not Found")
        case .methodNotAllowed: (405, "Method Not Allowed")
        case .timeout: (408, "Request Timeout")
        case .tooLarge: (413, "Content Too Large")
        case .internalError: (500, "Internal Server Error")
        }
    }
}

enum ControlHTTP {
    static let headerLimit = 16 * 1024
    private static let bodyLimit = 64 * 1024
    private static let terminator = Data([13, 10, 13, 10])

    static func read(_ fd: Int32, timeout: Duration) throws -> ControlRoute? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            guard try ready(fd, events: Int16(POLLIN), by: deadline) else { throw ControlHTTPError.timeout }
            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return nil
            }
            if count == 0 {
                if data.isEmpty { return nil } // Includes the startup liveness probe.
                throw ControlHTTPError.badRequest
            }
            let offset = max(0, data.count - (terminator.count - 1))
            data.append(contentsOf: chunk.prefix(count))
            if let end = data.range(of: terminator, in: offset..<data.count)?.upperBound {
                guard end <= headerLimit else { throw ControlHTTPError.tooLarge }
                return try parse(Data(data.prefix(end)))
            }
            if data.count >= headerLimit { throw ControlHTTPError.tooLarge }
        }
    }

    static func sendResponse(_ fd: Int32, body: Data, error: ControlHTTPError? = nil) {
        let (code, reason) = error?.status ?? (200, "OK")
        var header = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: application/json\r\n"
        if error == .methodNotAllowed { header += "Allow: GET\r\n" }
        header += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        for data in [Data(header.utf8), body] {
            let wrote = data.withUnsafeBytes { bytes -> Bool in
                guard let start = bytes.baseAddress else { return true }
                var offset = 0
                while offset < bytes.count {
                    guard (try? ready(fd, events: Int16(POLLOUT), by: deadline)) == true else { return false }
                    let count = send(fd, start + offset, bytes.count - offset, 0)
                    if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
            if !wrote { return }
        }
    }

    static func ready(_ fd: Int32, events: Int16, by deadline: ContinuousClock.Instant) throws -> Bool {
        var pollFD = pollfd(fd: fd, events: events, revents: 0)
        while true {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            let (seconds, attoseconds) = remaining.components
            let milliseconds = seconds * 1_000 + attoseconds / 1_000_000_000_000_000
            let result = poll(&pollFD, 1, Int32(clamping: max(1, milliseconds)))
            if result > 0 { return true }
            if result < 0 && errno != EINTR {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func parse(_ data: Data) throws -> ControlRoute {
        // CFHTTPMessage normalizes fields; check framing before duplicates or
        // invalid line boundaries can be lost. Never wait on a GET body.
        guard let raw = String(data: data, encoding: .ascii) else { throw ControlHTTPError.badRequest }
        let lines = raw.components(separatedBy: "\r\n").dropLast(2)
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: false) ?? []
        guard parts.count == 3, !parts[0].isEmpty, parts[0].utf8.allSatisfy(token),
              parts[2] == "HTTP/1.1", validTarget(parts[1]) else {
            throw ControlHTTPError.badRequest
        }
        var host = false
        var length: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].utf8.allSatisfy(token) else { throw ControlHTTPError.badRequest }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
            guard value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else {
                throw ControlHTTPError.badRequest
            }
            switch line[..<colon].lowercased() {
            case "host":
                guard !host, validHost(value) else { throw ControlHTTPError.badRequest }
                host = true
            case "transfer-encoding":
                throw ControlHTTPError.badRequest
            case "content-length":
                guard length == nil, !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else {
                    throw ControlHTTPError.badRequest
                }
                length = value.utf8.reduce(0) { min(bodyLimit + 1, $0 * 10 + Int($1 - 48)) }
            default:
                break
            }
        }
        guard host else { throw ControlHTTPError.badRequest }
        guard (length ?? 0) <= bodyLimit else { throw ControlHTTPError.tooLarge }
        let message = CFHTTPMessageCreateEmpty(kCFAllocatorDefault, true).takeRetainedValue()
        let valid = data.withUnsafeBytes { bytes in
            CFHTTPMessageAppendBytes(message, bytes.bindMemory(to: UInt8.self).baseAddress!, bytes.count)
        }
        guard valid, CFHTTPMessageIsHeaderComplete(message),
              let method = CFHTTPMessageCopyRequestMethod(message)?.takeRetainedValue() as String?,
              method == parts[0] else { throw ControlHTTPError.badRequest }
        guard method == "GET" else { throw ControlHTTPError.methodNotAllowed }
        guard (length ?? 0) == 0 else { throw ControlHTTPError.badRequest }
        // Parse the raw origin-form target rather than a CFURL-normalized path.
        return try ControlRoute.parse(String(parts[1])).get()
    }

    private static func validTarget(_ target: Substring) -> Bool {
        guard target.first == "/", !target.hasPrefix("//") else { return false }
        var bytes = target.utf8.makeIterator()
        while let byte = bytes.next() {
            if byte == 37 {
                guard let hi = bytes.next(), let lo = bytes.next(), hex(hi), hex(lo) else { return false }
            } else if !alphanumeric(byte) && !"-._~!$&'()*+,;=:@/?".utf8.contains(byte) {
                return false
            }
        }
        return true
    }

    private static func hex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
    }

    private static func alphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }

    private static func token(_ byte: UInt8) -> Bool {
        alphanumeric(byte) || "!#$%&'*+-.^_`|~".utf8.contains(byte)
    }

    private static func validHost(_ value: String) -> Bool {
        var port: Substring?
        if value.hasPrefix("[") {
            guard let end = value.firstIndex(of: "]") else { return false }
            let address = String(value[value.index(after: value.startIndex)..<end])
            var ip = in6_addr()
            guard inet_pton(AF_INET6, address, &ip) == 1 else { return false }
            let rest = value[value.index(after: end)...]
            if !rest.isEmpty {
                guard rest.first == ":" else { return false }
                port = rest.dropFirst()
            }
        } else {
            let parts = value.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard let host = parts.first, !host.isEmpty, host.utf8.allSatisfy({
                alphanumeric($0) || ".-_".utf8.contains($0)
            }) else { return false }
            if parts.count == 2 { port = parts[1] }
        }
        guard let port else { return true }
        return !port.isEmpty && port.utf8.allSatisfy { (48...57).contains($0) } && UInt16(port) != nil
    }
}
