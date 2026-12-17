#if canImport(Network) && NGTCP2 // macOS builds with the NGTCP2 trait (#0186)
import CNGTCP2
import Darwin
import HTTPCore
@testable import NetworkTransport
import Synchronization
import Testing

/// The ngtcp2 QUIC listener on macOS, next to Network.framework's (#0186), with a
/// Network.framework client: a handshake and stream echo across the two implementations.
/// Loopback, port 0, time limits (AGENTS.md); run through `scripts/guarded.sh`.
@Suite struct NGTCP2QUICTests {
    @Test(.timeLimit(.minutes(1)))
    func networkFrameworkClientEchoesThroughTheNGTCP2Listener() async throws {
        let (identity, _) = try quicTestIdentity()
        let listener = try NGTCP2QUICListener(
            configuration: .init(host: "127.0.0.1", port: 0, quic: testQUICConfiguration()), identity: identity)
        let port = try await listener.start()
        #expect(port != 0)

        let client = try await connectQUIC(port: port)
        var connections = listener.connections.makeAsyncIterator()
        let server = try #require(try await connections.next())
        #expect(client.info.negotiatedALPN == "h3")

        let stream = try await client.openBidirectionalStream()
        try await stream.send(ByteBuffer("ping"), endOfStream: true)
        let peer = try await acceptStream(server)
        let received = try await receiveAll(peer)
        #expect(received == ByteBuffer("ping"))
        try await peer.send(ByteBuffer("pong"), endOfStream: true)
        #expect(try await receiveAll(stream) == ByteBuffer("pong"))

        await client.close(applicationError: 0x100)
        await server.close(applicationError: 0x100)
        await listener.close()
    }

