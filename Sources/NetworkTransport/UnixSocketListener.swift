public import HTTPCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import Synchronization

/// A listener on a Unix-domain stream socket (#0178), whose accepted connections are
/// ``BSDSocketTransport``s carrying the peer's ``PeerCredentials``. Serve it like any other
/// listener: `Server(listeners: [UnixSocketListener(path: path)], protocols: [HTTP1()])`, or
/// `.byteStream(listener, name: "unix")` among others.
///
/// ```swift
/// let listener = try UnixSocketListener(path: folder + "/photon.sock")
/// let server = Server(listeners: [listener], protocols: [HTTP1()]) {
///     WebSocketUpgrade(path: "/events") { socket, request in
///         guard request.connection.peerCredentials?.uid == getuid() else { return }
///         …
///     }
///     router
/// }
/// ```
///
/// ## Who can connect
///
/// Connecting needs write permission on the socket file and search permission on every
/// folder above it. The listener does not change either: create the socket in a folder only
/// you can enter (mode 0700) and check ``ConnectionInfo/peerCredentials`` in handlers.
///
/// ## The socket file
///
/// ``listen()`` binds `path`. A file already there is replaced only when it is a socket that
/// no process accepts on (left behind by a listener that exited without closing); anything
/// else (a live socket, a regular file, a folder, a symbolic link, which is never followed)
/// fails with `EADDRINUSE`. ``close()`` removes the socket file, but only if it is still the
/// one this listener created.
///
/// Accepting is demand-driven as in ``BSDSocketListener``: `accept(2)` runs when
/// ``connections``' `next()` is called; connections wait in the kernel's listen queue
/// (``backlog``) meanwhile.
///
/// ## Accepting on every loop (#0209)
///
/// A server takes connections through ``loopAcceptors()``, as from a ``BSDSocketListener``
/// (#0206): one ``UnixLoopAcceptor`` per event loop, so a connection is accepted on the loop
/// that runs it and its task starts there with no hand-off. A Unix socket cannot be spread by
/// `SO_REUSEPORT`, so every loop gets a duplicate of the one listening descriptor. On Apple
/// platforms the descriptors take turns, armed in one kqueue at a time (as #0206 does for TCP).
/// On Linux each is registered with `EPOLLEXCLUSIVE`, so a new connection wakes one waiting
/// loop, not all of them.
public final class UnixSocketListener: Sendable {
    /// The socket's path.
    public let path: String
    /// The `listen(2)` backlog.
    public let backlog: Int32

    struct State {
        var core: SocketCore?
        var closed = false
        /// The bound socket file's device and inode, to remove only our own file on close.
        var file: (device: UInt64, inode: UInt64)?
        /// Connections taken through ``connections``.
        var accepted = 0
        /// Set by ``loopAcceptors()``: the duplicate descriptors of loops 1...; loop 0 uses
        /// ``core``.
        var siblings: [SocketCore] = []
        var acceptors: [UnixLoopAcceptor]?

        /// Every socket core: ``core`` and its siblings.
        var cores: [SocketCore] { (core.map { [$0] } ?? []) + siblings }
    }

    let state = Mutex(State())
    private let address: sockaddr_un
    private let addressLength: socklen_t

    /// Validates `path` (it must fit a `sockaddr_un`: under 104 bytes on macOS, 108 on Linux).
    /// Nothing is bound until ``listen()``.
    public init(path: String, backlog: Int32 = 128) throws {
        precondition(backlog > 0, "backlog must be positive")
        (address, addressLength) = try UnixSocket.address(path)
        self.path = path
        self.backlog = backlog
    }

    deinit {
        for core in state.withLock({ $0.cores }) { core.requestClose(abortive: false) }
    }

    /// Connections taken since ``listen()`` (by ``connections`` and the loop acceptors).
    public var acceptedConnectionCount: Int {
        state.withLock { state in
            state.accepted + (state.acceptors ?? []).reduce(0) { $0 + $1.acceptedConnectionCount }
        }
    }

