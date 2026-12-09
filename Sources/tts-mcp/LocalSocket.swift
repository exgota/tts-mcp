import Darwin
import Foundation

/// Unix domain stream sockets carrying one JSON object per line. Nothing listens on the network.
enum LocalSocket {
    struct Failure: Error, LocalizedError {
        let operation: String
        let code: Int32
        var errorDescription: String? { "\(operation): \(String(cString: strerror(code)))" }
    }

    private static func withAddress<T>(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
    ) throws -> T {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure(operation: "socket path", code: ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, length) }
        }
    }

    private static func make() throws -> Int32 {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw Failure(operation: "socket", code: errno) }
        var enabled: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        return descriptor
    }

    static func setTimeout(_ descriptor: Int32, seconds: Int) {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, size)
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &timeout, size)
    }

    static func listen(at path: String) throws -> Int32 {
        unlink(path)
        let descriptor = try make()
        let bound = try withAddress(path) { Darwin.bind(descriptor, $0, $1) }
        guard bound == 0 else { throw Failure(operation: "bind \(path)", code: errno) }
        chmod(path, 0o600)
        guard Darwin.listen(descriptor, 128) == 0 else { throw Failure(operation: "listen", code: errno) }
        return descriptor
    }

    static func connect(to path: String) throws -> Int32 {
        let descriptor = try make()
        let connected = try withAddress(path) { Darwin.connect(descriptor, $0, $1) }
        guard connected == 0 else {
            let code = errno
            close(descriptor)
            throw Failure(operation: "connect \(path)", code: code)
        }
        return descriptor
    }

    static func writeLine(_ descriptor: Int32, _ payload: Data) throws {
        var data = payload
        data.append(0x0A)
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(descriptor, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw Failure(operation: "write", code: errno) }
                offset += written
            }
        }
    }

    static func readLine(_ descriptor: Int32, limit: Int = 262_144) throws -> Data {
        var line = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while line.count < limit {
            let count = read(descriptor, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure(operation: "read", code: count == 0 ? ECONNRESET : errno) }
            if let end = chunk[..<count].firstIndex(of: 0x0A) {
                line.append(contentsOf: chunk[..<end])
                return line
            }
            line.append(contentsOf: chunk[..<count])
        }
        throw Failure(operation: "read", code: EMSGSIZE)
    }
}
