// macOS ngtcp2 engines sharing one UDP port (#0214), with the NGTCP2 trait.
#if HTTP3 && canImport(CNGTCP2) && NGTCP2 && !os(Linux)
import CNGTCP2
import Darwin
import HTTPCore

/// ## Sharing the port on macOS (#0214)
///
/// Darwin's `SO_REUSEPORT` does not spread datagrams over unconnected sockets: the newest one
/// gets them all. So only shard 0 binds the port unconnected, and each client address (path)
/// gets its own UDP socket on the engine that owns its connections, bound to the same local
/// address and port and connected to the client. The kernel delivers a datagram to the most
/// specific matching socket, so after a path's first datagram its traffic arrives on its own
/// socket, on its engine, and leaves through it with a plain `send`: no address or
/// `IP_PKTINFO` per datagram, nothing shared between engines.
///
/// A path's socket is shared by every connection the client runs from that address (a client
/// may multiplex connections on one UDP socket, or reuse its port after abandoning a
/// connection): the kernel allows only one socket per 4-tuple. So every connection of a path
/// lives on one engine: a datagram that starts a connection (Initial or 0-RTT, whose
/// destination ID the client chose) goes to the engine shard 0 chose for its path
/// (``owner(of:versionCID:remote:local:)``); any other goes to the engine whose shard its
/// server-issued ID names.
///
/// Shard 0's socket sees only what no connected socket matches: a path's first Initial(s), and
/// packets from an address a connection migrated to. It forwards each to its owner through that
/// engine's single-producer ring: once or twice per path, not per request.
///
/// ## Packing paths onto few engines (#0217)
///
/// Shard 0 chooses the engine of each new path once (``QUICPathRouter``) and remembers it while
/// the path's datagrams can still reach shard 0. New paths go to one engine, the router's
/// *cursor*, while that engine is less than ``LoopLoad/keepThreshold`` busy (time not blocked in
/// `kevent`, ``LoopLoad``), and to the next engine once it is not: the way the kqueue loops
/// pass the accept turn (#0211). An engine that accepts a routed connection while busy tells
/// shard 0 so through its existing ring into shard 0 (``ForwardedDatagram/Kind/busy``), without
/// waking it. A burst of new paths (more than ``QUICPathRouter/burstLimit`` within a
/// millisecond) moves the turn on too: it arrives faster than any busy share can show, and
/// connections never move once placed. Every engine measures only itself; nothing is shared
/// but the rings. A lightly loaded server so runs on one or two engines, and pays one engine's
/// sleeps and wake-ups per request instead of every engine's; under load the turn moves on and
/// every engine works.
/// ``QUICConfiguration/packEngines`` false restores #0214's spread by a hash of the client
/// address.
///
/// Another engine that reads a datagram starting a connection from an unknown path (one the
/// kernel queued on its socket between `bind` and `connect`) sends it to shard 0 to be routed
/// (``ForwardedDatagram/Kind/route``), so only shard 0 decides.
///
/// A socket that cannot be opened (descriptors ran out, or the 4-tuple is still held by a
/// socket the kernel has not released) leaves the connection on shard 0's socket: its datagrams
/// are then forwarded one by one, which is slower but correct.
extension NGTCP2QUICEngine {
    /// Adds `fd` to the engine's kqueue, at once (a change left for a later `kevent` could
    /// apply to a descriptor number another thread reused after the socket closed).
    @discardableResult
    func watch(_ fd: Int32) -> Bool {
        var change = kevent(ident: UInt(fd), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD), fflags: 0,
                            data: 0, udata: nil)
        return kevent(kq, &change, 1, nil, 0, nil) == 0
    }

    /// Waits up to `timeout` ms (-1: forever) for the engine's descriptors and handles what is
    /// ready: the wake pipe, the listener socket and the paths' sockets.
    ///
    /// A blocking wait (`blocking`) counts as idle time in the engine's busy share (#0217)
    /// before the events are handled (#0221): a new path routed, or a connection accepted,
    /// right after a long sleep must not see that sleep as busy time.
    func waitForEvents(timeout: Int32, blocking: Bool) -> Int32 {
        var spec = timespec(tv_sec: Int(timeout / 1000), tv_nsec: Int(timeout % 1000) * 1_000_000)
        let blockedAt = blocking ? Libc.uptimeNanoseconds() : 0
        let count = timeout < 0 ? kevent(kq, nil, 0, kqEvents, Self.kqEventCapacity, nil) : kevent(kq, nil, 0, kqEvents, Self.kqEventCapacity, &spec)
        if blocking { load.idled(from: blockedAt, to: Libc.uptimeNanoseconds()) }
        guard count > 0 else { return count }
        for index in 0..<Int(count) {
            let ready = Int32(kqEvents[index].ident)
            if ready == wakeFD {
                drainWake()
            } else if ready == fd {
                receiveDatagrams()
            } else if let socket = sockets[ready] {
                receive(on: socket)
            }
        }
        return count
    }

    /// Reads the datagrams waiting on a path's socket; each is routed by its connection ID.
    ///
    /// A datagram may come from another client: between the socket's `bind` and `connect` it
    /// was the newest socket on the port, so the kernel gave it every sender's datagrams. Those
    /// keep their real source address (and may be forwarded to another engine).
    private func receive(on socket: QUICPathSocket) {
        var peer = socket.remote
        var local = socket.local
        let peerLength = Self.length(of: peer)
        let localLength = Self.length(of: local)
        for _ in 0..<64 {
            let (count, source) = Self.receivePathDatagram(socket.fd, into: receiveBuffer, peer: peer)
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }   // drained
                // EINTR, or an ICMP error for an earlier send (ECONNREFUSED: the client's port
                // was closed), reported once instead of a datagram: the datagrams queued behind
                // it are still there (#0219).
                continue
            }
            let packet = UnsafeRawBufferPointer(rebasing: receiveBuffer[0..<count])
            if var (other, otherLength) = source {
                // Never treated as this path's: routed (or forwarded) by its own address and ID.
                dispatch(packet, remote: &other, remoteLength: otherLength, local: &local, localLength: localLength)
            } else {
                dispatch(packet, remote: &peer, remoteLength: peerLength, local: &local, localLength: localLength)
            }
            if socket.isClosed { return }
        }
    }

    /// One datagram from a path socket: its length (-1 and `errno` on failure), and its real
    /// source when that is not `peer` (one queued between the socket's `bind` and `connect`).
    static func receivePathDatagram(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer,
                                    peer: sockaddr_storage) -> (count: Int, source: (sockaddr_storage, socklen_t)?) {
        var peer = peer
        var other = sockaddr_storage()
        var otherLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let count = photon_udp_recv_connected(fd, buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), buffer.count,
                                              &peer, &other, &otherLength)
        return (count, count >= 0 && otherLength > 0 ? (other, otherLength) : nil)
    }

    /// The engine that owns a datagram that no route of the receiving engine matched, and
    /// whether that is shard 0 being asked to route it (another engine read a datagram that may
    /// start a connection on a path it does not know): for a packet that may start a
    /// connection, the engine shard 0 chooses for its path (#0217; with packing off, the one
    /// its client address hashes to); otherwise the shard its server-issued destination ID
    /// names.
    func owner(of bytes: UnsafePointer<UInt8>, versionCID: ngtcp2_version_cid, remote: sockaddr_storage,
               local: sockaddr_storage) -> (engine: Int, toRoute: Bool) {
        let count = shards.count
        if bytes[0] & 0x80 == 0 || !Self.startsConnection(bytes[0], version: versionCID.version) {
            if versionCID.dcidlen == QUICConnectionID.serverLength, let dcid = versionCID.dcid, Int(dcid[0]) < count {
                return (Int(dcid[0]), false)
            }
        }
        guard configuration.packEngines else { return (Int(QUICPathKey.hash(remote) % UInt64(count)), false) }
        // Only shard 0 chooses. Its router is mutated in place (a copy would copy its table).
        guard shard == 0, router != nil else { return (0, true) }
        // Shard 0 itself holds the turn: its own load decides whether it keeps it.
        if router!.cursor == 0 && !hasRoomForPath() { router!.engineIsBusy(0) }
        return (router!.owner(of: QUICPathKey(remote: remote, local: local), now: Libc.uptimeNanoseconds()), false)
    }

    /// Whether this engine has room for another client path: less than
    /// ``LoopLoad/keepThreshold`` of its recent time busy (#0217).
    func hasRoomForPath() -> Bool {
        load.busyFraction(now: Libc.uptimeNanoseconds()) < LoopLoad.keepThreshold
    }

    /// A connection on a path shard 0 routed here was accepted (#0217): if this engine is busy,
    /// shard 0 moves its cursor on. Pushed onto this engine's ring in shard 0 without a wake-up:
    /// it matters only when shard 0 routes the next new path, and that datagram wakes it.
    func reportLoadAfterAccepting() {
        guard shard != 0, configuration.packEngines, shards.count > 1, !hasRoomForPath() else { return }
        let target = shards[0]
        guard Int(shard) < target.forwarded.producers else { return }
        _ = target.forwarded.ring(for: Int(shard)).push(ForwardedDatagram(busyFrom: shard))
    }

    /// Whether a long-header packet is an Initial or 0-RTT packet (its destination ID is the
    /// client's choice until the server answers).
    private static func startsConnection(_ first: UInt8, version: UInt32) -> Bool {
        let type = (first & 0x30) >> 4
        // QUIC v2 (RFC 9369) renumbers the types: Initial 1, 0-RTT 2; v1: Initial 0, 0-RTT 1.
        return version == 0x6b33_43cf ? (type == 1 || type == 2) : (type == 0 || type == 1)
    }

    /// Gives `connection` its path's connected socket: the one another connection of the path
    /// holds, a free socket connected to the path (#0221), or a new one. Engine thread.
    func attachSocket(_ connection: NGTCP2QUICConnection) {
        let key = QUICPathKey(remote: connection.remote, local: connection.local)
        if let shared = pathSockets[key] {
            // Another connection of the path, or a new one on a client port that a connection
            // which just ended used: the socket may hold an ICMP error from sends to the old
            // client socket, which would cost the next send (#0219). Cleared here.
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(shared.fd, SOL_SOCKET, SO_ERROR, &error, &length)
            shared.users += 1
            connection.socket = shared.fd
            return
        }
        var remote = connection.remote
        var local = connection.local
        let remoteLength = Self.length(of: connection.remote)
        let localLength = Self.length(of: connection.local)
        let socket: QUICPathSocket
        if let reused = reconnectFreeSocket(local: &local, localLength: localLength, remote: &remote, remoteLength: remoteLength) {
            socket = reused
            socket.reuse(key: key, remote: connection.remote, local: connection.local)
            pathSocketsReused += 1
        } else {
            let fd = withUnsafePointer(to: &local) { localPointer in
                withUnsafePointer(to: &remote) { remotePointer in
                    localPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { l in
                        remotePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { r in
                            photon_udp_connected_socket(l, localLength, r, remoteLength)
                        }
                    }
                }
            }
            guard fd >= 0 else { return }   // stays on the listener's socket
            guard watch(fd) else { return Self.closeDescriptor(fd) }
            socket = QUICPathSocket(fd: fd, key: key, remote: connection.remote, local: connection.local)
            sockets[fd] = socket
            pathSocketsOpened += 1
        }
        pathSockets[key] = socket
        connection.socket = socket.fd
    }

    /// A free socket (#0221), connected to `remote`, or `nil` (none of the family is free, or
    /// another socket holds the path). A socket that connected from another local address, or
    /// failed in another way, is closed at the end of the pass.
    private func reconnectFreeSocket(local: inout sockaddr_storage, localLength: socklen_t,
                                     remote: inout sockaddr_storage, remoteLength: socklen_t) -> QUICPathSocket? {
        var index = freeSockets.count - 1
        while index >= 0 {
            let socket = freeSockets[index]
            let result = withUnsafePointer(to: &local) { localPointer in
                withUnsafePointer(to: &remote) { remotePointer in
                    localPointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { l in
                        remotePointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { r in
                            photon_udp_reconnect(socket.fd, l, localLength, r, remoteLength)
                        }
                    }
                }
            }
            if result == 0 {
                freeSockets.remove(at: index)
                return socket
            }
            if result == -1 && errno == EAFNOSUPPORT {   // another family: try an older one
                index -= 1
                continue
            }
            if result == -1 && errno == EADDRINUSE { return nil }   // the path is another socket's
            // Connected from another local address, or in an unknown state: closed.
            freeSockets.remove(at: index)
            socket.isFree = false
            socket.closesForGood = true
            socket.isClosing = true
            closingSockets.append(socket)
            index = min(index, freeSockets.count) - 1
        }
        return nil
    }

    /// Releases `connection`'s share of its path's socket. After the last one the socket is
    /// closed at the end of the engine's pass (``closeEndedSockets(reading:)``), not here.
    /// Engine thread.
    func detachSocket(_ connection: NGTCP2QUICConnection) {
        let fd = connection.socket
        guard fd >= 0 else { return }
        connection.socket = -1
        guard let socket = sockets[fd] else { return }
        socket.users -= 1
        guard socket.users == 0, !socket.isClosing else { return }
        socket.isClosing = true
        closingSockets.append(socket)
    }

    /// Disconnects the path sockets whose last connection ended (#0219, #0221), and keeps them
    /// for later paths. Engine thread, between passes (never inside an ngtcp2 call).
    ///
    /// - Datagrams still queued are read first and routed like any other: another client's
    ///   first Initial (queued while the socket was being connected), or a new connection
    ///   from the same client port, which then takes the socket over instead.
    /// - The socket is disconnected (`connect` with `AF_UNSPEC`), then read again: while
    ///   Darwin disconnects it, it briefly matches any new client's datagram (a first Initial).
    /// - Then it is kept, still watched, in ``freeSockets`` (up to ``freeSocketLimit``), and
    ///   the next new path connects it again (``attachSocket(_:)``) instead of opening a socket.
    ///   Closing it would lose datagrams: a datagram the kernel matched to the socket during
    ///   the disconnect is queued on it only once the disconnect returns, and if the socket is
    ///   closed by then the datagram is dropped. With several engines closing sockets at once,
    ///   about 1 in 100,000 new connections lost its first Initial so and waited out a 1 s
    ///   retransmission (#0221). A kept socket reads such a datagram whenever it lands.
    /// - Past the limit (and at engine end) a socket is closed after its disconnect.
    func closeEndedSockets(reading: Bool = true) {
        while !closingSockets.isEmpty {
            let closing = closingSockets
            closingSockets.removeAll(keepingCapacity: true)
            for socket in closing where !socket.isClosed {
                socket.isClosing = false
                if reading && socket.users == 0 { receive(on: socket) }
                guard socket.users == 0 else { continue }   // a new connection of the path took it
                if pathSockets[socket.key] === socket { pathSockets.removeValue(forKey: socket.key) }
                if reading {
                    var unspecified = sockaddr()
                    unspecified.sa_len = UInt8(MemoryLayout<sockaddr>.size)
                    unspecified.sa_family = sa_family_t(AF_UNSPEC)
                    _ = Darwin.connect(socket.fd, &unspecified, socklen_t(MemoryLayout<sockaddr>.size))
                    receive(on: socket)
                    if !socket.closesForGood && freeSockets.count < Self.freeSocketLimit {
                        socket.isFree = true
                        freeSockets.append(socket)
                        continue
                    }
                }
                closeNow(socket)
            }
        }
        if !reading {
            for socket in freeSockets { closeNow(socket) }
            freeSockets.removeAll()
        }
    }

    private func closeNow(_ socket: QUICPathSocket) {
        sockets.removeValue(forKey: socket.fd)
        socket.isClosed = true
        Self.closeDescriptor(socket.fd)   // also removes it from the kqueue
    }

    /// Most disconnected path sockets an engine keeps for later paths (#0221). Each sits in the
    /// kernel's list of unconnected sockets on the port, which every new client's first
    /// datagram walks.
    static let freeSocketLimit = 32

    static func length(of address: sockaddr_storage) -> socklen_t {
        switch Int32(address.ss_family) {
        case AF_INET: socklen_t(MemoryLayout<sockaddr_in>.size)
        case AF_INET6: socklen_t(MemoryLayout<sockaddr_in6>.size)
        default: socklen_t(MemoryLayout<sockaddr_storage>.size)
        }
    }
}

