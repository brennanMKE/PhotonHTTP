public import HTTPCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// A cleartext TCP listener over a non-blocking POSIX socket and kqueue, whose accepted
/// connections are ``BSDSocketTransport``s (#0113). The alternative to ``TCPListener``,
/// selected by configuration (`sws-bench serve --transport bsd`).
///
/// ## Demand-driven accept
///
/// ``connections`` calls `accept(2)` only when its `next()` is called: it takes a connection
/// the kernel has already completed, or arms a one-shot kqueue wait on the listening socket
/// and suspends. A consumer that stops pulling stops accepting. Connections that arrive
/// meanwhile wait in the kernel's listen queue, bounded by ``Configuration/backlog`` (and by
/// `kern.ipc.somaxconn`); beyond that the kernel stops completing handshakes and clients
/// retry. Nothing is buffered in the process.
///
/// An accepted socket is already established, so a connection is handed over as soon as
/// `accept` returns, with its addresses: no readiness handshake and no queue hop.
///
/// ## Binding
///
/// Binds a numeric ``Configuration/host`` (loopback by default, which never triggers the
/// application firewall prompt; see AGENTS.md). Port 0 picks a free port; ``start()`` returns
/// the actual port.
///
/// ## Port sharing (#0144)
///
/// A graceful restart binds a new listener on this one's port while this one still accepts:
/// ``setPortSharing(_:)`` turns `SO_REUSEPORT` on for both (the new one before it binds), and
/// off again once it is bound, so any other bind of the port still fails with `EADDRINUSE`.
/// The kernel sends new connections to the newest socket; ``closeAfterPending()`` then hands
/// out what is queued on this one before ``connections`` ends.
public final class BSDSocketListener: Sendable {
    public struct Configuration: Sendable, Hashable {
        /// Numeric address to bind (`127.0.0.1`, `::1`, or `0.0.0.0` for all interfaces).
        public var host: String
        /// Port to bind; 0 picks a free port.
        public var port: UInt16
        /// The `listen(2)` backlog: most completed connections the kernel holds before
        /// ``BSDSocketListener/connections`` takes them (capped by `kern.ipc.somaxconn`).
        public var backlog: Int32
        /// Socket options for accepted connections. `connectionTimeout` does not apply.
        public var tcp: TCPConfiguration

        public init(
            host: String = "127.0.0.1",
            port: UInt16 = 0,
            backlog: Int32 = 1024,
            tcp: TCPConfiguration = TCPConfiguration()
        ) {
            precondition(backlog > 0, "backlog must be positive")
            self.host = host
            self.port = port
            self.backlog = backlog
            self.tcp = tcp
        }
    }

    struct State {
        var core: SocketCore?
        var port: UInt16 = 0
        var localAddress: TransportAddress?
        var closed = false
        var accepted = 0
        /// Bind with `SO_REUSEPORT` (``setPortSharing(_:)`` before ``start()``, #0144).
        var sharesPort = false
        /// Connections ``closeAfterPending()`` took from the kernel's queue, not yet handed out.
        var pending: [BSDSocketTransport] = []
    }

    public let configuration: Configuration
    let state = Mutex(State())
    private let address: sockaddr_storage
    /// True when the bind address is a wildcard, so each connection's local address must be
    /// asked for.
    private let isWildcard: Bool

    /// Validates the address. Nothing is bound until ``start()``.
    public init(configuration: Configuration = Configuration()) throws {
        guard let address = BSDSocket.address(host: configuration.host, port: configuration.port) else {
            throw TransportError.failed(code: EINVAL)
        }
        self.configuration = configuration
        self.address = address
        isWildcard = configuration.host == "0.0.0.0" || configuration.host == "::" || configuration.host == "[::]"
    }

    deinit {
        state.withLock { $0.core }?.requestClose(abortive: false)
    }

