#if canImport(CNGTCP2) && !canImport(Network) && OpenSSL
import CNGTCP2
import CLinuxSystem
import Foundation
import Glibc
import HTTPCore
import Synchronization

/// The thread that runs a Linux ``QUICListener``'s QUIC connections over ngtcp2 (M19 #0162).
///
/// ## Threading
///
/// ngtcp2 is I/O-free and not thread-safe, so one thread owns the UDP socket and every
/// `ngtcp2_conn` of the listener: it receives datagrams, routes them by destination connection
/// ID, runs the connections' timers and writes their packets. It sleeps in `poll` on the socket
/// and an `eventfd` until the earliest connection expiry. Tasks never call ngtcp2: they queue
/// work with ``perform(_:)`` (which wakes the thread), or move bytes through a stream's own
/// bounded buffers (see ``QUICStreamTransport``). Like ``BSDEventLoop``'s threads, it is a
/// Foundation `Thread`; it ends once the listener is closed and its last connection is gone.
///
/// State marked *engine-confined* is only touched on this thread.
final class QUICEngine: @unchecked Sendable {
    // @unchecked: the mutable state is engine-confined or behind `commands`.

    let fd: Int32
    let wakeFD: Int32
    let port: UInt16
    let configuration: QUICConfiguration
    let identityStore: TLSIdentityStore
    let alpnWire: [UInt8]
    let acceptQueue: BoundedAsyncQueue<QUICConnection>
    let closeApplicationError: UInt64
    let maxHandshaking: Int

    struct Commands {
        var queue: [@Sendable () -> Void] = []
        var listening = true
        var stopped: [CheckedContinuation<Void, Never>] = []
        /// The engine thread has ended: every connection is terminated, so work runs at once
        /// on the caller's thread (it only finds `conn == nil` and resumes its waiters).
        var finished = false
    }
    let commands = Mutex(Commands())