/// Shard 0's choice of engine for new client paths (#0217). Engine-confined to shard 0.
///
/// A new path goes to the ``cursor`` engine, and the choice is remembered (``lifetime``) so the
/// path's later Initials and 0-RTT packets, which reach shard 0 until the owner's connected
/// socket takes the path over, go to the same engine: every connection of one path lives on
/// one engine, the one that holds the path's socket. The cursor moves on when the cursor
/// engine reports it is busy (``engineIsBusy(_:)``), and after ``burstLimit`` new paths within
/// ``burstWindow``.
///
/// An entry that outlives the path is harmless: once the owner holds the path's connected
/// socket, the kernel delivers the path's datagrams there and shard 0 no longer sees them; once
/// the socket is closed, a stale entry only sends the path back to an engine that already
/// served it.
struct QUICPathRouter {
    let engineCount: Int
    /// The engine new paths go to.
    private(set) var cursor = 0
    private var assignments: [QUICPathKey: (engine: Int, at: UInt64)] = [:]
    /// Prune expired entries when the table reaches this size.
    private var pruneAt = Self.minimumPrune
    /// New paths the cursor engine got in the current burst window, and when it started.
    private var burstCount = 0
    private var burstStart: UInt64 = 0
    /// The most new paths the cursor engine gets within ``burstWindow`` before the turn moves
    /// on. A burst of new paths arrives faster than any engine's busy share can show it: a load
    /// generator opens all its connections within a fraction of a millisecond, and keeps them,
    /// so where they land decides how many engines serve the run. A burst is taken as load
    /// ahead of time. Measured on an M4 Pro with oha (`issues/0217.md`): 4 gives a 16-connection
    /// burst 4 engines (110k req/s, the 4-engine rate); 8 gives it 2 (90k).
    static let burstLimit = 4
    static let burstWindow: UInt64 = 1_000_000
    /// How long a choice is remembered after the path's last datagram reached shard 0: longer
    /// than a client retransmits its first Initial.
    static let lifetime: UInt64 = 10_000_000_000
    static let minimumPrune = 1024

