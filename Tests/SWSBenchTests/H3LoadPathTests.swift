// #0227: h3load's NAT rebinding, active migration and loss modes against Photon's ngtcp2
// engines, on Linux (HTTP3 with OpenSSL) and on macOS with the NGTCP2 trait.
#if HTTP3 && canImport(CNGTCP2) && ((os(Linux) && OpenSSL) || NGTCP2)
@testable import SWSBench
import Foundation
import HTTP3
import HTTPCore
import HTTPTestSupport
@testable import NetworkTransport
import CNGTCP2
import Synchronization
import Testing

/// A client that moves to a new UDP port (NAT rebinding: the server only sees packets from a
/// new address; or active migration with path validation), or that loses and reorders
/// datagrams, keeps getting every response, without waiting out a path validation timeout.
/// Loopback, port 0, time limits (AGENTS.md).
@Suite(.timeLimit(.minutes(2)))
struct H3LoadPathTests {
    /// #0228: after a rebinding, a response written while ngtcp2 probed the new path waited
    /// for the path validation to time out (about 3 s).
    @Test(arguments: [1, 4])
    func requestsSucceedAcrossNATRebinding(engines: Int) async throws {
        try await Self.withServer(engines: engines) { port, _ in
            var options = H3LoadOptions()
            options.port = port
            options.connections = 4
            options.threads = 1
            options.parallel = 2
            options.requests = 1_200
            options.rebindEvery = 10
            options.duration = 60
            options.grace = 20
            let result = try await Self.load(options)
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 1_200)
            #expect(result.client.rebinds >= 100)
            #expect(result.latencyPercentiles?.slow == 0, "\(String(describing: result.latencyPercentiles))")
        }
    }

    /// #0229: a second migration soon after the first found no unused connection ID of the
    /// client's (the old path's was still held), so its PATH_CHALLENGE went unanswered.
    @Test(arguments: [1, 4])
    func requestsSucceedAcrossActiveMigrations(engines: Int) async throws {
        try await Self.withServer(engines: engines) { port, _ in
            var options = H3LoadOptions()
            options.port = port
            options.connections = 2
            options.threads = 1
            options.requests = 1_000
            options.migrateEvery = 50
            options.duration = 60
            options.grace = 20
            let result = try await Self.load(options)
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 1_000)
            #expect(result.client.rebinds >= 10, "\(result.client)")
            #expect(result.latencyPercentiles?.slow == 0, "\(String(describing: result.latencyPercentiles))")
        }
    }

    /// #0234: after a NAT rebinding, every packet of the connection went out through shard 0's
    /// listener socket, which other engines' rebound connections shared. Darwin fails a
    /// non-blocking send on a socket another thread is sending on (EWOULDBLOCK), so packets were
    /// lost: a lost PATH_CHALLENGE or response stalled the connection about 1 s, two made the
    /// path validation fail, the server fell back to the client's closed old port, and the
    /// connection stopped answering until the idle timeout. Now the connection moves to a
    /// connected socket of its new path, on its own engine: the listener's socket carries only
    /// probes of other paths (a few per rebinding).
    @Test func reboundConnectionsMoveToASocketOfTheirNewPath() async throws {
        let body = (0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ $0 >> 9) }
        try await Self.withServer(engines: 4, body: body) { port, listener in
            var options = H3LoadOptions()
            options.port = port
            options.connections = 8
            options.threads = 2
            options.parallel = 2
            options.requests = 1_200
            options.rebindEvery = 5
            options.expectedBody = body
            options.duration = 60
            options.grace = 20
            let result = try await Self.load(options)
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 1_200)
            #expect(result.client.rebinds >= 100, "\(result.client)")
            #expect(result.latencyPercentiles?.slow == 0, "\(String(describing: result.latencyPercentiles))")
            #if !os(Linux)
            var moves = 0
            var listenerSends = 0
            for engine in listener.engines.withLock({ $0 }) {
                let (engineMoves, engineSends) = await withCheckedContinuation { continuation in
                    engine.perform { continuation.resume(returning: (engine.pathSocketMoves, engine.listenerSends)) }
                }
                moves += engineMoves
                listenerSends += engineSends
            }
            // Each rebinding moves its connection once; before #0234 none did, and the listener
            // socket sent every later packet of every rebound connection (about 30 per response).
            #expect(moves >= result.client.rebinds / 2, "moves \(moves), rebinds \(result.client.rebinds)")
            #expect(listenerSends <= 8 * result.client.rebinds, "listener sends \(listenerSends), rebinds \(result.client.rebinds)")
            #endif
        }
    }

    /// #0235: a connection accepted on a path the client cannot be reached on (here the
    /// client's NAT rebinds before the server's first answer arrives; in the #0231 soak, likely
    /// a first Initial taken as sent to another of the server's addresses) got the client's
    /// retransmitted Initials from the client's real path. ngtcp2 ignores packets from another
    /// path during the handshake, so the client heard nothing until the connection's idle
    /// timeout (curl: `000` after 30 s). Now a new connection on the new path replaces it: the
    /// handshake completes after one retransmission. With and without a ClientHello split over
    /// two Initial datagrams (the default groups include ML-KEM).
    @Test(arguments: [nil, "X25519"])
    func aHandshakeWhoseClientMovedBeforeTheFirstAnswerCompletesOnTheNewPath(groups: String?) async throws {
        try await Self.withServer(engines: 1) { port, listener in
            let relay = try RebindingRelay(serverPort: port)
            let thread = Thread { relay.run() }
            thread.start()
            defer { relay.stop() }
            var options = H3LoadOptions()
            options.port = relay.port
            options.connections = 1
            options.threads = 1
            options.newConnection = true
            options.tlsGroups = groups
            options.requests = 3
            options.duration = 30
            options.grace = 20
            let result = try await Self.load(options)
            #expect(relay.rebound, "the relay never moved the client")
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 3)
            // One retransmission (about 1 s), not the server's idle timeout.
            #expect((result.latencyPercentiles?.max ?? 99) < 4, "\(String(describing: result.latencyPercentiles))")
            #if !os(Linux)
            let engine = try #require(listener.engines.withLock { $0.first })
            let restarted = await withCheckedContinuation { continuation in
                engine.perform { continuation.resume(returning: engine.handshakesRestarted) }
            }
            #expect(restarted >= 1)
            #endif
        }
    }

    /// #0237: a client whose first flight was lost probes with an Initial that carries no CRYPTO
    /// data (OpenSSL's QUIC client, curl: PING and PADDING), and resends its ClientHello only
    /// once something sent after it is acknowledged. The server dropped such an Initial
    /// (ngtcp2's DROP_CONN for a first packet without CRYPTO data), every probe alike, so the
    /// client never connected (curl: `000` after its 30 s idle timeout). Now the server
    /// acknowledges it in an Initial of its own, to the client's source ID.
    @Test(arguments: [1, 4])
    func aClientProbeWithoutCryptoDataIsAcknowledged(engines: Int) async throws {
        try await Self.withServer(engines: engines) { port, _ in
            for attempt in 0..<3 {
                let dcid = (0..<8).map { _ in UInt8.random(in: 0 ... 255) }
                let scid = (0..<8).map { _ in UInt8.random(in: 0 ... 255) }
                let answer = try await Self.sendProbe(to: port, dcid: dcid, scid: scid)
                let reply = try #require(answer, "no answer to the probe (attempt \(attempt))")
                // A long-header Initial (QUIC v1) to the client's source ID.
                #expect(reply.count >= 7 && reply[0] & 0xf0 == 0xc0, "\(reply.prefix(8))")
                #expect(reply.count > 6 + scid.count && Int(reply[5]) == scid.count && Array(reply[6..<(6 + scid.count)]) == scid)
            }
        }
    }

    /// Sends a client probe Initial (PING only) from a new loopback socket and returns the first
    /// datagram answered within 2 s, or `nil`. On its own thread (blocking receive).
    static func sendProbe(to port: UInt16, dcid: [UInt8], scid: [UInt8]) async throws -> [UInt8]? {
        var packet = [UInt8](repeating: 0, count: 1_500)
        var d = ngtcp2_cid()
        var s = ngtcp2_cid()
        ngtcp2_cid_init(&d, dcid, dcid.count)
        ngtcp2_cid_init(&s, scid, scid.count)
        let count = photon_quic_write_client_probe_initial(&packet, packet.count, UInt32(NGTCP2_PROTO_VER_V1), &d, &s, 2)
        guard count > 0 else { throw TransportError(errno: EINVAL) }
        let datagram = Array(packet[0..<Int(count)])
        return try await withCheckedThrowingContinuation { continuation in
            Thread {
                #if os(Linux)
                let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
                #else
                let fd = socket(AF_INET, SOCK_DGRAM, 0)
                #endif
                guard fd >= 0 else { return continuation.resume(throwing: TransportError(errno: errno)) }
                defer { _ = close(fd) }
                var timeout = timeval(tv_sec: 2, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
                var server = sockaddr_in()
                #if !os(Linux)
                server.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                #endif
                server.sin_family = sa_family_t(AF_INET)
                server.sin_port = port.bigEndian
                server.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
                let sent = datagram.withUnsafeBytes { raw in
                    withUnsafePointer(to: &server) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, raw.baseAddress, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                guard sent == datagram.count else { return continuation.resume(throwing: TransportError(errno: errno)) }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                let n = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
                continuation.resume(returning: n > 0 ? Array(buffer[0..<n]) : nil)
            }.start()
        }
    }

    /// 5% of datagrams lost each way and 5% reordered: every response arrives whole.
    @Test(arguments: [false, true])
    func everyBodyArrivesWholeUnderLossAndReordering(newConnection: Bool) async throws {
        let body = (0..<40_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8) }
        try await Self.withServer(engines: 2, body: body) { port, _ in
            var options = H3LoadOptions()
            options.port = port
            options.connections = 4
            options.threads = 1
            options.parallel = newConnection ? 1 : 2
            options.newConnection = newConnection
            options.requests = 200
            options.dropPercent = 5
            options.reorderPercent = 5
            options.expectedBody = body
            options.duration = 90
            options.grace = 20
            let result = try await Self.load(options)
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 200)
            #expect(result.client.datagramsDropped > 0)
            #expect(result.client.datagramsReordered > 0)
        }
    }

    /// The parser flags a body that differs from the expected one.
    @Test func verificationFlagsADifferentBody() {
        let expected: [UInt8] = Array("Hello, World!\n".utf8)
        let frames: [UInt8] = [0x01, 0x03, 0x00, 0x00, 0xD9, 0x00, 0x0E] + Array("Hello, World?\n".utf8)
        expected.withUnsafeBufferPointer { expected in
            var parser = H3ResponseParser()
            parser.expected = expected
            frames.withUnsafeBufferPointer { parser.consume($0.baseAddress!, count: $0.count) }
            #expect(parser.status == 200)
            #expect(parser.mismatch)
            parser.reset()
            #expect(parser.expected != nil && !parser.mismatch)
            let good: [UInt8] = [0x01, 0x03, 0x00, 0x00, 0xD9, 0x00, 0x0E] + Array("Hello, World!\n".utf8)
            good.withUnsafeBufferPointer { parser.consume($0.baseAddress!, count: $0.count) }
            #expect(!parser.mismatch && parser.bodyBytes == 14)
        }
    }

    /// Runs the blocking client on its own thread, off the cooperative pool.
    static func load(_ options: H3LoadOptions) async throws -> H3LoadResult {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread {
                do { continuation.resume(returning: try H3LoadClient.run(options)) } catch {
                    continuation.resume(throwing: error)
                }
            }
            thread.start()
        }
    }

    struct BodyHandler: HTTPHandler {
        let response: HTTPResponse
        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse { response }
    }

    /// Photon's ngtcp2 listener with `engines` engines serving `body` (or "Hello, World!").
    static func withServer(engines: Int, body: [UInt8]? = nil, _ run: (UInt16, NGTCP2QUICListener) async throws -> Void) async throws {
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        let quic = QUICConfiguration(alpn: HTTP3.alpnTokens, idleTimeoutMilliseconds: 10_000, engineThreads: engines)
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic),
                                              identity: identity)
        let port = try await listener.start()
        let shutdown = ShutdownSignal()
        let http3 = HTTP3()
        var buffer = ByteBuffer()
        buffer.append(contentsOf: body ?? Array("Hello, World!\n".utf8))
        let serving = BodyHandler(response: HTTPResponse(status: .ok, body: .bytes(buffer)))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await withDiscardingTaskGroup { connections in
                    do {
                        for try await connection in listener.connections {
                            connections.addTask(executorPreference: connection.preferredTaskExecutor) {
                                await http3.run(connection, handler: serving,
                                                context: ConnectionContext(info: connection.info, shutdown: shutdown))
                            }
                        }
                    } catch {}
                }
            }
            do {
                try await run(port, listener)
            } catch {
                shutdown.trigger()
                await listener.close()
                throw error
            }
            shutdown.trigger()
            await listener.close()
            try await group.waitForAll()
        }
    }
}
/// A loopback UDP relay between a client and the server (#0235) that moves the client to a new
/// port as the server sees it, as a NAT that rebinds: the server's first datagram, and every later
/// one to the client's first port, is lost, and the client's datagrams from then on reach the
/// server from a second port, whose answers are relayed. 127.0.0.1 only (AGENTS.md).
final class RebindingRelay: @unchecked Sendable {
    // @unchecked: the sockets are immutable; `state` is behind a Mutex.
    let port: UInt16
    private let front: Int32
    private let first: Int32
    private let second: Int32
    private let serverPort: UInt16
    private let state = Mutex((stopped: false, rebound: false))