    // Engine-confined.
    var connections: [ObjectIdentifier: QUICConnection] = [:]
    var routes: [QUICConnectionID: QUICConnection] = [:]
    var listening = true
    /// QUIC TLS contexts made from the identity's SSL_CTX, newest last. Old ones stay until the
    /// engine ends: an SSL keeps its SSL_CTX (and its ALPN list) in use after a certificate swap.
    var tlsContexts: [(identity: ObjectIdentifier, context: OpaquePointer)] = []
    let receiveBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65_536, alignment: 16)
    let sendBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 65_536, alignment: 16)
    let pathStorage = UnsafeMutablePointer<ngtcp2_path_storage>.allocate(capacity: 1)

    static let initialized: Bool = photon_quic_global_init() == 0

    init(configuration: QUICConfiguration, host: String, port: UInt16, identityStore: TLSIdentityStore,
         pendingConnectionLimit: Int, closeApplicationError: UInt64) throws {
        guard Self.initialized else {
            throw TransportError.failed(code: -1)
        }
        guard let address = BSDSocket.address(host: host, port: port) else {
            throw TransportError.failed(code: EINVAL)
        }
        let fd = socket(Int32(address.ss_family), Int32(SOCK_DGRAM.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { throw TransportError(errno: errno) }
        func fail(_ code: Int32) -> TransportError {
            Glibc.close(fd)
            return TransportError(errno: code)
        }
        _ = BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEADDR, 1)
        if Int32(address.ss_family) == AF_INET6 { _ = BSDSocket.setOption(fd, Int32(IPPROTO_IPV6), IPV6_V6ONLY, 0) }
        if BSDSocket.setNonBlocking(fd) != 0 { throw fail(errno) }
        var bindAddress = address
        let bound = withUnsafePointer(to: &bindAddress) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, BSDSocket.length(of: address)) }
        }
        if bound != 0 { throw fail(errno) }
        _ = photon_udp_enable_pktinfo(fd, Int32(address.ss_family))
        guard let local = BSDSocket.localAddress(fd) else { throw fail(errno) }
        let wake = eventfd(0, Int32(EFD_CLOEXEC | EFD_NONBLOCK))
        guard wake >= 0 else { throw fail(errno) }

        self.fd = fd
        self.wakeFD = wake
        self.port = local.port
        self.configuration = configuration
        self.identityStore = identityStore
        var wire: [UInt8] = []
        for token in configuration.alpn where !token.isEmpty && token.utf8.count <= 255 {
            wire.append(UInt8(token.utf8.count))
            wire.append(contentsOf: token.utf8)
        }
        self.alpnWire = wire
        self.acceptQueue = BoundedAsyncQueue(capacity: pendingConnectionLimit)
        self.closeApplicationError = closeApplicationError
        self.maxHandshaking = max(64, pendingConnectionLimit * 4)
        ngtcp2_path_storage_zero(pathStorage)
    }

    func start() {
        let thread = Thread { [self] in run() }
        thread.name = "photon-quic"
        thread.start()
    }

    deinit {
        Glibc.close(wakeFD)
        receiveBuffer.deallocate()
        sendBuffer.deallocate()
        pathStorage.deallocate()
    }

    // MARK: Commands (any thread)

    /// Runs `work` on the engine thread.
    func perform(_ work: @escaping @Sendable () -> Void) {
        let runNow = commands.withLock { state -> Bool in
            if state.finished { return true }
            state.queue.append(work)
            return false
        }
        if runNow { work() } else { wake() }
    }

    func wake() {
        var one: UInt64 = 1
        _ = Glibc.write(wakeFD, &one, 8)
    }

    /// Stops accepting new connections; connections already accepted keep running. Returns
    /// once the engine has stopped listening.
    func stopListening() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finished = commands.withLock { state -> Bool in
                state.listening = false
                if state.finished { return true }
                state.stopped.append(continuation)
                return false
            }
            if finished { continuation.resume() } else { wake() }
        }
    }

    // MARK: Engine thread

    private func run() {
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0), pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0)]
        while true {
            let (work, stillListening, stopped) = commands.withLock { state -> ([@Sendable () -> Void], Bool, [CheckedContinuation<Void, Never>]) in
                defer { state.queue.removeAll(keepingCapacity: true); state.stopped.removeAll() }
                return (state.queue, state.listening, state.stopped)
            }
            for item in work { item() }
            if listening && !stillListening { stopAccepting() }
            for continuation in stopped { continuation.resume() }
            if !listening && connections.isEmpty { break }

            flushAll()
            let now = photon_quic_now()
            var earliest = UInt64.max
            for connection in connections.values { earliest = min(earliest, connection.expiry) }
            let timeout: Int32 = earliest == .max ? -1 : Int32(clamping: earliest <= now ? 0 : (earliest - now + 999_999) / 1_000_000)
            fds[0].revents = 0
            fds[1].revents = 0
            let ready = poll(&fds, 2, timeout)
            if ready < 0 && errno != EINTR { break }
            if fds[1].revents != 0 {
                var value: UInt64 = 0
                _ = Glibc.read(wakeFD, &value, 8)
            }
            if fds[0].revents != 0 { receiveDatagrams() }
            handleExpiries()
        }
        for connection in Array(connections.values) { connection.terminate(nil) }
        for (_, context) in tlsContexts { photon_quic_ssl_ctx_free(context) }
        tlsContexts.removeAll()
        Glibc.close(fd)   // frees the port now; wakeFD stays open until deinit (wake() may still write)
        // Work queued after the last loop pass would never run: run it here, and from now on at
        // once in perform(_:). A task awaiting close() of a connection that already ended would
        // otherwise wait forever (#0162: a SIGTERM shutdown hung after load).
        let (work, stopped) = commands.withLock { state -> ([@Sendable () -> Void], [CheckedContinuation<Void, Never>]) in
            state.finished = true
            defer { state.queue.removeAll(); state.stopped.removeAll() }
            return (state.queue, state.stopped)
        }
        for item in work { item() }
        for continuation in stopped { continuation.resume() }
    }

    private func stopAccepting() {
        listening = false
        acceptQueue.finish()
        // Connections still in the handshake, or handed over but not taken, are closed.
        for connection in Array(connections.values) where !connection.isTaken {
            connection.closeNow(applicationError: closeApplicationError)
        }
    }

    private func flushAll() {
        for connection in Array(connections.values) { connection.flush() }
    }

    private func handleExpiries() {
        let now = photon_quic_now()
        for connection in Array(connections.values) where connection.expiry <= now {
            connection.handleExpiry(now: now)
        }
    }

    private func receiveDatagrams() {
        var remote = sockaddr_storage()
        var local = sockaddr_storage()
        for _ in 0..<64 {
            var remoteLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            var localLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = photon_udp_recv(fd, receiveBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self), receiveBuffer.count,
                                        &remote, &remoteLength, &local, &localLength, port)
            if count < 0 {
                if errno == EINTR { continue }
                return   // EAGAIN: drained
            }
            dispatch(UnsafeRawBufferPointer(rebasing: receiveBuffer[0..<count]),
                     remote: &remote, remoteLength: remoteLength, local: &local, localLength: localLength)
        }
    }

    private func dispatch(_ packet: UnsafeRawBufferPointer, remote: inout sockaddr_storage, remoteLength: socklen_t,
                          local: inout sockaddr_storage, localLength: socklen_t) {
        let bytes = packet.baseAddress!.assumingMemoryBound(to: UInt8.self)
        var versionCID = ngtcp2_version_cid()
        let decoded = ngtcp2_pkt_decode_version_cid(&versionCID, bytes, packet.count, Int(QUICConnectionID.serverLength))
        guard decoded == 0, let dcid = versionCID.dcid else { return }   // unsupported version or garbage
        let key = QUICConnectionID(dcid, count: versionCID.dcidlen)
        withUnsafeMutablePointer(to: &remote) { remotePointer in
            withUnsafeMutablePointer(to: &local) { localPointer in
                remotePointer.withMemoryRebound(to: ngtcp2_sockaddr.self, capacity: 1) { remoteAddress in
                    localPointer.withMemoryRebound(to: ngtcp2_sockaddr.self, capacity: 1) { localAddress in
                        var path = ngtcp2_path(local: ngtcp2_addr(addr: localAddress, addrlen: ngtcp2_socklen(localLength)),
                                               remote: ngtcp2_addr(addr: remoteAddress, addrlen: ngtcp2_socklen(remoteLength)),
                                               user_data: nil)
                        if let connection = routes[key] {
                            connection.receive(bytes, count: packet.count, path: &path)
                        } else {
                            accept(bytes, count: packet.count, path: &path, remote: remotePointer.pointee, local: localPointer.pointee)
                        }
                    }
                }
            }
        }
    }

    private func accept(_ bytes: UnsafePointer<UInt8>, count: Int, path: inout ngtcp2_path,
                        remote: sockaddr_storage, local: sockaddr_storage) {
        guard listening else { return }
        guard connections.values.lazy.filter({ !$0.isHandedOver }).count < maxHandshaking else { return }
        var header = ngtcp2_pkt_hd()
        guard ngtcp2_accept(&header, bytes, count) == 0 else { return }
        guard let context = currentTLSContext() else { return }
        let connection = QUICConnection(engine: self, remote: remote, local: local)
        guard connection.open(context: context, header: &header, path: &path) else { return }
        connections[ObjectIdentifier(connection)] = connection
        connection.addInitialRoutes(original: QUICConnectionID(header.dcid))
        connection.receive(bytes, count: count, path: &path)
    }

    /// The QUIC TLS context for the store's current identity (made on first use).
    private func currentTLSContext() -> OpaquePointer? {
        let identity = identityStore.identity
        let id = ObjectIdentifier(identity.context)
        if let last = tlsContexts.last, last.identity == id { return last.context }
        let made = alpnWire.withUnsafeBufferPointer {
            photon_quic_ssl_ctx_new(identity.context.pointer, $0.baseAddress, UInt32($0.count))
        }
        guard let made else { return nil }
        tlsContexts.append((id, made))
        return made
    }

    // MARK: Routing (engine-confined)

    func addRoute(_ id: QUICConnectionID, to connection: QUICConnection) { routes[id] = connection }
    func removeRoute(_ id: QUICConnectionID, of connection: QUICConnection) {
        if routes[id] === connection { routes.removeValue(forKey: id) }
    }

    func remove(_ connection: QUICConnection) {
        connections.removeValue(forKey: ObjectIdentifier(connection))
        for id in connection.routeIDs where routes[id] === connection { routes.removeValue(forKey: id) }
    }

    /// Sends one datagram on `path` (the addresses ngtcp2 chose). A full socket buffer drops it;
    /// QUIC's loss recovery sends it again.
    func send(_ count: Int, path: ngtcp2_path) {
        _ = photon_udp_send(fd, sendBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self), count,
                            path.remote.addr, socklen_t(path.remote.addrlen),
                            path.local.addr, socklen_t(path.local.addrlen))
    }
}

/// A QUIC connection ID as a fixed-size, allocation-free dictionary key.
struct QUICConnectionID: Hashable, Sendable {
    /// The length of the connection IDs this server issues (photon_quic.c).
    static let serverLength = 18
    var length: UInt8
    var a: UInt64 = 0, b: UInt64 = 0, c: UInt32 = 0

    init(_ bytes: UnsafePointer<UInt8>, count: Int) {
        length = UInt8(min(count, 20))
        var raw = (UInt64(0), UInt64(0), UInt32(0))
        withUnsafeMutableBytes(of: &raw) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(start: bytes, count: Int(length)))
        }
        (a, b, c) = raw
    }

    init(_ cid: ngtcp2_cid) {
        var cid = cid
        let count = cid.datalen
        self = withUnsafeBytes(of: &cid.data) { raw in
            QUICConnectionID(raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: count)
        }
    }
}
#endif