    init(engineCount: Int) {
        precondition(engineCount > 0)
        self.engineCount = engineCount
    }

    /// Paths remembered (tests).
    var count: Int { assignments.count }

    /// The engine that owns `path`: the one chosen earlier, or the cursor (remembered).
    mutating func owner(of path: QUICPathKey, now: UInt64) -> Int {
        if let known = assignments[path], now &- known.at < Self.lifetime {
            assignments[path] = (known.engine, now)
            return known.engine
        }
        if assignments.count >= pruneAt { prune(now: now) }
        if now &- burstStart >= Self.burstWindow {
            burstStart = now
            burstCount = 0
        } else if burstCount >= Self.burstLimit {
            advance(now: now)
        }
        burstCount += 1
        assignments[path] = (cursor, now)
        return cursor
    }

    private mutating func advance(now: UInt64) {
        cursor = (cursor + 1) % engineCount
        burstStart = now
        burstCount = 0
    }

    /// `engine` is busy: if it holds the turn, the next engine gets new paths.
    mutating func engineIsBusy(_ engine: Int) {
        guard engine == cursor else { return }
        advance(now: burstStart)
    }

    private mutating func prune(now: UInt64) {
        assignments = assignments.filter { now &- $0.value.at < Self.lifetime }
        pruneAt = max(Self.minimumPrune, assignments.count * 2)
    }
}

