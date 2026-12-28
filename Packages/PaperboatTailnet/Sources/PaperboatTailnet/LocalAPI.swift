import Foundation

/// What is asked of a node that libtailscale has no call of its own for: sign
/// out, ask for a fresh address to sign in at, and ping a device. Each is a
/// POST to the LocalAPI the node serves on this device's loopback, guarded by
/// a password only this process knows.
///
/// The request is written by hand on a plain socket: one request, a short
/// reply, and nothing of the app's HTTP settings (proxies, App Transport
/// Security) comes into it.
enum LocalAPI {
    /// True when the node answered with success. Blocks, for at most `timeout` seconds
    /// of silence.
    static func post(_ engine: Engine, _ call: String, timeout: Int = 20) -> Bool {
        guard case .reply(let status, _) = request(engine, call, milliseconds: timeout * 1000) else { return false }
        return (200..<300).contains(status)
    }

    enum Ping {
        /// The device answered: it knows this node and packets pass both ways.
        case answered
        /// No answer within the time.
        case silent
        /// The node would not ping: it does not know the device (yet).
        case refused
        /// The node's LocalAPI cannot be reached.
        case unavailable
    }

    /// Pings a device at one of its tailnet addresses with Tailscale's own
    /// ping ("disco"), the one its nodes find their way to each other with.
    static func ping(_ engine: Engine, address: String, milliseconds: Int) -> Ping {
        switch request(engine, "ping?ip=\(address)&type=disco", milliseconds: milliseconds) {
        case .unavailable: return .unavailable
        case .silent: return .silent
        case .reply(let status, let body):
            // {"IP":"100.64.0.1","Err":"","LatencySeconds":0.0004,…}; a failure names itself in Err.
            struct Result: Decodable { var Err: String? }
            guard (200..<300).contains(status), let result = try? JSONDecoder().decode(Result.self, from: body),
                  result.Err ?? "" == "" else { return .refused }
            return .answered
        }
    }

    private enum Outcome {
        case reply(status: Int, body: Data)
        /// Connected, and then nothing came within the time.
        case silent
        case unavailable
    }

    private static func request(_ engine: Engine, _ call: String, milliseconds: Int) -> Outcome {
        guard let loopback = try? engine.loopback() else { return .unavailable }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .unavailable }
        defer { close(descriptor) }
        Socket.noSignal(descriptor)
        var wait = timeval(tv_sec: milliseconds / 1000, tv_usec: Int32(milliseconds % 1000) * 1000)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        guard Socket.connect(descriptor, host: loopback.host, port: loopback.port) else { return .unavailable }

        let password = Data("tsnet:\(loopback.password)".utf8).base64EncodedString()
        let request = [
            "POST /localapi/v0/\(call) HTTP/1.1",
            "Host: \(loopback.host):\(loopback.port)",
            "Authorization: Basic \(password)",
            "Sec-Tailscale: localapi",
            "Content-Length: 0",
            "Connection: close",
            "", "",
        ].joined(separator: "\r\n")
        guard Socket.writeAll(descriptor, Array(request.utf8)) else { return .unavailable }

        // The node closes the connection after its reply, which is small.
        var reply = [UInt8]()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while reply.count < 1 << 20 {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            if count < 0, reply.isEmpty { return .silent }
            guard count > 0 else { break }
            reply.append(contentsOf: buffer[..<count])
        }
        // "HTTP/1.1 200 OK", headers, an empty line, the body.
        let parts = String(decoding: reply.prefix(12), as: UTF8.self).split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else { return .unavailable }
        let body = reply.firstRange(of: Array("\r\n\r\n".utf8)).map { Data(reply[$0.upperBound...]) } ?? Data()
        return .reply(status: status, body: body)
    }
}

/// The few socket calls the LocalAPI request, the forwards and the inlets make.
enum Socket {
    static func set(_ descriptor: Int32, _ option: Int32, _ value: Int32, level: Int32 = SOL_SOCKET) {
        var value = value
        setsockopt(descriptor, level, option, &value, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Writing to a connection the other side closed must fail with an error,
    /// not end the app with SIGPIPE.
    static func noSignal(_ descriptor: Int32) {
        set(descriptor, SO_NOSIGPIPE, 1)
    }

    /// Small writes (a click, a key) leave at once.
    static func noDelay(_ descriptor: Int32) {
        set(descriptor, TCP_NODELAY, 1, level: IPPROTO_TCP)
    }

    /// A connection to a port on 127.0.0.1, for a device on the tailnet; nil
    /// when nobody listens there. `from` is told the port it comes from before
    /// it is made, so that the server there can be told whose it is first.
    static func connect(toLoopback port: UInt16, from: (UInt16) -> Void) -> Int32? {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        noSignal(descriptor)
        noDelay(descriptor)
        // What waits here waits in front of the slow part of the way, unseen
        // by the server, which measures how fast it may send: keep it little.
        set(descriptor, SO_RCVBUF, 64 * 1024)
        var address = loopbackAddress(port: 0)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard bound else {
            close(descriptor)
            return nil
        }
        from(UInt16(bigEndian: address.sin_port))
        guard connect(descriptor, host: "127.0.0.1", port: port) else {
            close(descriptor)
            return nil
        }
        return descriptor
    }

    static func loopbackAddress(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }

    /// Connects to an IPv4 address written in numbers.
    static func connect(_ descriptor: Int32, host: String, port: UInt16) -> Bool {
        var address = loopbackAddress(port: port)
        guard inet_pton(AF_INET, host, &address.sin_addr) == 1 else { return false }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    static func writeAll(_ descriptor: Int32, _ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { buffer in
            guard let start = buffer.baseAddress else { return true }
            return writeAll(descriptor, start, buffer.count)
        }
    }

    static func writeAll(_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let written = write(descriptor, bytes + sent, count - sent)
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            sent += written
        }
        return true
    }
}
