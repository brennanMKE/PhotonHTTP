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
///
/// ## Accepting on every loop (#0206)
///
/// A server takes connections through ``loopAcceptors()`` rather than ``connections``: one
/// ``BSDLoopAcceptor`` per event loop, each accepting on its own loop, so a connection starts
/// where it was accepted with no hand-off to another thread.
///
/// - **Linux:** one listening socket per loop, all bound with `SO_REUSEPORT` to the address;
///   the kernel spreads new connections over them, and each loop accepts from its own queue.
///   Nothing is shared between the loops.
/// - **Apple platforms:** `SO_REUSEPORT` does not spread connections there (the newest socket
///   gets them all), so there is one socket, with a descriptor per loop (`dup`). Armed in every
///   kqueue it would wake every loop for each connection, and all but one would find nothing.
///   Instead the loops take turns: the socket is armed in one loop's kqueue at a time; that
///   loop accepts one connection and arms a descriptor again (one `kevent` call, and that
///   acceptor's own lock): its own while its loop has room (busy less than 75% of the recent
///   window, ``BSDEventLoop/hasRoomForConnection()``), else the next loop's (#0211). So
///   connections pack onto as few loops as the load needs: on macOS a lightly loaded loop
///   blocks and wakes in `kevent` for nearly every event, which cost several microseconds
///   of CPU per request when connections were spread round-robin over every core's loop.
///   With the `SharedKqueueLoops` trait there are no loop acceptors (one accept task on the
///   global pool, as before #0206).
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
        /// Set by ``loopAcceptors()``: the sockets (Linux) or descriptors (Apple) of loops 1...;
        /// loop 0 uses ``core``.
        var siblings: [SocketCore] = []
        var acceptors: [BSDLoopAcceptor]?

        /// Every socket core: ``core`` and its siblings.
        var cores: [SocketCore] { (core.map { [$0] } ?? []) + siblings }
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
        for core in state.withLock({ $0.cores }) { core.requestClose(abortive: false) }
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
            // Loop 0: the first of the loop acceptors (#0206).
            state.core = SocketCore(fd: fd, loop: BSDEventLoop.all[0], closesOnCancel: false)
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

    /// Connections taken by ``connections`` and by the loop acceptors since start.
    public var acceptedConnectionCount: Int {
        let (accepted, acceptors) = state.withLock { ($0.accepted, $0.acceptors ?? []) }
        return acceptors.reduce(accepted) { $0 + $1.accepted.load(ordering: .relaxed) }
    }

    /// Accepted connections, in the order the kernel completed them. One consumer at a time.
    /// Iteration ends when the listener is closed.
    public var connections: Connections { Connections(listener: self) }

    /// Stops listening and ends ``connections``. Connections still in the kernel's listen
    /// queue are reset (and those ``closeAfterPending()`` took and nobody took from it are
    /// closed); connections already taken are unaffected. Idempotent.
    public func close() async {
        let (cores, pending) = state.withLock { state -> ([SocketCore], [BSDSocketTransport]) in
            state.closed = true
            defer { state.pending = [] }
            return (state.cores, state.pending)
        }
        for core in cores { core.requestClose(abortive: false) }
        for transport in pending { await transport.close(.shutdown) }
    }

    // MARK: Loop acceptors (#0206)

    /// One acceptor per event loop (see "Accepting on every loop"). The first call creates
    /// the other loops' sockets (Linux) or descriptors (Apple platforms); later calls return
    /// the same acceptors. Throws ``TransportError/closed`` before ``start()`` or after
    /// ``close()``. Do not use ``connections`` as well.
    public func loopAcceptors() throws -> [BSDLoopAcceptor] {
        // #0211: with the SharedKqueueLoops trait the server falls back to one accept loop on
        // the global pool, as before #0206.
        guard WorkerIndices.loopsRunConnections else { throw TransportError.failed(code: ENOTSUP) }
        let (acceptors, created) = try state.withLock { state throws(TransportError) -> ([BSDLoopAcceptor], Bool) in
            if let acceptors = state.acceptors { return (acceptors, false) }
            guard let first = state.core, !state.closed, let fd = first.acquire() else { throw .closed }
            defer { first.release() }
            let loops = BSDEventLoop.all
            var cores = [first]
            #if !canImport(Darwin)
            // A sibling joins the socket's `SO_REUSEPORT` group only while the socket has the
            // option set; a restart's swap may have cleared it (`setPortSharing(false)`). Set it
            // for the binds and put it back after, on every socket.
            var shared: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &shared, &size)
            if shared == 0 { BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEPORT, 1) }
            defer {
                if shared == 0 {
                    for core in cores {
                        guard let descriptor = core === first ? fd : core.acquire() else { continue }
                        BSDSocket.setOption(descriptor, SOL_SOCKET, SO_REUSEPORT, 0)
                        if core !== first { core.release() }
                    }
                }
            }
            #endif
            for index in 1..<loops.count {
                let sibling: Int32
                switch Result(catching: { () throws(TransportError) -> Int32 in try siblingDescriptor(of: fd, port: state.port) }) {
                case .success(let descriptor):
                    sibling = descriptor
                case .failure(let error):
                    for core in cores.dropFirst() { core.requestClose(abortive: false) }
                    throw error
                }
                cores.append(SocketCore(fd: sibling, loop: loops[index], closesOnCancel: false))
            }
            let localAddress = state.localAddress
            let acceptors = cores.indices.map { index in
                BSDLoopAcceptor(listener: self, core: cores[index], next: cores[(index + 1) % cores.count],
                                loop: loops[index], localAddress: localAddress)
            }
            state.siblings = Array(cores.dropFirst())
            state.acceptors = acceptors
            return (acceptors, true)
        }
        #if canImport(Darwin)
        // The first turn.
        if created { acceptors[0].core.armRead() }
        #else
        _ = created
        #endif
        return acceptors
    }

    /// Another loop's listening descriptor: a duplicate of `fd` on Apple platforms (one socket,
    /// taken in turns); a new socket bound to the same address with `SO_REUSEPORT` on Linux.
    private func siblingDescriptor(of fd: Int32, port: UInt16) throws(TransportError) -> Int32 {
        #if canImport(Darwin)
        let copy = dup(fd)
        guard copy >= 0 else { throw TransportError(errno: errno) }
        return copy
        #else
        guard let address = BSDSocket.address(host: configuration.host, port: port) else {
            throw TransportError.failed(code: EINVAL)
        }
        let sibling = socket(Int32(address.ss_family), BSDSocketTransport.streamType, 0)
        guard sibling >= 0 else { throw TransportError(errno: errno) }
        func fail(_ code: Int32) -> TransportError {
            Libc.close(sibling)
            return TransportError(errno: code)
        }
        BSDSocket.setOption(sibling, SOL_SOCKET, SO_REUSEADDR, 1)
        BSDSocket.setOption(sibling, SOL_SOCKET, SO_REUSEPORT, 1)
        if BSDSocket.setNonBlocking(sibling) != 0 { throw fail(errno) }
        var bindAddress = address
        let bound = withUnsafePointer(to: &bindAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sibling, $0, BSDSocket.length(of: address)) }
        }
        if bound != 0 { throw fail(errno) }
        if Libc.listen(sibling, configuration.backlog) != 0 { throw fail(errno) }
        return sibling
        #endif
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
        let cores = state.withLock { state -> [SocketCore] in
            state.sharesPort = enabled
            return state.cores
        }
        for core in cores {
            guard let fd = core.acquire() else { continue }
            BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEPORT, enabled ? 1 : 0)
            core.release()
        }
    }

    /// Takes every connection the kernel has completed on this socket, closes the listening
    /// socket, and lets ``connections`` hand those out before it ends. For a graceful restart
    /// once a replacement shares the port (``setPortSharing(_:)``): the kernel then queues new
    /// connections on the replacement only, so nothing queued here is reset.
    public func closeAfterPending() async {
        let cores = state.withLock { state -> [SocketCore] in
            state.closed || state.core == nil ? [] : state.cores
        }
        guard !cores.isEmpty else { return await close() }
        var taken: [BSDSocketTransport] = []
        for core in cores {
            guard let fd = core.acquire() else { continue }
            while let transport = acceptNow(fd) { taken.append(transport) }
            core.release()
        }
        state.withLock { state in
            state.closed = true
            state.pending += taken
        }
        // Wakes the consumers waiting for the sockets; they then take `pending`.
        for core in cores { core.requestClose(abortive: false) }
    }

    func popPending() -> BSDSocketTransport? {
        state.withLock { state in state.pending.isEmpty ? nil : state.pending.removeFirst() }
    }

    var hasPending: Bool { state.withLock { !$0.pending.isEmpty } }

    /// One `accept` on the non-blocking socket: a connection, or `nil` when none is queued (or
    /// the call failed).
    private func acceptNow(_ listenFD: Int32) -> BSDSocketTransport? {
        while true {
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.accept(listenFD, $0, &length) }
            }
            if fd >= 0 {
                state.withLock { $0.accepted += 1 }
                return makeTransport(fd, peer: peer, localAddress: state.withLock { $0.localAddress }, loop: BSDEventLoop.next())
            }
            if errno == EINTR || errno == ECONNABORTED { continue }
            return nil
        }
    }

    /// An accepted descriptor as a transport owned by `loop`. Takes no lock of the listener's.
    func makeTransport(_ fd: Int32, peer: sockaddr_storage, localAddress: TransportAddress?, loop: BSDEventLoop) -> BSDSocketTransport {
        let acceptedAt = Libc.uptimeNanoseconds()
        _ = BSDSocket.setNonBlocking(fd)
        BSDSocket.configureConnection(fd, configuration.tcp)
        let info = ConnectionInfo(
            localAddress: isWildcard ? BSDSocket.localAddress(fd) : localAddress,
            remoteAddress: BSDSocket.transportAddress(peer))
        let connectionCore = SocketCore(fd: fd, loop: loop, closesOnCancel: true)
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
            if fd >= 0 {
                state.withLock { $0.accepted += 1 }
                return makeTransport(fd, peer: peer, localAddress: localAddress, loop: BSDEventLoop.next())
            }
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

extension BSDSocketListener: LoopAcceptingListener {}

/// One event loop's share of a ``BSDSocketListener`` (#0206): it accepts on that loop, and the
/// connections it accepts belong to that loop, so their tasks start there without a hand-off.
/// See "Accepting on every loop" on ``BSDSocketListener``.
public final class BSDLoopAcceptor: LoopAcceptor, @unchecked Sendable {
    // @unchecked: `holdsTurn` is touched only by the acceptor's task (one at a time, on
    // `loop`); everything else is immutable or atomic.
    public typealias Transport = BSDSocketTransport

    let listener: BSDSocketListener
    let core: SocketCore
    /// The core whose turn follows this one's (Apple platforms).
    private let nextCore: SocketCore
    let loop: BSDEventLoop
    private let localAddress: TransportAddress?
    /// Connections accepted here. Written only by this acceptor's task.
    let accepted = Atomic<Int>(0)
    /// Apple platforms: this loop's kqueue reported the socket ready and the turn is not passed
    /// on yet.
    private var holdsTurn = false

    init(listener: BSDSocketListener, core: SocketCore, next: SocketCore, loop: BSDEventLoop,
         localAddress: TransportAddress?) {
        self.listener = listener
        self.core = core
        self.nextCore = next
        self.loop = loop
        self.localAddress = localAddress
    }

    public var executor: any TaskExecutor { loop }

    /// Connections this acceptor has accepted.
    public var acceptedConnectionCount: Int { accepted.load(ordering: .relaxed) }

    public func accept() async throws -> BSDSocketTransport? {
        while true {
            guard let listenFD = core.acquire() else { return listener.popPending() }
            #if canImport(Darwin)
            guard holdsTurn else {
                core.release()
                return nil
            }
            #endif
            var peer = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Libc.accept(listenFD, $0, &length) }
            }
            let code = errno
            core.release()
            if fd >= 0 {
                #if canImport(Darwin)
                // Keep the turn while this loop has room, else pass it on (#0211).
                holdsTurn = false
                if loop.hasRoomForConnection() { core.armRead() } else { nextCore.armRead() }
                #endif
                accepted.store(accepted.load(ordering: .relaxed) + 1, ordering: .relaxed)
                return listener.makeTransport(fd, peer: peer, localAddress: localAddress, loop: loop)
            }
            switch code {
            case EINTR, ECONNABORTED:
                continue
            case EAGAIN:
                #if canImport(Darwin)
                // Another loop took it (the turn is passed on before the accept returns), or a
                // stale event: keep the turn and wait for this loop's own event.
                holdsTurn = false
                core.armRead()
                #endif
                return nil
            case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                // Out of descriptors or memory: leave the connection queued and retry shortly
                // rather than failing the listener (keeping the turn).
                try await Task.sleep(for: .milliseconds(10))
            default:
                if listener.state.withLock({ $0.closed }) { return listener.popPending() }
                throw TransportError(errno: code)
            }
        }
    }

    public func waitForConnection() async throws -> Bool {
        #if canImport(Darwin)
        let outcome = await core.wait(.read, arming: false)
        #else
        let outcome = await core.wait(.read)
        #endif
        switch outcome {
        case .ready:
            #if canImport(Darwin)
            holdsTurn = true
            #endif
            return true
        case .cancelled:
            throw CancellationError()
        case .closed:
            return listener.hasPending
        }
    }
}

extension BSDSocketListener: TransportListener {
    /// Binds and starts listening; returns the bound address.
    public func listen() async throws -> TransportAddress {
        let port = try await start()
        return TransportAddress(host: configuration.host, port: port)
    }
}