/// A path's connected UDP socket on macOS (#0214), shared by the path's connections.
/// Engine-confined.
final class QUICPathSocket {
    let fd: Int32
    private(set) var key: QUICPathKey
    private(set) var remote: sockaddr_storage
    private(set) var local: sockaddr_storage
    var users = 1
    /// Its last connection ended; waiting in ``NGTCP2QUICEngine/closingSockets`` (#0219).
    var isClosing = false
    /// Disconnected and kept in ``NGTCP2QUICEngine/freeSockets`` (#0221).
    var isFree = false
    /// Closed, not kept, once its last connection ended (#0221).
    var closesForGood = false
    var isClosed = false

    init(fd: Int32, key: QUICPathKey, remote: sockaddr_storage, local: sockaddr_storage) {
        self.fd = fd
        self.key = key
        self.remote = remote
        self.local = local
    }

    /// A free socket connected to another path (#0221).
    func reuse(key: QUICPathKey, remote: sockaddr_storage, local: sockaddr_storage) {
        self.key = key
        self.remote = remote
        self.local = local
        users = 1
        isFree = false
    }
}

/// A path (client address and port, local address and port) as a dictionary key.
struct QUICPathKey: Hashable {
    var remoteAddress: (UInt64, UInt64) = (0, 0)
    var localAddress: (UInt64, UInt64) = (0, 0)
    var ports: UInt32 = 0
    var family: UInt8 = 0

