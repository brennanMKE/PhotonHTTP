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
/// A connection whose current path changes (the client's NAT rebound it, or it migrated) moves
/// to a connected socket of the new path at its first packet there (#0234), like a new
/// connection on that path: the path's datagrams then arrive on the owner's socket and its
/// packets leave there. Only probes of other paths leave through shard 0's socket, which every
/// engine may send on; Darwin fails a non-blocking send on a socket that another thread is
/// sending on (EWOULDBLOCK), so a path that stayed on it lost packets whenever two engines
/// sent at once.
///
/// ## Packing paths onto few engines (#0217, #0221)
///
/// Shard 0 chooses the engine of each new path once (``QUICPathRouter``) and remembers it while
/// the path's datagrams can still reach shard 0. A new path goes to the lowest-numbered engine
/// that is not held. An engine is held for a while once it is ``LoopLoad/keepThreshold`` busy
/// (time not blocked in `kevent`, ``LoopLoad``): shard 0 checks its own share, and another
/// engine that accepts a routed connection while busy tells shard 0 so through its existing
/// ring into shard 0 (``ForwardedDatagram/Kind/busy``), without waking it. A burst of new paths
/// (more within a millisecond than ``QUICPathRouter/burstLimit`` and than twice the recent rate)
/// holds an engine for the rest of the millisecond once it took its share: a burst arrives
/// faster than any busy share can show, and connections never move once placed. Every engine
/// measures only itself; nothing is shared but the rings. A lightly loaded server so runs on
/// one or two engines, and pays one engine's sleeps and wake-ups per request instead of every
/// engine's; under load more engines are busy and new paths go further up.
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
                // The bytes the kernel holds for the socket (#0223): reading stops once they
                // are read, without the recvfrom that only returns EAGAIN.
                receive(on: socket, available: kqEvents[index].data)
            }
        }
        return count
    }

    /// Reads the datagrams waiting on a path's socket; each is routed by its connection ID.
    ///
    /// A datagram may come from another client: between the socket's `bind` and `connect` it
    /// was the newest socket on the port, so the kernel gave it every sender's datagrams. Those
    /// keep their real source address (and may be forwarded to another engine).
    ///
    /// `available` is the payload bytes `kevent` reported queued (EVFILT_READ's `data`): once
    /// that many are read the socket is left, instead of reading until `EAGAIN`, one syscall
    /// per wake-up for nothing (#0223). A datagram that arrived since is still reported by the
    /// next `kevent` (level-triggered). 0 or less (unknown, or an error to report) reads until
    /// `EAGAIN`.
    private func receive(on socket: QUICPathSocket, available: Int = 0) {
        var remaining = available > 0 ? available : Int.max
        var peer = socket.remote
        var local = socket.local
        let peerLength = Self.length(of: peer)
        let localLength = Self.length(of: local)
        for _ in 0..<64 {
            let (count, source, destination) = Self.receivePathDatagram(socket.fd, into: receiveBuffer, peer: peer,
                                                                        localPort: Self.port(of: socket.local))
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { return }   // drained
                // EINTR, or an ICMP error for an earlier send (ECONNREFUSED: the client's port
                // was closed), reported once instead of a datagram: the datagrams queued behind
                // it are still there (#0219).
                continue
            }
            remaining -= count
            let packet = UnsafeRawBufferPointer(rebasing: receiveBuffer[0..<count])
            if var (other, otherLength) = source {
                // Never treated as this path's: routed (or forwarded) by its own address and ID.
                // A free socket is bound to the wildcard address and receives for every client
                // of the port, on any of the host's addresses: the address the datagram was sent
                // to, not the one the socket's last path used (#0230).
                if var (to, toLength) = destination {
                    dispatch(packet, remote: &other, remoteLength: otherLength, local: &to, localLength: toLength)
                } else {
                    dispatch(packet, remote: &other, remoteLength: otherLength, local: &local, localLength: localLength)
                }
            } else {
                // A socket reused from the free ones reports each datagram's destination until
                // its client's first datagram (#0235): see ``reconnectFreeSocket``.
                if socket.reportsDestination {
                    socket.reportsDestination = false
                    _ = photon_udp_set_pktinfo(socket.fd, 0)
                }
                // From the path's client, on the socket this engine holds for the path: a new
                // connection of the path starts here (#0221).
                dispatch(packet, remote: &peer, remoteLength: peerLength, local: &local, localLength: localLength,
                         ownPath: !socket.isFree)
            }
            if socket.isClosed || remaining <= 0 { return }
        }
    }

    /// One datagram from a path socket: its length (-1 and `errno` on failure), its real
    /// source when that is not `peer` (one queued between the socket's `bind` and `connect`, or
    /// one a free socket received), and then the address it was sent to, when the kernel gave
    /// it (free sockets ask for it, #0230).
    static func receivePathDatagram(_ fd: Int32, into buffer: UnsafeMutableRawBufferPointer,
                                    peer: sockaddr_storage, localPort: UInt16)
        -> (count: Int, source: (sockaddr_storage, socklen_t)?, destination: (sockaddr_storage, socklen_t)?) {
        var peer = peer
        var other = sockaddr_storage()
        var otherLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var to = sockaddr_storage()
        var toLength = socklen_t(0)
        let count = photon_udp_recv_connected(fd, buffer.baseAddress!.assumingMemoryBound(to: UInt8.self), buffer.count,
                                              &peer, &other, &otherLength, &to, &toLength, localPort)
        guard count >= 0, otherLength > 0 else { return (count, nil, nil) }
        return (count, (other, otherLength), toLength > 0 ? (to, toLength) : nil)
    }

    /// The port of `address` (IPv4 or IPv6), in host order.
    static func port(of address: sockaddr_storage) -> UInt16 {
        var address = address
        return withUnsafeBytes(of: &address) { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
    }

    /// The engine that owns a datagram that no route of the receiving engine matched, and
    /// whether that is shard 0 being asked to route it (another engine read a datagram that may
    /// start a connection on a path it does not know): for a packet that may start a
    /// connection, the engine shard 0 chooses for its path (#0217; with packing off, the one
    /// its client address hashes to); otherwise the shard its server-issued destination ID
    /// names.
    ///
    /// `ownPath`: the datagram came from the client of a path whose connected socket this
    /// engine holds. A packet that starts a connection then stays here (#0221): the kernel
    /// delivers the path's datagrams to this engine's socket, and only one socket can be
    /// connected to the path.
    func owner(of bytes: UnsafePointer<UInt8>, versionCID: ngtcp2_version_cid, remote: sockaddr_storage,
               local: sockaddr_storage, ownPath: Bool = false) -> (engine: Int, toRoute: Bool) {
        let count = shards.count
        let starts = bytes[0] & 0x80 != 0 && Self.startsConnection(bytes[0], version: versionCID.version)
        if !starts {
            if versionCID.dcidlen == QUICConnectionID.serverLength, let dcid = versionCID.dcid, Int(dcid[0]) < count {
                return (Int(dcid[0]), false)
            }
        } else if ownPath {
            return (Int(shard), false)
        }
        guard configuration.packEngines else { return (Int(QUICPathKey.hash(remote) % UInt64(count)), false) }
        // Only shard 0 chooses. Its router is mutated in place (a copy would copy its table).
        guard shard == 0, router != nil else { return (0, true) }
        // Shard 0's own load counts like the other engines' reports.
        let now = Libc.uptimeNanoseconds()
        if !hasRoomForPath(now: now) { router!.engineIsBusy(0, now: now) }
        // The destination ID tells a new connection from a reused client port apart from a
        // later packet of a connection that already has an engine (#0221).
        var connectionID: UInt64 = UInt64(versionCID.dcidlen) << 56
        var serverShard = -1
        if let dcid = versionCID.dcid {
            for index in 0..<min(versionCID.dcidlen, 7) { connectionID |= UInt64(dcid[index]) << (8 * UInt64(index)) }
            if versionCID.dcidlen == QUICConnectionID.serverLength { serverShard = Int(dcid[0]) }
        }
        return (router!.owner(of: QUICPathKey(remote: remote, local: local), connectionID: connectionID,
                              serverShard: serverShard, now: now), false)
    }

    /// Whether this engine has room for another client path: less than
    /// ``LoopLoad/keepThreshold`` of its recent time busy (#0217); with
    /// ``QUICConfiguration/packShortConnections``, of its time over the last few milliseconds
    /// (#0222).
    func hasRoomForPath(now: UInt64) -> Bool {
        let share = configuration.packShortConnections ? load.averageBusyFraction(now: now) : load.busyFraction(now: now)
        return share < LoopLoad.keepThreshold
    }

    /// A connection on a path shard 0 routed here was accepted (#0217): if this engine is busy,
    /// shard 0 holds it (gives new paths to other engines for a while). Pushed onto this
    /// engine's ring in shard 0 without a wake-up: it matters only when shard 0 routes the next
    /// new path, and that datagram wakes it.
    func reportLoadAfterAccepting() {
        guard shard != 0, configuration.packEngines, shards.count > 1, !hasRoomForPath(now: Libc.uptimeNanoseconds()) else { return }
        let target = shards[0]
        guard Int(shard) < target.forwarded.producers else { return }
        _ = target.forwarded.ring(for: Int(shard)).push(ForwardedDatagram(busyFrom: shard, hold: QUICPathRouter.busyHold))
    }

    /// Once per load window (#0224): if it is busy,
    /// shard 0 holds it, woken to take the report before it routes the next new path. Shard 0
    /// routes new paths to itself last (``QUICPathRouter``), so the engine taking them is
    /// another one, and a report only at its accepts came too late: the first look after an
    /// idle spell measures a window mostly idle, and shard 0 read the report only after
    /// routing the next path. One clock read per pass; a report (and a wake-up if shard 0
    /// sleeps) at most once per window, only while busy.
    func reportLoadWhileServing() {
        guard shard != 0, router == nil, configuration.packEngines, shards.count > 1 else { return }
        let now = Libc.uptimeNanoseconds()
        guard now >= nextLoadReport else { return }
        // Held until twice the time since the last look, so a busy engine whose passes are
        // long (a handler's CPU-bound work) stays held until its next report.
        let sinceLast = now &- lastLoadReport
        lastLoadReport = now
        nextLoadReport = now &+ LoopLoad.window
        guard !hasRoomForPath(now: now) else { return }
        let hold = min(max(QUICPathRouter.busyHold, 2 * sinceLast), QUICPathRouter.longestBusyHold)
        let target = shards[0]
        guard Int(shard) < target.forwarded.producers,
              target.forwarded.ring(for: Int(shard)).push(ForwardedDatagram(busyFrom: shard, hold: hold)) == nil else { return }
        if target.runQueue.wakeNeeded() { target.wake() }
    }

    /// Whether a long-header packet is an Initial or 0-RTT packet (its destination ID is the
    /// client's choice until the server answers).
    private static func startsConnection(_ first: UInt8, version: UInt32) -> Bool {
        let type = (first & 0x30) >> 4
        // QUIC v2 (RFC 9369) renumbers the types: Initial 1, 0-RTT 2; v1: Initial 0, 0-RTT 1.
        return version == 0x6b33_43cf ? (type == 1 || type == 2) : (type == 0 || type == 1)
    }

    /// Sends a datagram on a connected path socket. A connected socket reports an ICMP error
    /// (the port was unreachable: a client that closed the socket this path's earlier
    /// connection used) on its next send, and that send is not made (#0219): send once more.
    func sendConnected(_ count: Int, on socket: Int32) {
        if Darwin.send(socket, sendBuffer.baseAddress!, count, MSG_DONTWAIT) < 0 {
            if errno == ECONNREFUSED || errno == EHOSTUNREACH || errno == EHOSTDOWN || errno == ENETUNREACH {
                _ = Darwin.send(socket, sendBuffer.baseAddress!, count, MSG_DONTWAIT)
            }
        }
    }

    /// Moves `connection` to a connected socket for `path`, its new current path (#0234): it
    /// gives up its share of the old path's socket and takes the new path's like a new
    /// connection on that path would (``attachSocket(_:)``). The kernel then delivers the new
    /// path's datagrams to this engine directly instead of to the newest unconnected socket
    /// (forwarded from there), and its packets leave on that socket. If no socket can be had
    /// (the 4-tuple is another engine's), the path's packets go through the listener's socket,
    /// as before. Engine thread, between ngtcp2 calls.
    func moveSocket(_ connection: NGTCP2QUICConnection, to path: ngtcp2_path) {
        guard let remote = path.remote.addr, let local = path.local.addr else { return }
        detachSocket(connection)
        connection.socketRemote = Self.storage(remote, length: path.remote.addrlen)
        connection.socketLocal = Self.storage(local, length: path.local.addrlen)
        attachSocket(connection)
        pathSocketMoves += 1
    }

    /// `address` copied into a `sockaddr_storage`.
    static func storage(_ address: UnsafePointer<ngtcp2_sockaddr>, length: ngtcp2_socklen) -> sockaddr_storage {
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { destination in
            destination.copyMemory(from: UnsafeRawBufferPointer(start: address, count: min(Int(length), destination.count)))
        }
        return storage
    }

    /// Gives `connection` its path's connected socket: the one another connection of the path
    /// holds, a free socket connected to the path (#0221), or a new one. Engine thread.
    func attachSocket(_ connection: NGTCP2QUICConnection) {
        let key = QUICPathKey(remote: connection.socketRemote, local: connection.socketLocal)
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
        var remote = connection.socketRemote
        var local = connection.socketLocal
        let remoteLength = Self.length(of: remote)
        let localLength = Self.length(of: local)
        let socket: QUICPathSocket
        if let reused = reconnectFreeSocket(local: &local, localLength: localLength, remote: &remote, remoteLength: remoteLength) {
            socket = reused
            socket.reuse(key: key, remote: connection.socketRemote, local: connection.socketLocal)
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
            socket = QUICPathSocket(fd: fd, key: key, remote: connection.socketRemote, local: connection.socketLocal)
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
                // Connected: its datagrams are its path's, and it needs no destination address.
                // It is turned off at the client's first datagram (``receive(on:available:)``),
                // not now (#0235): a datagram from another client that the kernel matched to the
                // socket while it was still free, but queued only once the connect let go of the
                // socket, would then come without one and be taken as sent to this path's local
                // address. With clients on two of the host's addresses (loopback and a tailnet),
                // a connection accepted so never answered the client from the address it used,
                // and the client's retransmitted Initials went to it until its idle timeout.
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
                    // Before the disconnect: Darwin then binds it to the wildcard address, and it
                    // receives new clients' datagrams to any of the host's addresses (#0230).
                    _ = photon_udp_set_pktinfo(socket.fd, 1)
                    socket.reportsDestination = true
                    var unspecified = sockaddr()
                    unspecified.sa_len = UInt8(MemoryLayout<sockaddr>.size)
                    unspecified.sa_family = sa_family_t(AF_UNSPEC)
                    _ = Darwin.connect(socket.fd, &unspecified, socklen_t(MemoryLayout<sockaddr>.size))
                    receive(on: socket)
                    if !socket.closesForGood && freeSockets.count < freeSocketLimit {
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
    static let freeSocketCapacity = 32

    static func length(of address: sockaddr_storage) -> socklen_t {
        switch Int32(address.ss_family) {
        case AF_INET: socklen_t(MemoryLayout<sockaddr_in>.size)
        case AF_INET6: socklen_t(MemoryLayout<sockaddr_in6>.size)
        default: socklen_t(MemoryLayout<sockaddr_storage>.size)
        }
    }
}

/// Shard 0's choice of engine for new client paths (#0217, #0221). Engine-confined to shard 0.
///
/// A new path goes to the lowest-numbered engine that is not *held*, and the choice is
/// remembered (``lifetime``) so the path's later Initials and 0-RTT packets, which reach shard 0
/// until the owner's connected socket takes the path over, go to the same engine: every
/// connection of one path lives on one engine, the one that holds the path's socket.
///
/// An engine is held for ``busyHold`` after it reports that it is busy (``engineIsBusy(_:now:)``),
/// and for the rest of the current ``burstWindow`` once it took a burst of new paths in it. So
/// a server runs on as few engines as its load keeps busy, and engines whose load eased take
/// new paths again: the lowest ones are always tried first (#0221; #0217's turn went round all
/// engines in order, so a steady stream of short connections used every engine).
///
/// A burst is more new paths within ``burstWindow`` than ``burstLimit`` or twice the recent
/// rate (an average over about 8 windows), whichever is higher. A load generator opens all its
/// connections within a fraction of a millisecond and keeps them, and a burst arrives faster
/// than any busy share can show; spread by the limit, 16 such connections get 4 engines. A
/// bigger burst grows each engine's share over ``burstEngines`` engines up to
/// ``burstPerEngine`` before it spreads further, and only engines held when it began are
/// skipped (its own handshakes make the engines busy): 64 get 4 engines, not all 12 (#0222). A
/// steady stream of new paths at the same rate (short connections) is not a burst: those go by
/// busy share only (#0221).
///
/// An entry that outlives the path is harmless: once the owner holds the path's connected
/// socket, the kernel delivers the path's datagrams there and shard 0 no longer sees them; once
/// the socket is closed, a stale entry only sends the path back to an engine that already
/// served it.
struct QUICPathRouter {
    let engineCount: Int
    private var assignments: [QUICPathKey: (engine: Int, at: UInt64, connectionID: UInt64)] = [:]
    /// Prune expired entries when the table reaches this size.
    private var pruneAt = Self.minimumPrune
    /// Until when each engine takes no new paths (busy, or full for the current burst window).
    private var heldUntil: [UInt64]
    /// The current burst window: when it started, new paths in it, and each engine's.
    private var windowStart: UInt64 = 0
    private var windowCount = 0
    private var inWindow: [Int]
    /// ``heldUntil`` as the current window's burst began.
    private var heldAtBurst: [UInt64]
    /// The last window ended in a burst that goes on in this one (same ``heldAtBurst``).
    private var burstGoesOn = false
    /// New paths per window, an exponential average over about 8 windows, in 1/256ths.
    private var rate: UInt64 = 0
    /// The fewest new paths an engine gets within ``burstWindow`` before the next one gets them:
    /// with 4, a burst of 16 long-lived connections gets 4 engines (#0217: 110k req/s with oha;
    /// 8 gave it 2 engines, 90k).
    static let burstLimit = 4
    /// A bigger burst takes ``burstEngines`` engines, each up to ``burstPerEngine`` paths of it,
    /// before it spreads further (#0222): 64 connections opened at once get 4 engines (sws-bench
    /// h3load keep-alive: 132k req/s at 29–36 µs per request, against 128k at 46 µs over all 12
    /// engines at 4 each). A bigger burst still reaches every engine (16 each).
    /// ``QUICConfiguration/burstEngines`` changes the 4 (#0223): each then takes up to
    /// 64 / `burstEngines` (at least 16), so 64 still fit before the burst spreads further.
    let burstEngines: Int
    let burstPerEngine: Int
    static let burstWindow: UInt64 = 1_000_000
    /// How long an engine that reported busy takes no new paths: two of its busy-share windows
    /// (``LoopLoad/window``). Still busy after, it reports again on the next path it gets.
    static let busyHold: UInt64 = 2_000_000
    /// The longest an engine's own report holds it (#0224): twice the time between its looks
    /// at its load, so at most this long.
    static let longestBusyHold: UInt64 = 100_000_000
    /// The recent rate of new paths (``rate``, per ``burstWindow`` in 1/256ths) from which they
    /// count as a steady stream of short connections, outside a burst (#0225): 2 per window,
    /// 2,000 new connections a second. Below it, and in any burst, shard 0 takes new paths last.
    /// Measured on an M4 Pro (`sws-bench h3load --new-connection`, 12 engines): shard 0 last
    /// for every new path cost 9–17 µs more server CPU per connection, each one handed off.
    static let steadyStream: UInt64 = 2 << 8
    /// How long a choice is remembered after the path's last datagram reached shard 0: longer
    /// than a client retransmits its first Initial.
    static let lifetime: UInt64 = 10_000_000_000
    static let minimumPrune = 1024

    init(engineCount: Int, burstEngines: Int = QUICConfiguration.defaultBurstEngines) {
        precondition(engineCount > 0 && burstEngines > 0)
        self.engineCount = engineCount
        self.burstEngines = burstEngines
        burstPerEngine = max(16, (64 + burstEngines - 1) / burstEngines)
        heldUntil = Array(repeating: 0, count: engineCount)
        inWindow = Array(repeating: 0, count: engineCount)
        heldAtBurst = heldUntil
    }

    /// Paths remembered (tests).
    var count: Int { assignments.count }

    /// The engine that owns a packet that may start a connection on `path`: the one chosen
    /// earlier for the same connection (`connectionID`, from its destination ID, or a
    /// server-issued ID naming that engine, `serverShard`), or the lowest engine not held that
    /// has room for another path in this window (remembered). A new connection from a client
    /// port that an ended connection used is placed like any new path (#0221): under connection
    /// churn most client ports come back within ``lifetime``, and sending each to its old engine
    /// spread them over every engine whatever the load. A connection that shares a path with a
    /// live one never gets here: its packets reach the engine holding the path's socket, which
    /// keeps it.
    ///
    /// An engine's room in a window is ``burstLimit`` paths, or twice the recent rate if that
    /// is higher (a steady stream of short connections is not a burst, #0221), or in a bigger
    /// burst its share of the window over ``burstEngines`` engines, up to ``burstPerEngine``
    /// (#0222).
    mutating func owner(of path: QUICPathKey, connectionID: UInt64 = 0, serverShard: Int = -1, now: UInt64) -> Int {
        if let known = assignments[path], now &- known.at < Self.lifetime,
           known.connectionID == connectionID || known.engine == serverShard {
            assignments[path] = (known.engine, now, known.connectionID)
            return known.engine
        }
        if assignments.count >= pruneAt { prune(now: now) }
        let elapsed = now &- windowStart
        if elapsed >= Self.burstWindow {
            // Close the window (and any empty ones since) into the average.
            let windows = min(elapsed / Self.burstWindow, 64)
            let previousRate = rate
            rate = (rate * 7 + UInt64(windowCount) << 8) / 8
            for _ in 1..<max(windows, 1) { rate = rate * 7 / 8 }
            // A burst that filled the window it began in goes on in the next one.
            burstGoesOn = elapsed < 2 * Self.burstWindow && windowCount >= max(Self.burstLimit, Int(previousRate >> 7))
            windowStart = now
            windowCount = 0
            for engine in 0..<engineCount { inWindow[engine] = 0 }
        }
        let steady = max(Self.burstLimit, Int(rate >> 7))
        let room = max(steady, min((windowCount + burstEngines) / burstEngines, burstPerEngine))
        // In a burst, engines its own handshakes made busy keep taking their share (#0222):
        // only an engine held when the burst began is skipped.
        if windowCount == steady && !burstGoesOn { heldAtBurst = heldUntil }
        let inBurst = windowCount >= steady || burstGoesOn
        // Shard 0 goes last only for paths that may be long-lived: a burst, or new paths at a
        // low rate (#0225). In a steady stream of short connections it takes its share first:
        // each one it keeps saves a hand-off and another engine's wake-up.
        let engine = choose(now: now, room: room, held: inBurst ? heldAtBurst : heldUntil,
                            shardZeroLast: inBurst || rate < Self.steadyStream)
        windowCount += 1
        inWindow[engine] += 1
        assignments[path] = (engine, now, connectionID)
        return engine
    }

    /// `engine` is busy: it takes no new paths for `hold` (``busyHold`` unless it said).
    mutating func engineIsBusy(_ engine: Int, now: UInt64, for hold: UInt64 = Self.busyHold) {
        guard engine < engineCount else { return }
        heldUntil[engine] = max(heldUntil[engine], now &+ hold)
    }

    /// The engine a new path would get at `now` (tests).
    func nextEngine(now: UInt64) -> Int {
        choose(now: now, room: Self.burstLimit, held: heldUntil, shardZeroLast: rate < Self.steadyStream)
    }

    /// The engine at `position` in the order engines take new paths: the lowest first, except
    /// that shard 0 comes last (`shardZeroLast`) when the other engines can take a burst by
    /// themselves (#0224). Shard 0 routes every new path; a few long-lived connections on it
    /// (the first ones of a burst, before the burst shows) left it lightly loaded, and a
    /// lightly loaded thread is the one macOS moves to an efficiency core: about 3× the CPU per
    /// request there. Short connections arriving steadily keep it busy instead, so there it
    /// goes first (#0225).
    @inline(__always)
    private func order(_ position: Int, shardZeroLast: Bool) -> Int {
        shardZeroLast && engineCount > burstEngines ? (position + 1) % engineCount : position
    }

    /// The first engine (in ``order(_:shardZeroLast:)``) not held with fewer than `room` paths
    /// in this window; else the first not held; when every engine is held, the one free soonest.
    private func choose(now: UInt64, room: Int, held heldUntil: [UInt64], shardZeroLast: Bool) -> Int {
        var open = -1
        var soonest = 0
        for position in 0..<engineCount {
            let engine = order(position, shardZeroLast: shardZeroLast)
            if heldUntil[engine] <= now {
                if inWindow[engine] < room { return engine }
                if open < 0 { open = engine }
            }
            if heldUntil[engine] < heldUntil[soonest] { soonest = engine }
        }
        return open >= 0 ? open : soonest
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
    /// The kernel adds each datagram's destination address (IP_PKTINFO): while it is free
    /// (#0230), and once reused until its client's first datagram (#0235).
    var reportsDestination = false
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
    /// Whether a packet on `path` goes to the client its path socket is connected to (or would
    /// be: the path the connection's socket was opened for, #0234).
    func sendsOnSocket(_ path: ngtcp2_path) -> Bool {
        guard let address = path.remote.addr else { return false }
        var peer = socketRemote
        return withUnsafePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                photon_sockaddr_equal(UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr.self), $0) != 0
            }
        }
    }

    /// Whether `path` is the connection's current path (not a probe of another one). Asked only
    /// for a packet that does not go to the path's socket's client.
    func isCurrentPath(_ path: ngtcp2_path) -> Bool {
        guard let conn, let current = ngtcp2_conn_get_path(conn), let remote = path.remote.addr,
              let currentRemote = current.pointee.remote.addr, let local = path.local.addr,
              let currentLocal = current.pointee.local.addr else { return false }
        return photon_sockaddr_equal(UnsafeRawPointer(remote).assumingMemoryBound(to: sockaddr.self),
                                     UnsafeRawPointer(currentRemote).assumingMemoryBound(to: sockaddr.self)) != 0
            && photon_sockaddr_equal(UnsafeRawPointer(local).assumingMemoryBound(to: sockaddr.self),
                                     UnsafeRawPointer(currentLocal).assumingMemoryBound(to: sockaddr.self)) != 0
    }
}
#endif
