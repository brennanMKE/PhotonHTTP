#if canImport(Network) && NGTCP2 // macOS builds with the NGTCP2 trait (#0186)
import Foundation
import HTTP3
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Synchronization
import Testing

/// HTTP/3 over the ngtcp2 listener on macOS (#0186), with a Network.framework client: the
/// connection's tasks run on its engine thread, as `Server.acceptMultiplexed` runs them
/// (`preferredTaskExecutor`, #0191), and several requests on one connection all complete.
/// Loopback, port 0, time limits (AGENTS.md).
@Suite(.timeLimit(.minutes(1)))
struct H3NGTCP2Tests {
    @Test func requestsRunOnTheEngine() async throws {
        let handler = ClosureHandler { request in
            let worker = WorkerThread.current.map { "\($0)" } ?? "none"
            return HTTPResponse(status: .ok, body: .bytes(ByteBuffer(bytes: Array("worker=\(worker)".utf8))))
        }
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        let quic = QUICConfiguration(alpn: HTTP3.alpnTokens, idleTimeoutMilliseconds: 10_000)
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic),
                                              identity: identity)
        let port = try await listener.start()
        let shutdown = ShutdownSignal()
        let http3 = HTTP3()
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
            let client = try await QUICConnection.connect(
                host: "127.0.0.1", port: port,
                configuration: .init(quic: quic, peerVerification: .pinnedCertificate(material.certificateDER),
                                     connectTimeout: .seconds(10)))
            var workers: Set<String> = []
            try await withThrowingTaskGroup(of: String.self) { requests in
                for index in 0..<8 {
                    requests.addTask {
                        let stream = try await client.openBidirectionalStream()
                        try await stream.send(ByteBuffer(bytes: H3Wire.headers(H3Wire.request(path: "/\(index)"))),
                                              endOfStream: true)
                        var buffer = ByteBuffer()
                        while try await stream.receive(into: &buffer, maxLength: 64 * 1024) > 0 {}
                        return buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
                    }
                }
                for try await body in requests {
                    let marker = try #require(body.range(of: "worker="))
                    workers.insert(String(body[marker.upperBound...]))
                }
            }
            // One engine thread served every request, as a worker thread (above the socket loops').
            #expect(workers.count == 1)
            if let worker = workers.first, let index = Int(worker) {
                #expect(index >= 0 && index < WorkerThread.capacity)
            }
            await client.close(applicationError: HTTP3Error.noError.rawValue)
            shutdown.trigger()
            await listener.close()
            try await group.waitForAll()
        }
    }

    /// One request on a new connection; the response body.
    static func ask(port: UInt16, quic: QUICConfiguration, certificate: [UInt8]) async throws -> String {
        let client = try await QUICConnection.connect(
            host: "127.0.0.1", port: port,
            configuration: .init(quic: quic, peerVerification: .pinnedCertificate(certificate),
                                 connectTimeout: .seconds(10)))
        let stream = try await client.openBidirectionalStream()
        try await stream.send(ByteBuffer(bytes: H3Wire.headers(H3Wire.request(path: "/"))), endOfStream: true)
        var buffer = ByteBuffer()
        while try await stream.receive(into: &buffer, maxLength: 64 * 1024) > 0 {}
        await client.close(applicationError: HTTP3Error.noError.rawValue)
        let body = buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
        guard let marker = body.range(of: "worker=") else { return "no answer" }
        return String(body[marker.lowerBound...])
    }

    /// #0209: a `Server` takes the listener's connections through its per-engine acceptors
    /// (not the listener-wide queue), each served on its engine; a graceful restart hands the
    /// listener to the next generation by detaching the acceptors, and connections after it are
    /// served the same way.
    @Test func serverAcceptsOnTheEngineAcrossARestart() async throws {
        let handler = ClosureHandler { _ in
            let worker = WorkerThread.current.map { "\($0)" } ?? "none"
            return HTTPResponse(status: .ok, body: .bytes(ByteBuffer(bytes: Array("worker=\(worker)".utf8))))
        }
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        // Four engines sharing the port through connected sockets (#0214).
        let quic = QUICConfiguration(alpn: HTTP3.alpnTokens, idleTimeoutMilliseconds: 10_000, engineThreads: 4)
        let listener = try NGTCP2QUICListener(configuration: .init(host: "127.0.0.1", port: 0, quic: quic),
                                              identity: identity)
        let port = try await listener.start()
        let entry = ServerListener.multiplexed(listener, protocol: HTTP3())
            .restartable(address: TransportAddress(host: "127.0.0.1", port: port), identity: "h3")
        let server = Server(configuration: ServerConfiguration(drainTimeout: .seconds(2)), listeners: [entry],
                            protocols: [], handler: handler)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            _ = try await server.waitUntilRunning()
            var workers: Set<String> = []
            for _ in 0..<4 {
                workers.insert(try await Self.ask(port: port, quic: quic, certificate: material.certificateDER))
            }
            let addresses = try await server.restart(listeners: [entry], grace: .milliseconds(100))
            #expect(addresses.first?.port == port)
            for _ in 0..<4 {
                workers.insert(try await Self.ask(port: port, quic: quic, certificate: material.certificateDER))
            }
            // Engines served everything, each on its own worker thread.
            #expect((1...4).contains(workers.count), "\(workers)")
            #expect(workers.allSatisfy { $0.hasPrefix("worker=") && $0 != "worker=none" }, "\(workers)")
            #expect(server.acceptedConnectionCount >= 4)
            // The acceptors took them: the listener-wide queue was never read.
            #expect(!listener.connectionsWereRead)
            await server.shutdown()
            try await group.waitForAll()
        }
    }
}
#endif
