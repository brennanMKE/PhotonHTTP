@testable import SWSBench
import Testing

/// The `h3load` client's wire helpers (#0218): request encoding, `:status` decoding and
/// response framing.
@Suite struct H3LoadWireTests {
    @Test func statusFromAnIndexedStaticField() {
        #expect(status([0x00, 0x00, 0xD9]) == 200)          // static 25
        #expect(status([0x00, 0x00, 0xDB]) == 404)          // static 27
        #expect(status([0x00, 0x00, 0xFF, 0x08]) == 500)    // static 63 + 8 = 71
    }

    @Test func statusFromALiteralWithAStaticName() {
        // :status (static 24 = 15 + 9), value "404" as ASCII.
        #expect(status([0x00, 0x00, 0x5F, 0x09, 0x03, 0x34, 0x30, 0x34]) == 404)
        // The same value Huffman-coded: '4' 011010, '0' 00000, '4' 011010, then ones.
        #expect(status([0x00, 0x00, 0x5F, 0x09, 0x83, 0x68, 0x0D, 0x7F]) == 404)
    }

    @Test func statusIsZeroForADynamicTableReference() {
        #expect(status([0x01, 0x00, 0x80]) == 0)
        #expect(status([0x00, 0x00, 0x80]) == 0)
    }

    @Test func parserFramesHeadersDataAndUnknownFramesByteByByte() {
        let bytes: [UInt8] = [0x01, 0x03, 0x00, 0x00, 0xD9,           // HEADERS :status 200
                              0x21, 0x01, 0xAA,                       // a reserved frame type
                              0x00, 0x05] + Array("hello".utf8)        // DATA
            + [0x00, 0x40, 0x02, 0x61, 0x62]                          // DATA, 2-byte length
        var parser = H3ResponseParser()
        for byte in bytes { withUnsafePointer(to: byte) { parser.consume($0, count: 1) } }
        #expect(parser.status == 200)
        #expect(parser.bodyBytes == 7)
        var whole = H3ResponseParser()
        bytes.withUnsafeBufferPointer { whole.consume($0.baseAddress!, count: $0.count) }
        #expect(whole.status == 200)
        #expect(whole.bodyBytes == 7)
    }

    @Test func requestIsAHeadersFrameWithStaticReferences() {
        let frame = H3LoadWire.request(authority: "127.0.0.1:443", path: "/hello.txt")
        #expect(frame[0] == 0x01)
        #expect(Int(frame[1]) == frame.count - 2)
        #expect(Array(frame[2..<6]) == [0x00, 0x00, 0xD1, 0xD7])        // GET, https
        #expect(frame[6] == 0x50 && Int(frame[7]) == "127.0.0.1:443".utf8.count)
        #expect(H3LoadWire.request(authority: "a", path: "/").contains(0xC1))
    }

    private func status(_ bytes: [UInt8]) -> Int {
        bytes.withUnsafeBufferPointer { H3LoadWire.status(fromFieldSection: $0) }
    }
}

#if NGTCP2 && canImport(CNGTCP2)
import Foundation
import HTTP3
import HTTPCore
import HTTPTestSupport
import NetworkTransport

/// `h3load` against Photon's own ngtcp2 HTTP/3 listener, in process: a few hundred requests
/// reusing connections (with parallel streams) and one connection per request, with no errors.
/// Loopback, port 0, time limits (AGENTS.md).
@Suite(.timeLimit(.minutes(1)))
struct H3LoadClientTests {
    @Test(arguments: [false, true]) func runsAgainstPhotonWithoutErrors(newConnection: Bool) async throws {
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        let quic = QUICConfiguration(alpn: HTTP3.alpnTokens, idleTimeoutMilliseconds: 10_000)
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic),
                                              identity: identity)
        let port = try await listener.start()
        let shutdown = ShutdownSignal()
        let http3 = HTTP3()
        let handler = HelloHandler()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await withDiscardingTaskGroup { connections in
                    do {
                        for try await connection in listener.connections {
                            connections.addTask(executorPreference: connection.preferredTaskExecutor) {
                                await http3.run(connection, handler: handler,
                                                context: ConnectionContext(info: connection.info, shutdown: shutdown))
                            }
                        }
                    } catch {}
                }
            }
            var options = H3LoadOptions()
            options.port = port
            options.connections = 4
            options.threads = 2
            options.parallel = newConnection ? 1 : 3
            options.newConnection = newConnection
            options.requests = 300
            options.duration = 30
            options.grace = 10
            let result = try await Self.load(options)
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 300)
            #expect(result.statusCodeDistribution == ["200": 300])
            #expect(result.summary.sizePerRequest == 14)
            #expect(result.client.inFlightAtEnd == 0)
            if newConnection {
                #expect(result.client.connectionsOpened == 300)
                #expect(result.client.handshakes == 300)
            } else {
                #expect(result.client.connectionsOpened == 4)
            }
            #expect(result.client.cpuUserSeconds + result.client.cpuSystemSeconds > 0)
            shutdown.trigger()
            await listener.close()
            try await group.waitForAll()
        }
    }

    /// #0219: on macOS, about 1% of new connections waited out the client's Initial
    /// retransmission (1 s): closing a path's connected socket dropped other new clients'
    /// datagrams, and a ClientHello's two Initials could arrive out of order. Many short
    /// connections, each from a new client port (ports the kernel hands out again soon), must
    /// all finish well under that.
    @Test(.timeLimit(.minutes(2)), arguments: [1, 4])
    func newConnectionsNeverWaitForARetransmission(engines: Int) async throws {
        try await Self.withServer(engines: engines) { port in
            var options = H3LoadOptions()
            options.port = port
            options.connections = 32
            options.threads = 2
            options.newConnection = true
            options.requests = 2_000
            options.duration = 60
            options.grace = 20
            let result = try await Self.load(options)
            #expect(result.errorDistribution.isEmpty, "\(result.errorDistribution)")
            #expect(result.client.requests == 2_000)
            #expect(result.latencyPercentiles?.slow == 0, "\(String(describing: result.latencyPercentiles))")
            #expect((result.latencyPercentiles?.max ?? 1) < 0.9)
        }
    }

    /// Photon's ngtcp2 listener with `engines` engines serving "Hello, World!" while `body` runs.
    static func withServer(engines: Int, _ body: (UInt16) async throws -> Void) async throws {
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        let quic = QUICConfiguration(alpn: HTTP3.alpnTokens, idleTimeoutMilliseconds: 10_000, engineThreads: engines)
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic),
                                              identity: identity)
        let port = try await listener.start()
        let shutdown = ShutdownSignal()
        let http3 = HTTP3()
        let handler = HelloHandler()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                await withDiscardingTaskGroup { connections in
                    do {
                        for try await connection in listener.connections {
                            connections.addTask(executorPreference: connection.preferredTaskExecutor) {
                                await http3.run(connection, handler: handler,
                                                context: ConnectionContext(info: connection.info, shutdown: shutdown))
                            }
                        }
                    } catch {}
                }
            }
            do {
                try await body(port)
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

    @Test func refusesANonLoopbackAddress() {
        #expect(H3LoadClient.loopbackAddress("192.168.1.1", port: 443) == nil)
        #expect(H3LoadClient.loopbackAddress("localhost", port: 443) == nil)
        #expect(H3LoadClient.loopbackAddress("127.0.0.1", port: 443) != nil)
        #expect(H3LoadClient.loopbackAddress("::1", port: 443) != nil)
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
}
#endif