    /// #0214: macOS engines share the port through per-client connected sockets. Many short
    /// connections opened at once (as a load generator's burst does) all complete, on every
    /// engine: none is stuck behind a datagram the kernel queued on another client's socket
    /// between its bind and connect. Spread by address (packing off), each engine accepts some
    /// of them; packed (#0217), they land on as many engines as the burst's pace asks for.
    @Test(.timeLimit(.minutes(1)), arguments: [(1, true), (4, false), (4, true)])
    func shortConnectionBurstsAllCompleteAcrossEngines(engines: Int, pack: Bool) async throws {
        let (identity, _) = try quicTestIdentity()
        let quic = { var quic = testQUICConfiguration(); quic.engineThreads = engines; quic.packEngines = pack; return quic }()
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic), identity: identity)
        let port = try await listener.start()
        let acceptors = try listener.loopAcceptors()
        let rounds = 4, burst = 24
        // Each engine's acceptor echoes one stream per connection, on the engine, and returns
        // how many connections it took; the client task returns -1.
        let counts = try await withThrowingTaskGroup(of: Int.self) { group in
            for acceptor in acceptors {
                group.addTask(executorPreference: acceptor.executor) {
                    var taken = 0
                    try await withThrowingTaskGroup(of: Void.self) { connections in
                        while try await acceptor.waitForConnection() {
                            while let server = try await acceptor.accept() {
                                taken += 1
                                connections.addTask(executorPreference: acceptor.executor) {
                                    let peer = try await acceptStream(server)
                                    let request = try await receiveAll(peer)
                                    try await peer.send(request, endOfStream: true)
                                }
                            }
                        }
                        try await connections.waitForAll()
                    }
                    return taken
                }
            }
            group.addTask {
                for round in 0..<rounds {
                    try await withThrowingTaskGroup(of: Void.self) { clients in
                        for index in 0..<burst {
                            clients.addTask {
                                let client = try await connectQUIC(port: port, quic: quic)
                                let stream = try await client.openBidirectionalStream()
                                let message = ByteBuffer(bytes: "r\(round)c\(index)".utf8)
                                try await stream.send(message, endOfStream: true)
                                #expect(try await receiveAll(stream) == message)
                                await client.close(applicationError: 0x100)
                            }
                        }
                        try await clients.waitForAll()
                    }
                }
                await listener.close()
                return -1
            }
            var counts: [Int] = []
            for try await count in group where count >= 0 { counts.append(count) }
            return counts
        }
        #expect(counts.reduce(0, +) == rounds * burst)
        if engines > 1 && !pack { #expect(counts.filter { $0 > 0 }.count > 1, "connections spread over engines: \(counts)") }
    }

    /// #0217: clients that connect one after another, on a server with room, all land on one
    /// engine; with ``QUICConfiguration/packEngines`` off they spread by address (#0214).
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func sequentialClientsPackOntoOneEngine(pack: Bool) async throws {
        let counts = try await Self.acceptCounts(engines: 4, pack: pack, clients: 8)
        #expect(counts.reduce(0, +) == 8)
        if pack {
            #expect(counts.filter { $0 > 0 }.count == 1, "packed: \(counts)")
        } else {
            #expect(counts.filter { $0 > 0 }.count > 1, "spread: \(counts)")
        }
    }

    /// #0217: an engine that is busy passes new clients on. After its echo, each connection
    /// keeps its engine busy (CPU-bound work in 1 ms slices, as a heavy handler would) until
    /// every client has connected, so clients that connect one at a time still land on more
    /// than one engine. Busy until released, not for a fixed time (#0221): a fixed 30 ms ended
    /// before the next client arrived when the machine was loaded, and nothing spilled.
    @Test(.timeLimit(.minutes(1)))
    func aBusyEngineSpillsNewClientsToTheNext() async throws {
        let counts = try await Self.acceptCounts(engines: 4, pack: true, clients: 4, busyUntilDone: true)
        #expect(counts.reduce(0, +) == 4)
        #expect(counts.filter { $0 > 0 }.count > 1, "spilled: \(counts)")
    }

    /// #0221: a path socket whose last connection ended is disconnected and kept, and the next
    /// new client path connects it again instead of opening (and later closing) a socket:
    /// closing sockets on several engines at once made Darwin drop about 1 in 100,000 new
    /// clients' first Initials. Clients one at a time, each from a new port, on one engine.
    /// With ``QUICConfiguration/reusePathSockets`` off, every path opens its own socket.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func endedPathSocketsAreReusedForNewClients(reuse: Bool) async throws {
        let (identity, _) = try quicTestIdentity()
        var quic = testQUICConfiguration()
        quic.engineThreads = 1
        quic.reusePathSockets = reuse
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic), identity: identity)
        let port = try await listener.start()
        let clients = 8
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await server in listener.connections {
                    let peer = try await acceptStream(server)
                    try await peer.send(try await receiveAll(peer), endOfStream: true)
                }
            }
            for index in 0..<clients {
                let client = try await connectQUIC(port: port)
                let stream = try await client.openBidirectionalStream()
                let message = ByteBuffer(bytes: "client \(index)".utf8)
                try await stream.send(message, endOfStream: true)
                #expect(try await receiveAll(stream) == message)
                await client.close(applicationError: 0x100)
                try await Task.sleep(for: .milliseconds(50))   // the server's connection drains and ends
            }
            let engine = try #require(listener.engines.withLock { $0.first })
            let (opened, reused) = await withCheckedContinuation { continuation in
                engine.perform { continuation.resume(returning: (engine.pathSocketsOpened, engine.pathSocketsReused)) }
            }
            #expect(opened + reused == clients)
            if reuse {
                #expect(opened < clients / 2, "opened \(opened), reused \(reused)")
            } else {
                #expect(reused == 0)
            }
            await listener.close()
            group.cancelAll()
        }
    }

    /// #0222: a flush that wrote everything does not leave a pacing timer behind. ngtcp2 sets
    /// one after every batch of packets (under 100 µs ahead on loopback), and waking for it cost
    /// about 3 engine passes per short connection (a timer pass and an empty flush each). Short
    /// echo connections one at a time on one engine: under one timer per connection.
    @Test(.timeLimit(.minutes(1)))
    func shortConnectionsWakeNoPacingTimers() async throws {
        let (identity, _) = try quicTestIdentity()
        var quic = testQUICConfiguration()
        quic.engineThreads = 1
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic), identity: identity)
        let port = try await listener.start()
        let clients = 8
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await server in listener.connections {
                    let peer = try await acceptStream(server)
                    try await peer.send(try await receiveAll(peer), endOfStream: true)
                }
            }
            for index in 0..<clients {
                let client = try await connectQUIC(port: port)
                let stream = try await client.openBidirectionalStream()
                let message = ByteBuffer(bytes: "client \(index)".utf8)
                try await stream.send(message, endOfStream: true)
                #expect(try await receiveAll(stream) == message)
                await client.close(applicationError: 0x100)
            }
            let engine = try #require(listener.engines.withLock { $0.first })
            let handled = await withCheckedContinuation { continuation in
                engine.perform { continuation.resume(returning: engine.expiriesHandled) }
            }
            #expect(handled < clients, "\(handled) timers for \(clients) connections")
            await listener.close()
            group.cancelAll()
        }
    }

    /// Connects `clients` one at a time to a listener of `engines` engines; each echoes one
    /// stream, then, with `busyUntilDone`, keeps its engine busy until the last client is done
    /// (at most 20 s). Returns how many connections each engine accepted.
    static func acceptCounts(engines: Int, pack: Bool, clients: Int, busyUntilDone: Bool = false) async throws -> [Int] {
        let (identity, _) = try quicTestIdentity()
        var quic = testQUICConfiguration()
        quic.engineThreads = engines
        quic.packEngines = pack
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic), identity: identity)
        let port = try await listener.start()
        let acceptors = try listener.loopAcceptors()
        let clientQUIC = testQUICConfiguration()
        let done = Atomic<Bool>(false)
        return try await withThrowingTaskGroup(of: Int.self) { group in
            for acceptor in acceptors {
                group.addTask(executorPreference: acceptor.executor) {
                    var taken = 0
                    try await withThrowingTaskGroup(of: Void.self) { connections in
                        while try await acceptor.waitForConnection() {
                            while let server = try await acceptor.accept() {
                                taken += 1
                                connections.addTask(executorPreference: acceptor.executor) {
                                    let peer = try await acceptStream(server)
                                    let request = try await receiveAll(peer)
                                    try await peer.send(request, endOfStream: true)
                                    // CPU-bound on the engine thread, yielding every 1 ms.
                                    let deadline = Libc.uptimeNanoseconds() + 20_000_000_000
                                    while busyUntilDone && !done.load(ordering: .relaxed) && Libc.uptimeNanoseconds() < deadline {
                                        let until = Libc.uptimeNanoseconds() + 1_000_000
                                        while Libc.uptimeNanoseconds() < until {}
                                        await Task.yield()
                                    }
                                }
                            }
                        }
                        try await connections.waitForAll()
                    }
                    return taken
                }
            }
            group.addTask {
                for index in 0..<clients {
                    let client = try await connectQUIC(port: port, quic: clientQUIC)
                    let stream = try await client.openBidirectionalStream()
                    let message = ByteBuffer(bytes: "client \(index)".utf8)
                    try await stream.send(message, endOfStream: true)
                    #expect(try await receiveAll(stream) == message)
                    await client.close(applicationError: 0x100)
                    try await Task.sleep(for: .milliseconds(2))   // past the burst window
                }
                done.store(true, ordering: .relaxed)
                await listener.close()
                return -1
            }
            var counts: [Int] = []
            for try await count in group where count >= 0 { counts.append(count) }
            return counts
        }
    }

    /// #0214: a path socket is bound to the port before it is connected, and in between it is
    /// the newest socket on the port, so Darwin queues every client's datagrams on it. One that
    /// is not from the socket's peer keeps its real source, so the engine routes it by that
    /// address instead of handing it to the path's connections.
    @Test(.timeLimit(.minutes(1)))
    func aPathSocketReportsDatagramsQueuedBeforeConnect() throws {
        func udp(port: UInt16, reusePort: Bool) throws -> (fd: Int32, port: UInt16) {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            try #require(fd >= 0)
            if reusePort { _ = BSDSocket.setOption(fd, SOL_SOCKET, SO_REUSEPORT, 1) }
            var address = try #require(BSDSocket.address(host: "127.0.0.1", port: port))
            let length = BSDSocket.length(of: address)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
            }
            try #require(bound == 0)
            return (fd, try #require(BSDSocket.localAddress(fd)).port)
        }
        func send(_ from: Int32, _ text: String, to port: UInt16) throws {
            var address = try #require(BSDSocket.address(host: "127.0.0.1", port: port))
            let length = BSDSocket.length(of: address)
            let sent = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(from, text, text.utf8.count, 0, $0, length) }
            }
            try #require(sent == text.utf8.count)
        }
        let listener = try udp(port: 0, reusePort: true)
        let path = try udp(port: listener.port, reusePort: true)   // bound, not yet connected
        let clientA = try udp(port: 0, reusePort: false)
        let clientB = try udp(port: 0, reusePort: false)
        defer { for fd in [listener.fd, path.fd, clientA.fd, clientB.fd] { close(fd) } }
        try send(clientB.fd, "from B", to: listener.port)   // queued on the newest socket: `path`
        usleep(20_000)
        let peer = try #require(BSDSocket.address(host: "127.0.0.1", port: clientA.port))
        var peerCopy = peer
        let peerLength = BSDSocket.length(of: peer)
        let connected = withUnsafePointer(to: &peerCopy) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(path.fd, $0, peerLength) }
        }
        try #require(connected == 0)
        try send(clientA.fd, "from A", to: listener.port)
        usleep(20_000)

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 16)
        defer { buffer.deallocate() }
        let first = NGTCP2QUICEngine.receivePathDatagram(path.fd, into: buffer, peer: peer, localPort: listener.port)
        #expect(first.count == 6)
        let source = try #require(first.source, "a datagram from another client is not the peer's")
        #expect(BSDSocket.transportAddress(source.0)?.port == clientB.port)
        let second = NGTCP2QUICEngine.receivePathDatagram(path.fd, into: buffer, peer: peer, localPort: listener.port)
        #expect(second.count == 6)
        #expect(second.source == nil)
        #expect(first.destination == nil, "no destination address unless the socket asked for it")
    }

    /// #0230: a path socket whose last connection ended is disconnected and kept free, and
    /// Darwin then binds it to the wildcard address: as the newest socket on the port it
    /// receives every new client's first datagram, to any of the host's addresses. It reports
    /// the address each was sent to, so a new connection is not made with the address of the
    /// socket's last path (the loopback address, for a client on another interface: its replies
    /// went nowhere).
    @Test(.timeLimit(.minutes(1)))
    func aFreePathSocketReportsTheAddressEachDatagramWasSentTo() throws {
        let listener = socket(AF_INET, SOCK_DGRAM, 0)
        let client = socket(AF_INET, SOCK_DGRAM, 0)
        let newClient = socket(AF_INET, SOCK_DGRAM, 0)
        defer { for fd in [client, newClient] { close(fd) } }
        _ = BSDSocket.setOption(listener, SOL_SOCKET, SO_REUSEPORT, 1)
        var any = try #require(BSDSocket.address(host: "0.0.0.0", port: 0))
        let anyLength = BSDSocket.length(of: any)
        try #require(withUnsafePointer(to: &any) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, anyLength) } } == 0)
        let port = try #require(BSDSocket.localAddress(listener)).port
        var loopback = try #require(BSDSocket.address(host: "127.0.0.1", port: 0))
        let loopbackLength = BSDSocket.length(of: loopback)
        for fd in [client, newClient] {
            try #require(withUnsafePointer(to: &loopback) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, loopbackLength) } } == 0)
        }
        var local = try #require(BSDSocket.address(host: "127.0.0.1", port: port))
        let clientPort = try #require(BSDSocket.localAddress(client)).port
        var peer = try #require(BSDSocket.address(host: "127.0.0.1", port: clientPort))
        let localLength = BSDSocket.length(of: local)
        let peerLength = BSDSocket.length(of: peer)
        let path = withUnsafePointer(to: &local) { l in
            withUnsafePointer(to: &peer) { r in
                l.withMemoryRebound(to: sockaddr.self, capacity: 1) { l in
                    r.withMemoryRebound(to: sockaddr.self, capacity: 1) { r in
                        photon_udp_connected_socket(l, localLength, r, peerLength)
                    }
                }
            }
        }
        try #require(path >= 0)
        defer { close(path) }
        // Freed as closeEndedSockets does it: destination addresses on, then disconnected.
        try #require(photon_udp_set_pktinfo(path, 1) == 0)
        var unspecified = sockaddr()
        unspecified.sa_len = UInt8(MemoryLayout<sockaddr>.size)
        unspecified.sa_family = sa_family_t(AF_UNSPEC)
        _ = connect(path, &unspecified, socklen_t(MemoryLayout<sockaddr>.size))
        let bound = try #require(BSDSocket.localAddress(path))
        #expect(bound.port == port)
        #expect(bound.host == "0.0.0.0", "Darwin rebinds a disconnected UDP socket to the wildcard address")
        close(listener)   // which of the port's wildcard sockets Darwin picks varies: leave only this one

        var to = try #require(BSDSocket.address(host: "127.0.0.1", port: port))
        let toLength = BSDSocket.length(of: to)
        let text = "new client"
        let sent = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(newClient, text, text.utf8.count, 0, $0, toLength) }
        }
        try #require(sent == text.utf8.count)
        usleep(20_000)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 2048, alignment: 16)
        defer { buffer.deallocate() }
        let received = NGTCP2QUICEngine.receivePathDatagram(path, into: buffer, peer: peer, localPort: port)
        #expect(received.count == text.utf8.count)
        let source = try #require(received.source)
        #expect(BSDSocket.transportAddress(source.0)?.port == BSDSocket.localAddress(newClient)?.port)
        let destination = try #require(received.destination, "a free socket reports where a datagram was sent")
        let address = try #require(BSDSocket.transportAddress(destination.0))
        #expect(address.port == port)
        #expect(address.host == "127.0.0.1")
    }

    @Test(.timeLimit(.minutes(1)))
    func identityBuiltInMemoryHasNoPKCS12ForOpenSSL() throws {
        let (identity, _) = try quicTestIdentity()
        #expect(identity.pkcs12Source != nil)
        let rebuilt = try TLSIdentity(secIdentity: identity.secIdentity)
        #expect(rebuilt.pkcs12Source == nil)
    }
}
#endif
