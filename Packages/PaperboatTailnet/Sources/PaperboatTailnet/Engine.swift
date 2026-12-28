import Foundation
internal import TailscaleKit

/// One Tailscale node inside this process: the handle libtailscale gives out
/// for it, and the few calls made on it.
///
/// Every call blocks its thread while the Go side works (starting takes a
/// fraction of a second, a dial as long as the connection takes), so none is
/// made from Swift's cooperative threads: see `blocking`.
struct Engine: Sendable {
    let handle: Int32

    struct Options: Sendable {
        var directory: String
        var hostName: String
        /// nil: Tailscale's own control server.
        var controlURL: String?
        /// Only used by a node nobody is signed in to yet.
        var authKey: String?
        /// A file Tailscale's own log is appended to.
        var logPath: String?
    }

    #if os(macOS)
    /// Paperboat Host links TailscaleKit so that it is not initialised at
    /// launch (-delay_framework, see Package.swift), and its Go runtime starts
    /// only here. Without that, this changes nothing.
    private static let wake: Void = {
        guard dlopen("@rpath/TailscaleKit.framework/TailscaleKit", RTLD_NOW) == nil else { return }
        NSLog("TailscaleKit: %s", dlerror() ?? "")
    }()
    #endif

    /// Makes the node and starts it. It then signs in by itself: with the key,
    /// with what its folder remembers, or by asking the control server for an
    /// address to open in a browser.
    static func start(_ options: Options) throws -> Engine {
        #if os(macOS)
        Self.wake
        #endif
        let handle = tailscale_new()
        guard handle > 0 else { throw TailnetError.node("libtailscale gave no node") }
        tailscale_set_dir(handle, options.directory)
        tailscale_set_hostname(handle, options.hostName)
        if let controlURL = options.controlURL {
            tailscale_set_control_url(handle, controlURL)
        }
        if let authKey = options.authKey, !authKey.isEmpty {
            tailscale_set_authkey(handle, authKey)
        }
        if let logPath = options.logPath {
            // The Go side takes the descriptor over and closes it when it is done with it.
            let descriptor = open(logPath, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            if descriptor >= 0 { tailscale_set_logfd(handle, descriptor) }
        }
        let engine = Engine(handle: handle)
        guard tailscale_start(handle) == 0 else {
            let message = engine.lastError()
            tailscale_close(handle)
            throw TailnetError.node(message)
        }
        return engine
    }

    /// Shuts the node down. Its connections end, and calls still waiting on it return.
    func close() {
        tailscale_close(handle)
    }

    /// The node's status as Tailscale's LocalAPI gives it, read inside the
    /// process (no socket involved).
    func status() throws -> Status {
        var text: UnsafeMutablePointer<CChar>?
        guard tailscale_status_json(handle, &text) == 0, let text else {
            throw TailnetError.node(lastError())
        }
        defer { free(text) }
        let data = Data(bytes: text, count: strlen(text))
        do {
            return try JSONDecoder().decode(Status.self, from: data)
        } catch {
            throw TailnetError.node("status not understood: \(error)")
        }
    }

    /// Where the node serves its LocalAPI over HTTP on this device's loopback,
    /// and the password it asks for. The node opens the listener at the first call.
    func loopback() throws -> (host: String, port: UInt16, password: String) {
        var address = [CChar](repeating: 0, count: 64)
        var proxyPassword = [CChar](repeating: 0, count: 33)
        var password = [CChar](repeating: 0, count: 33)
        guard tailscale_loopback(handle, &address, address.count, &proxyPassword, &password) == 0 else {
            throw TailnetError.node(lastError())
        }
        let text = Self.text(address)
        guard let colon = text.lastIndex(of: ":"), let port = UInt16(text[text.index(after: colon)...]) else {
            throw TailnetError.node("loopback address not understood: \(text)")
        }
        return (String(text[..<colon]), port, Self.text(password))
    }

    /// A TCP connection through the tailnet: a descriptor to read, write and
    /// close like a socket, or nil when the other side could not be reached.
    /// The node must be running: while it is still signing in this waits for it.
    func dial(_ address: String) -> Int32? {
        var connection: Int32 = -1
        guard tailscale_dial(handle, "tcp", address, &connection) == 0, connection >= 0 else { return nil }
        return connection
    }

    /// Opens a port of this node on the tailnet: a descriptor that becomes
    /// readable when there is a connection for `accept`, or when the node is
    /// gone. Closing it closes the port.
    func listen(port: UInt16) throws -> Int32 {
        var listener: Int32 = -1
        guard tailscale_listen(handle, "tcp", ":\(port)", &listener) == 0, listener >= 0 else {
            throw TailnetError.node(lastError())
        }
        return listener
    }

    /// Takes the next connection at a port of `listen`, and says which address
    /// on the tailnet it comes from. Waits for one; nil once the node is gone.
    func accept(_ listener: Int32) -> (connection: Int32, address: String?)? {
        var connection: Int32 = -1
        guard tailscale_accept(listener, &connection) == 0, connection >= 0 else { return nil }
        var address = [CChar](repeating: 0, count: 64)
        let known = tailscale_getremoteaddr(listener, connection, &address, address.count) == 0
        return (connection, known ? Self.text(address) : nil)
    }

    /// The text in a buffer C wrote a string into.
    private static func text(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private func lastError() -> String {
        var buffer = [CChar](repeating: 0, count: 1024)
        guard tailscale_errmsg(handle, &buffer, buffer.count) != EBADF else { return "the node is gone" }
        let message = Self.text(buffer)
        return message.isEmpty ? "unknown error" : message
    }
}

/// Runs work that blocks its thread on a thread of its own kind, and waits for it.
func blocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(returning: work())
        }
    }
}