    init(serverPort: UInt16) throws {
        self.serverPort = serverPort
        let front = try Self.bindLoopback()
        self.front = front
        first = try Self.bindLoopback()
        second = try Self.bindLoopback()
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(front, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit {
        for fd in [front, first, second] { _ = close(fd) }
    }

    var rebound: Bool { state.withLock { $0.rebound } }
    func stop() { state.withLock { $0.stopped = true } }

    /// Relays until ``stop()`` (polls every 20 ms). On its own thread.
    func run() {
        var client = sockaddr_in()
        var haveClient = false
        var server = Self.loopback(port: serverPort)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var fds = [front, first, second].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var hasRebound = false
        while !state.withLock({ $0.stopped }) {
            guard poll(&fds, 3, 20) > 0 else { continue }
            if fds[0].revents & Int16(POLLIN) != 0 {
                var from = sockaddr_in()
                var length = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = buffer.withUnsafeMutableBytes { raw in
                    withUnsafeMutablePointer(to: &from) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(front, raw.baseAddress, raw.count, 0, $0, &length) }
                    }
                }
                if n > 0 {
                    client = from
                    haveClient = true
                    let out = hasRebound ? second : first
                    _ = buffer.withUnsafeBytes { raw in
                        withUnsafePointer(to: &server) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(out, raw.baseAddress, n, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
            for index in 1...2 where fds[index].revents & Int16(POLLIN) != 0 {
                let n = buffer.withUnsafeMutableBytes { recv(fds[index].fd, $0.baseAddress, $0.count, 0) }
                guard n > 0 else { continue }
                if index == 1 {
                    // Lost: the client's first port no longer reaches it.
                    if !hasRebound {
                        hasRebound = true
                        state.withLock { $0.rebound = true }
                    }
                } else if haveClient {
                    _ = buffer.withUnsafeBytes { raw in
                        withUnsafePointer(to: &client) {
                            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                sendto(front, raw.baseAddress, n, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                            }
                        }
                    }
                }
            }
            for index in fds.indices { fds[index].revents = 0 }
        }
    }

    private static func loopback(port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        #if !os(Linux)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        return address
    }

    private static func bindLoopback() throws -> Int32 {
        #if os(Linux)
        let fd = socket(AF_INET, Int32(SOCK_DGRAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        #endif
        guard fd >= 0 else { throw TransportError(errno: errno) }
        var address = loopback(port: 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else {
            let code = errno
            _ = close(fd)
            throw TransportError(errno: code)
        }
        return fd
    }
}
#endif
