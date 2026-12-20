import Foundation

public enum SocketError: Error, CustomStringConvertible {
    case create(Int32)
    case connect(Int32)
    case bind(Int32)
    case io
    case pathTooLong

    public var description: String {
        switch self {
        case .create(let e): return "socket(): \(String(cString: strerror(e)))"
        case .connect: return "Служба fanpilotd не запущена"
        case .bind(let e): return "bind(): \(String(cString: strerror(e)))"
        case .io: return "Ошибка обмена со службой"
        case .pathTooLong: return "Слишком длинный путь к сокету"
        }
    }
}

/// Минимальная обёртка над Unix-сокетом: запрос и ответ — по одной строке JSON.
public enum UnixSocket {
    public static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < capacity else { throw SocketError.pathTooLong }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        return addr
    }

    public static func setTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
    }

    /// Отправить запрос службе и дождаться ответа (блокирующий вызов).
    public static func request(_ req: HelperRequest, path: String = Helper.socketPath,
                               timeout: Int = 5) throws -> HelperResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.create(errno) }
        defer { close(fd) }
        setTimeout(fd, seconds: timeout)

        var addr = try address(path)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { throw SocketError.connect(errno) }

        try writeLine(fd, try JSONEncoder().encode(req))
        return try JSONDecoder().decode(HelperResponse.self, from: try readLine(fd))
    }

    public static func writeLine(_ fd: Int32, _ data: Data) throws {
        var data = data
        data.append(0x0A)
        try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var offset = 0
            while offset < buf.count {
                let n = write(fd, base + offset, buf.count - offset)
                if n <= 0 { throw SocketError.io }
                offset += n
            }
        }
    }

    public static func readLine(_ fd: Int32, limit: Int = 1 << 20) throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while result.count < limit {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            result.append(contentsOf: chunk[0..<n])
            if let nl = result.firstIndex(of: 0x0A) { return result.prefix(upTo: nl) }
        }
        guard !result.isEmpty else { throw SocketError.io }
        return result
    }
}