    /// Binds and starts listening; returns the bound port. Calling it again returns the same
    /// port. Throws ``TransportError/closed`` after ``close()``.
    @discardableResult
    public func start() async throws -> UInt16 {
        try state.withLock { state throws(TransportError) -> UInt16 in
            if state.closed { throw .closed }
            if state.core != nil { return state.port }
            var target = self.address
            if Self.bindsSharable, !state.sharesPort {
                // Binding with SO_REUSEPORT would let this listener join another process's
                // socket on the port (same user) instead of failing. Prove the port is free with
                // a bind that does not share; port 0 also picks the port here.
                target = try Self.probe(target, reuseAddress: configuration.tcp.allowLocalEndpointReuse || Self.bindsSharable)
            }
            let fd = socket(Int32(target.ss_family), BSDSocketTransport.streamType, 0)
            guard fd >= 0 else { throw TransportError(errno: errno) }
            func fail(_ code: Int32) -> TransportError {
                Libc.close(fd)
                return TransportError(errno: code)
            }
            // Linux: SO_REUSEADDR only lets a listener bind while old connections on the port
            // sit in TIME_WAIT (every restart after real traffic); unlike Darwin it never lets
            // two sockets listen on one address. So it is always on there (#0170).
            if configuration.tcp.allowLocalEndpointReuse || Self.bindsSharable {
                BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1)
            }
            if state.sharesPort || Self.bindsSharable {
                BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEPORT, 1)
            }
            if BSDSocket.setNonBlocking(fd) != 0 { throw fail(errno) }
            var bindAddress = target
            let bound = withUnsafePointer(to: &bindAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, BSDSocket.length(of: target)) }
            }
            if bound != 0 { throw fail(errno) }
            if Libc.listen(fd, configuration.backlog) != 0 { throw fail(errno) }
            guard let local = BSDSocket.localAddress(fd) else { throw fail(errno) }
            state.port = local.port
            state.localAddress = TransportAddress(host: configuration.host, port: local.port)
            state.core = SocketCore(fd: fd, loop: BSDEventLoop.next(), closesOnCancel: false)
            return local.port
        }
    }

    /// Binds a throwaway socket to `address` without `SO_REUSEPORT`: `EADDRINUSE` if any socket
    /// holds it. Returns the address with the port the kernel chose (for port 0).
    static func probe(_ address: sockaddr_storage, reuseAddress: Bool) throws(TransportError) -> sockaddr_storage {
        let fd = socket(Int32(address.ss_family), BSDSocketTransport.streamType, 0)
        guard fd >= 0 else { throw TransportError(errno: errno) }
        defer { Libc.close(fd) }
        if reuseAddress { BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1) }
        var probeAddress = address
        let bound = withUnsafePointer(to: &probeAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, BSDSocket.length(of: address)) }
        }
        if bound != 0 { throw TransportError(errno: errno) }
        var chosen = address
        let length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var actual = length
        let named = withUnsafeMutablePointer(to: &chosen) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &actual) }
        }
        if named != 0 { throw TransportError(errno: errno) }
        return chosen
    }

    /// The bound port (0 until started).
    public var port: UInt16 { state.withLock { $0.port } }

    /// The bound address (`nil` until started).
    public var localAddress: TransportAddress? { state.withLock { $0.localAddress } }

    /// Connections taken by ``connections`` since start.
    public var acceptedConnectionCount: Int { state.withLock { $0.accepted } }

    /// Accepted connections, in the order the kernel completed them. One consumer at a time.
    /// Iteration ends when the listener is closed.
    public var connections: Connections { Connections(listener: self) }

    /// Stops listening and ends ``connections``. Connections still in the kernel's listen
    /// queue are reset (and those ``closeAfterPending()`` took and nobody took from it are
    /// closed); connections already taken are unaffected. Idempotent.
    public func close() async {
        let (core, pending) = state.withLock { state -> (SocketCore?, [BSDSocketTransport]) in
            state.closed = true
            defer { state.pending = [] }
            return (state.core, state.pending)
        }
        core?.requestClose(abortive: false)
        for transport in pending { await transport.close(.shutdown) }
    }

    // MARK: Port sharing (#0144)

    /// Linux lets a second socket bind a port only if every socket on it had `SO_REUSEPORT`
    /// set *before* it bound; setting it later on the running listener (what Darwin accepts) is
    /// not enough. So on Linux every listener binds with it, and a graceful restart can always
    /// bind next to it. Only processes of the same user can share a port this way. Linux spreads
    /// new connections over both sockets (rather than sending them to the newest), so the old
    /// listener keeps accepting until ``closeAfterPending()`` drains it.
    #if os(Linux)
    static let bindsSharable = true
    #else
    static let bindsSharable = false
    #endif

    /// `SO_REUSEPORT` for a graceful restart: before ``start()``, bind with it; after, set or
    /// clear it on the listening socket. With it set on both, a replacement listener binds
    /// this address and the kernel sends it every new connection; with it clear (the
    /// default), any other bind of the address fails with `EADDRINUSE`, as without sharing.
    public func setPortSharing(_ enabled: Bool) {
        let core = state.withLock { state -> SocketCore? in
            state.sharesPort = enabled
            return state.core
        }
        guard let core, let fd = core.acquire() else { return }
        BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEPORT, enabled ? 1 : 0)
        core.release()
    }

    /// Takes every connection the kernel has completed on this socket, closes the listening
    /// socket, and lets ``connections`` hand those out before it ends. For a graceful restart
    /// once a replacement shares the port (``setPortSharing(_:)``): the kernel then queues new
    /// connections on the replacement only, so nothing queued here is reset.
    public func closeAfterPending() async {
        let core = state.withLock { state -> SocketCore? in
            state.closed ? nil : state.core
        }
        guard let core else { return await close() }
        var taken: [BSDSocketTransport] = []
        if let fd = core.acquire() {
            while let transport = acceptNow(fd) { taken.append(transport) }
            core.release()
        }
        state.withLock { state in
            state.closed = true
            state.pending += taken
        }
        // Wakes a consumer waiting for the socket; it then takes `pending`.
        core.requestClose(abortive: false)
    }

    private func popPending() -> BSDSocketTransport? {
        state.withLock { state in state.pending.isEmpty ? nil : state.pending.removeFirst() }
    }

    /// One `accept` on the non-blocking socket: a connection, or `nil` when none is queued (or
    /// the call failed).
    private func acceptNow(_ listenFD: Int32) -> BSDSocketTransport? {
        while true {
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.accept(listenFD, $0, &length) }
            }
            if fd >= 0 { return makeTransport(fd, peer: peer, localAddress: state.withLock { $0.localAddress }) }
            if errno == EINTR || errno == ECONNABORTED { continue }
            return nil
        }
    }

    private func makeTransport(_ fd: Int32, peer: sockaddr_storage, localAddress: TransportAddress?) -> BSDSocketTransport {
        let acceptedAt = Libc.uptimeNanoseconds()
        _ = BSDSocket.setNonBlocking(fd)
        BSDSocket.configureConnection(fd, configuration.tcp)
        let info = ConnectionInfo(
            localAddress: isWildcard ? BSDSocket.localAddress(fd) : localAddress,
            remoteAddress: BSDSocket.transportAddress(peer))
        state.withLock { $0.accepted += 1 }
        let connectionCore = SocketCore(fd: fd, loop: BSDEventLoop.next(), closesOnCancel: true)
        return BSDSocketTransport(core: connectionCore, info: info, acceptedAt: acceptedAt)
    }

    // MARK: Accept

    func next() async throws -> BSDSocketTransport? {
        if let transport = popPending() { return transport }
        let (core, localAddress) = state.withLock { ($0.core, $0.localAddress) }
        guard let core else {
            if state.withLock({ $0.closed }) { return nil }
            throw TransportError.closed   // not started
        }
        while true {
            guard let listenFD = core.acquire() else { return popPending() }
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.accept(listenFD, $0, &length) }
            }
            let code = errno
            core.release()
            if fd >= 0 { return makeTransport(fd, peer: peer, localAddress: localAddress) }
            switch code {
            case EINTR, ECONNABORTED:
                continue
            case EAGAIN:
                switch await core.wait(.read) {
                case .ready: continue
                case .cancelled: throw CancellationError()
                case .closed: return popPending()
                }
            case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                // Out of descriptors or memory: leave the connection queued and retry shortly
                // rather than failing the listener.
                try await Task.sleep(for: .milliseconds(10))
            default:
                if state.withLock({ $0.closed }) { return popPending() }
                throw TransportError(errno: code)
            }
        }
    }

    /// A demand-driven sequence of accepted connections: `next()` accepts one or suspends
    /// until one is ready.
    public struct Connections: AsyncSequence, Sendable {
        public typealias Element = BSDSocketTransport
        public typealias Failure = any Error
        let listener: BSDSocketListener

        public func makeAsyncIterator() -> Iterator { Iterator(listener: listener) }

        public struct Iterator: AsyncIteratorProtocol {
            let listener: BSDSocketListener

            public mutating func next() async throws -> BSDSocketTransport? {
                try await listener.next()
            }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> BSDSocketTransport? {
                try await listener.next()
            }
        }
    }
}

extension BSDSocketListener: PortSharingListener {}

extension BSDSocketListener: TransportListener {
    /// Binds and starts listening; returns the bound address.
    public func listen() async throws -> TransportAddress {
        let port = try await start()
        return TransportAddress(host: configuration.host, port: port)
    }
}
