// #0227: h3load's NAT rebinding, active migration and loss modes against Photon's ngtcp2
// engines, on Linux (HTTP3 with OpenSSL) and on macOS with the NGTCP2 trait.
#if HTTP3 && canImport(CNGTCP2) && ((os(Linux) && OpenSSL) || NGTCP2)
@testable import SWSBench
import Foundation
import HTTP3
import HTTPCore
import HTTPTestSupport
@testable import NetworkTransport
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
#endif