    init(remote: sockaddr_storage, local: sockaddr_storage) {
        let r = Self.parts(remote)
        let l = Self.parts(local)
        remoteAddress = r.address
        localAddress = l.address
        ports = UInt32(r.port) << 16 | UInt32(l.port)
        family = remote.ss_family
    }

    /// FNV-1a over the client's address and port: spreads paths over engines.
    static func hash(_ remote: sockaddr_storage) -> UInt64 {
        let p = parts(remote)
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for word in [p.address.0, p.address.1, UInt64(p.port)] {
            var value = word
            for _ in 0..<8 {
                h = (h ^ (value & 0xff)) &* 0x0000_0100_0000_01b3
                value >>= 8
            }
        }
        return h
    }

    private static func parts(_ address: sockaddr_storage) -> (address: (UInt64, UInt64), port: UInt16) {
        var copy = address
        return withUnsafeBytes(of: &copy) { raw in
            switch Int32(address.ss_family) {
            case AF_INET:
                // sockaddr_in: len, family, port (2), addr (4)
                return ((UInt64(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)), 0),
                        raw.loadUnaligned(fromByteOffset: 2, as: UInt16.self))
            case AF_INET6:
                // sockaddr_in6: len, family, port (2), flowinfo (4), addr (16)
                return ((raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self), raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)),
                        raw.loadUnaligned(fromByteOffset: 2, as: UInt16.self))
            default:
                return ((0, 0), 0)
            }
        }
    }

    static func == (a: QUICPathKey, b: QUICPathKey) -> Bool {
        a.remoteAddress == b.remoteAddress && a.localAddress == b.localAddress && a.ports == b.ports && a.family == b.family
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(remoteAddress.0)
        hasher.combine(remoteAddress.1)
        hasher.combine(localAddress.0)
        hasher.combine(localAddress.1)
        hasher.combine(ports)
    }
}

extension NGTCP2QUICConnection {
    /// Whether a packet on `path` goes to the client its path socket is connected to.
    func sendsOnSocket(_ path: ngtcp2_path) -> Bool {
        guard let address = path.remote.addr else { return false }
        var peer = remote
        return withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                photon_sockaddr_equal(UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr.self), $0) != 0
            }
        }
    }
}
#endif