    /// Binds and starts listening; returns `TransportAddress(unixPath: path)`. Calling it
    /// again returns the same address. Throws ``TransportError/closed`` after ``close()``, and
    /// `EADDRINUSE` (``TransportError/failed(code:)``) when `path` holds anything but a stale
    /// socket.
    @discardableResult
    public func listen() async throws -> TransportAddress {
        try state.withLock { state throws(TransportError) -> Void in
            if state.closed { throw .closed }
            if state.core != nil { return }
            if let existing = UnixSocket.fileIdentity(path) {
                guard existing.isSocket, !UnixSocket.isLive(path) else { throw .failed(code: EADDRINUSE) }
                // A stale socket: unlink it, unless it changed under us (unlink removes a
                // symbolic link itself, never its target).
                guard let again = UnixSocket.fileIdentity(path), again.isSocket,
                      again.device == existing.device, again.inode == existing.inode else {
                    throw .failed(code: EADDRINUSE)
                }
                if unlink(path) != 0 && errno != ENOENT { throw TransportError(errno: errno) }
            }
            let fd = socket(AF_UNIX, BSDSocketTransport.streamType, 0)
            guard fd >= 0 else { throw TransportError(errno: errno) }
            func fail(_ code: Int32) -> TransportError {
                Libc.close(fd)
                return TransportError(errno: code)
            }
            if BSDSocket.setNonBlocking(fd) != 0 { throw fail(errno) }
            var bindAddress = address
            let length = addressLength
            let bound = withUnsafePointer(to: &bindAddress) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
            }
            if bound != 0 { throw fail(errno) }
            if Libc.listen(fd, backlog) != 0 {
                let code = errno
                unlink(path)
                throw fail(code)
            }
            if let created = UnixSocket.fileIdentity(path) { state.file = (created.device, created.inode) }
            state.core = SocketCore(fd: fd, loop: BSDEventLoop.all[0], closesOnCancel: false,
                                    exclusiveWakeUp: true)
        }
        return TransportAddress(unixPath: path)
    }

    /// Accepted connections, in the order the kernel completed them. One consumer at a time.
    /// Iteration ends when the listener is closed.
    public var connections: Connections { Connections(listener: self) }

    /// Stops listening, ends ``connections`` and removes the socket file if it is still the
    /// one ``listen()`` created. Connections waiting in the listen queue are reset;
    /// connections already taken are unaffected. Idempotent.
    public func close() async {
        let (cores, file) = state.withLock { state -> ([SocketCore], (device: UInt64, inode: UInt64)?) in
            state.closed = true
            defer { state.file = nil }
            return (state.cores, state.file)
        }
        if let file, let current = UnixSocket.fileIdentity(path), current.isSocket,
           current.device == file.device, current.inode == file.inode {
            unlink(path)
        }
        for core in cores { core.requestClose(abortive: false) }
    }

    /// An accepted descriptor as a transport owned by `loop`. Takes no lock of the listener's.
    func makeTransport(_ fd: Int32, loop: BSDEventLoop) -> BSDSocketTransport {
        let acceptedAt = Libc.uptimeNanoseconds()
        _ = BSDSocket.setNonBlocking(fd)
        UnixSocket.configureConnection(fd)
        let info = ConnectionInfo(localAddress: TransportAddress(unixPath: path),
                                  peerCredentials: UnixSocket.peerCredentials(fd))
        let core = SocketCore(fd: fd, loop: loop, closesOnCancel: true)
        return BSDSocketTransport(core: core, info: info, acceptedAt: acceptedAt)
    }

    var isClosed: Bool { state.withLock { $0.closed } }

    // MARK: Loop acceptors (#0209)

    /// One acceptor per event loop (see "Accepting on every loop"). The first call duplicates
    /// the listening descriptor for the other loops; later calls return the same acceptors.
    /// Throws ``TransportError/closed`` before ``listen()`` or after ``close()``. Do not use
    /// ``connections`` as well.
    public func loopAcceptors() throws -> [UnixLoopAcceptor] {
        let (acceptors, created) = try state.withLock { state throws(TransportError) -> ([UnixLoopAcceptor], Bool) in
            if let acceptors = state.acceptors { return (acceptors, false) }
            guard let first = state.core, !state.closed, let fd = first.acquire() else { throw .closed }
            defer { first.release() }
            let loops = BSDEventLoop.all
            var cores = [first]
            for index in 1..<loops.count {
                let copy = dup(fd)
                guard copy >= 0 else {
                    let code = errno
                    for core in cores.dropFirst() { core.requestClose(abortive: false) }
                    throw TransportError(errno: code)
                }
                #if !canImport(Darwin)
                _ = fcntl(copy, F_SETFD, FD_CLOEXEC)
                #endif
                cores.append(SocketCore(fd: copy, loop: loops[index], closesOnCancel: false, exclusiveWakeUp: true))
            }
            let acceptors = cores.indices.map { index in
                UnixLoopAcceptor(listener: self, core: cores[index], next: cores[(index + 1) % cores.count],
                                 loop: loops[index])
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

    func next() async throws -> BSDSocketTransport? {
        let core = state.withLock { $0.core }
        guard let core else {
            if state.withLock({ $0.closed }) { return nil }
            throw TransportError.closed   // not listening
        }
        while true {
            guard let listenFD = core.acquire() else { return nil }
            let fd = Libc.accept(listenFD, nil, nil)
            let code = errno
            core.release()
            if fd >= 0 {
                state.withLock { $0.accepted += 1 }
                return makeTransport(fd, loop: BSDEventLoop.next())
            }
            switch code {
            case EINTR, ECONNABORTED:
                continue
            case EAGAIN:
                switch await core.wait(.read) {
                case .ready: continue
                case .cancelled: throw CancellationError()
                case .closed: return nil
                }
            case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                try await Task.sleep(for: .milliseconds(10))
            default:
                if state.withLock({ $0.closed }) { return nil }
                throw TransportError(errno: code)
            }
        }
    }

    /// A demand-driven sequence of accepted connections: `next()` accepts one or suspends
    /// until one is ready.
    public struct Connections: AsyncSequence, Sendable {
        public typealias Element = BSDSocketTransport
        public typealias Failure = any Error
        let listener: UnixSocketListener

        public func makeAsyncIterator() -> Iterator { Iterator(listener: listener) }

        public struct Iterator: AsyncIteratorProtocol {
            let listener: UnixSocketListener

            public mutating func next() async throws -> BSDSocketTransport? {
                try await listener.next()
            }

            public mutating func next(isolation actor: isolated (any Actor)?) async throws -> BSDSocketTransport? {
                try await listener.next()
            }
        }
    }
}

extension UnixSocketListener: TransportListener {}

extension UnixSocketListener: LoopAcceptingListener {}

/// One event loop's share of a ``UnixSocketListener`` (#0209): it accepts on that loop, and
/// the connections it accepts belong to that loop. See "Accepting on every loop" on
/// ``UnixSocketListener``.
public final class UnixLoopAcceptor: LoopAcceptor, @unchecked Sendable {
    // @unchecked: `holdsTurn` is touched only by the acceptor's task (one at a time, on
    // `loop`); everything else is immutable or atomic.
    public typealias Transport = BSDSocketTransport

    let listener: UnixSocketListener
    let core: SocketCore
    /// The core whose turn follows this one's (Apple platforms).
    private let nextCore: SocketCore
    let loop: BSDEventLoop
    /// Connections accepted here. Written only by this acceptor's task.
    let accepted = Atomic<Int>(0)
    /// Apple platforms: this loop's kqueue reported the socket ready and the turn is not passed
    /// on yet.
    private var holdsTurn = false

    init(listener: UnixSocketListener, core: SocketCore, next: SocketCore, loop: BSDEventLoop) {
        self.listener = listener
        self.core = core
        self.nextCore = next
        self.loop = loop
    }

    public var executor: any TaskExecutor { loop }

    /// Connections this acceptor has accepted.
    public var acceptedConnectionCount: Int { accepted.load(ordering: .relaxed) }

    public func accept() async throws -> BSDSocketTransport? {
        while true {
            guard let listenFD = core.acquire() else { return nil }
            #if canImport(Darwin)
            guard holdsTurn else {
                core.release()
                return nil
            }
            #endif
            let fd = Libc.accept(listenFD, nil, nil)
            let code = errno
            core.release()
            if fd >= 0 {
                #if canImport(Darwin)
                holdsTurn = false
                nextCore.armRead()
                #endif
                accepted.store(accepted.load(ordering: .relaxed) + 1, ordering: .relaxed)
                return listener.makeTransport(fd, loop: loop)
            }
            switch code {
            case EINTR, ECONNABORTED:
                continue
            case EAGAIN:
                #if canImport(Darwin)
                // Another loop took it, or a stale event: wait for this loop's own turn.
                holdsTurn = false
                core.armRead()
                #endif
                return nil
            case EMFILE, ENFILE, ENOBUFS, ENOMEM:
                // Out of descriptors or memory: leave the connection queued and retry shortly
                // (keeping the turn).
                try await Task.sleep(for: .milliseconds(10))
            default:
                if listener.isClosed { return nil }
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
            return false
        }
    }
}
