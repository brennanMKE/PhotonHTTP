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
        var accepted = 0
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
        state.withLock { $0.core }?.requestClose(abortive: false)
    }

    /// Connections taken by ``connections`` since ``listen()``.
    public var acceptedConnectionCount: Int { state.withLock { $0.accepted } }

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
            state.core = SocketCore(fd: fd, loop: BSDEventLoop.next(), closesOnCancel: false)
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
        let (core, file) = state.withLock { state -> (SocketCore?, (device: UInt64, inode: UInt64)?) in
            state.closed = true
            defer { state.file = nil }
            return (state.core, state.file)
        }
        if let file, let current = UnixSocket.fileIdentity(path), current.isSocket,
           current.device == file.device, current.inode == file.inode {
            unlink(path)
        }
        core?.requestClose(abortive: false)
    }

    private func makeTransport(_ fd: Int32) -> BSDSocketTransport {
        let acceptedAt = Libc.uptimeNanoseconds()
        _ = BSDSocket.setNonBlocking(fd)
        UnixSocket.configureConnection(fd)
        let info = ConnectionInfo(localAddress: TransportAddress(unixPath: path),
                                  peerCredentials: UnixSocket.peerCredentials(fd))
        state.withLock { $0.accepted += 1 }
        let core = SocketCore(fd: fd, loop: BSDEventLoop.next(), closesOnCancel: true)
        return BSDSocketTransport(core: core, info: info, acceptedAt: acceptedAt)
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
            if fd >= 0 { return makeTransport(fd) }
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
