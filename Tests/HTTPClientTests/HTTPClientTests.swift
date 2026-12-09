import Foundation
import HTTP1
import HTTPClient
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Router
import Testing

/// The HTTP/1.1 client (#0179) against Photon's own server over cleartext TCP, a Unix socket
/// and (Apple platforms) TLS with a pinned test certificate. Loopback and `$TMPDIR` only.
@Suite struct HTTPClientTests {
    static func text(_ buffer: ByteBuffer) -> String {
        buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
    }

    static func bytes(_ text: String) -> ByteBuffer {
        ByteBuffer(bytes: Array(text.utf8))
    }

    static func folder() throws -> String {
        var template = Array((NSTemporaryDirectory() + "phc.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw TransportError.failed(code: errno) }
        let path = String(cString: made)
        chmod(path, 0o700)
        return path
    }

    static func router() throws -> Router {
        try Router {
            GET("/hello") { _, _ in HTTPResponse(body: .bytes(HTTPClientTests.bytes("hello"))) }
            POST("/echo") { request, _ in
                let body = try await request.body.collect(upTo: 1 << 24)
                var headers = HTTPFields()
                if let type = request.headers.firstValueString(for: .contentType) {
                    headers.append(.contentType, string: type)
                }
                return HTTPResponse(headers: headers, body: .bytes(body))
            }
            GET("/chunked") { _, _ in
                HTTPResponse(body: .stream(length: nil) { writer in
                    for piece in ["one,", "two,", "three"] { try await writer.write(HTTPClientTests.bytes(piece)) }
                })
            }
            GET("/large") { _, _ in
                HTTPResponse(body: .bytes(ByteBuffer(bytes: (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })))
            }
            GET("/empty") { _, _ in HTTPResponse(status: .noContent) }
            GET("/slow") { _, _ in
                try await Task.sleep(for: .seconds(5))
                return HTTPResponse(body: .bytes(HTTPClientTests.bytes("late")))
            }
            GET("/whoami") { _, context in
                let uid = context.connection.peerCredentials.map { String($0.uid) } ?? "none"
                return HTTPResponse(body: .bytes(HTTPClientTests.bytes(uid)))
            }
        }
    }

    /// The endpoints of a running server: TCP, Unix, and TLS where available.
    struct Endpoints: Sendable {
        var tcp: HTTPClientEndpoint
        var unix: HTTPClientEndpoint
        var tls: HTTPClientEndpoint?
        var all: [HTTPClientEndpoint] { [tcp, unix] + (tls.map { [$0] } ?? []) }
    }

    static func withServer(_ body: @Sendable (Endpoints) async throws -> Void) async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let socketPath = folder + "/c.sock"
        var listeners: [ServerListener] = [
            .byteStream(try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0)), name: "tcp"),
            .byteStream(try UnixSocketListener(path: socketPath), name: "unix"),
        ]
        #if canImport(Network)
        let material = try TestIdentity.load()
        let identity = try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
        listeners.append(.byteStream(name: "tls") { bind in
            try TCPListener(configuration: .init(host: "127.0.0.1", port: 0, tcp: TCPConfiguration(allowLocalEndpointReuse: false)),
                            tls: TLSConfiguration(identity: identity, alpn: bind.alpnTokens))
        })
        #endif
        let router = try router()
        let server = Server(configuration: ServerConfiguration(drainTimeout: .milliseconds(200)),
                            listeners: listeners, protocols: [HTTP1()], handler: router)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { server.requestShutdown() }
            let addresses = try await server.waitUntilRunning()
            var endpoints = Endpoints(tcp: .tcp(host: "127.0.0.1", port: addresses[0].port), unix: .unix(path: socketPath))
            #if canImport(Network)
            endpoints.tls = .tls(host: "127.0.0.1", port: addresses[2].port,
                                 configuration: TLSClientConfiguration(pinnedCertificate: material.certificateDER))
            #endif
            try await body(endpoints)
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func sequentialRequestsReuseOneConnectionOnEveryTransport() async throws {
        try await Self.withServer { endpoints in
            for endpoint in endpoints.all {
                let client = HTTPClient(endpoint: endpoint)
                for _ in 0..<3 {
                    let response = try await client.send(HTTPClientRequest(path: "/hello"))
                    #expect(response.status.code == 200, "\(endpoint)")
                    #expect(Self.text(response.body) == "hello", "\(endpoint)")
                }
                #expect(client.connectionsOpened == 1, "\(endpoint)")
                #expect(client.idleConnectionCount == 1, "\(endpoint)")
                await client.close()
                #expect(client.idleConnectionCount == 0)
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func bodiesBothWaysOnEveryTransport() async throws {
        try await Self.withServer { endpoints in
            for endpoint in endpoints.all {
                let client = HTTPClient(endpoint: endpoint)
                var headers = HTTPFields()
                headers.append(.contentType, "application/json")
                let posted = try await client.send(HTTPClientRequest(method: .post, path: "/echo", headers: headers,
                                                                     body: .bytes(Self.bytes("{\"a\":1}"))))
                #expect(Self.text(posted.body) == "{\"a\":1}", "\(endpoint)")
                #expect(posted.headers.firstValueString(for: .contentType) == "application/json")

                // A streamed request body, chunked (no length) and with a length.
                let pieces = ["alpha ", "beta ", String(repeating: "g", count: 70_000)]
                for length in [nil, pieces.reduce(0) { $0 + $1.utf8.count }] as [Int?] {
                    let streamed = try await client.send(HTTPClientRequest(method: .post, path: "/echo", body: .stream(length: length) { writer in
                        for piece in pieces { try await writer.write(Self.bytes(piece)) }
                    }))
                    #expect(Self.text(streamed.body) == pieces.joined(), "\(endpoint) length \(String(describing: length))")
                }

                // A chunked response, streamed chunk by chunk.
                let chunks = try await client.stream(HTTPClientRequest(path: "/chunked")) { head, body in
                    #expect(head.framing == .chunked)
                    var chunks: [String] = []
                    for try await chunk in body { chunks.append(Self.text(chunk)) }
                    return chunks
                }
                #expect(chunks.joined() == "one,two,three", "\(endpoint)")

                let large = try await client.send(HTTPClientRequest(path: "/large"))
                #expect(large.body == ByteBuffer(bytes: (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 7) }))

                let empty = try await client.send(HTTPClientRequest(path: "/empty"))
                #expect(empty.status.code == 204)
                #expect(empty.body.readableBytes == 0)

                let missing = try await client.send(HTTPClientRequest(path: "/nope"))
                #expect(missing.status.code == 404)
                // Everything above went over one kept-alive connection.
                #expect(client.connectionsOpened == 1, "\(endpoint)")
                await client.close()
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func unixConnectionsCarryPeerCredentials() async throws {
        try await Self.withServer { endpoints in
            let connection = try await HTTPClientConnection.connect(to: endpoints.unix)
            #expect(connection.info.peerCredentials?.uid == getuid(), "the server runs as us")
            let response = try await connection.send(HTTPClientRequest(path: "/whoami"))
            #expect(Self.text(response.body) == String(getuid()), "the server sees our uid")
            await connection.close()

            let tcp = try await HTTPClientConnection.connect(to: endpoints.tcp)
            #expect(tcp.info.peerCredentials == nil)
            do { let r = try await tcp.send(HTTPClientRequest(path: "/whoami")); #expect(Self.text(r.body) == "none") }
            await tcp.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func connectionCloseIsHonoured() async throws {
        try await Self.withServer { endpoints in
            let client = HTTPClient(endpoint: endpoints.unix)
            var headers = HTTPFields()
            headers.append(.connection, "close")
            for _ in 0..<2 {
                let response = try await client.send(HTTPClientRequest(path: "/hello", headers: headers))
                #expect(Self.text(response.body) == "hello")
            }
            #expect(client.connectionsOpened == 2)
            #expect(client.idleConnectionCount == 0)

            let connection = try await HTTPClientConnection.connect(to: endpoints.unix)
            _ = try await connection.send(HTTPClientRequest(path: "/hello", headers: headers))
            #expect(!connection.isReusable)
            await #expect(throws: HTTPClientError.connectionNotReusable) {
                try await connection.send(HTTPClientRequest(path: "/hello"))
            }
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func timeouts() async throws {
        try await Self.withServer { endpoints in
            let client = HTTPClient(endpoint: endpoints.unix,
                                    configuration: HTTPClientConfiguration(responseTimeout: .milliseconds(200)))
            let start = ContinuousClock.now
            await #expect(throws: HTTPClientError.responseTimeout) {
                try await client.send(HTTPClientRequest(path: "/slow"))
            }
            #expect(ContinuousClock.now - start < .seconds(3))
            // The client goes on with a new connection.
            do { let r = try await client.send(HTTPClientRequest(path: "/hello")); #expect(Self.text(r.body) == "hello") }
            #expect(client.connectionsOpened == 2)
            await client.close()

            // A body larger than the configured limit.
            let small = HTTPClient(endpoint: endpoints.tcp, configuration: HTTPClientConfiguration(maxResponseBodySize: 1000))
            await #expect(throws: HTTPClientError.responseTooLarge) {
                try await small.send(HTTPClientRequest(path: "/large"))
            }
            await small.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func unreadBodyClosesTheConnection() async throws {
        try await Self.withServer { endpoints in
            let client = HTTPClient(endpoint: endpoints.tcp)
            let status = try await client.stream(HTTPClientRequest(path: "/large")) { head, _ in head.status.code }
            #expect(status == 200)
            #expect(client.idleConnectionCount == 0)
            let again = try await client.send(HTTPClientRequest(path: "/hello"))
            #expect(Self.text(again.body) == "hello")
            #expect(client.connectionsOpened == 2)
            await client.close()
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func connectFailuresThrow() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        await #expect(throws: (any Error).self) {
            try await HTTPClientConnection.connect(to: .unix(path: folder + "/missing.sock"))
        }
    }

    /// A server that closes a kept-alive connection while it is idle: the next request notices
    /// and goes out on a new connection.
    @Test(.timeLimit(.minutes(1)))
    func idleConnectionClosedByTheServerIsReplaced() async throws {
        let listener = try BSDSocketListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for try await connection in listener.connections {
                    var buffer = ByteBuffer()
                    while try await connection.receive(into: &buffer, maxLength: 4096) > 0 {
                        if Self.text(buffer).contains("\r\n\r\n") { break }
                    }
                    try await connection.send(Self.bytes("HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nok"), endOfStream: false)
                    await connection.close(.normal)   // keep-alive promised, then closed while idle
                }
            }
            let client = HTTPClient(endpoint: .tcp(host: "127.0.0.1", port: port))
            do { let r = try await client.send(HTTPClientRequest(path: "/")); #expect(Self.text(r.body) == "ok") }
            try await Task.sleep(for: .milliseconds(100))
            do { let r = try await client.send(HTTPClientRequest(path: "/")); #expect(Self.text(r.body) == "ok") }
            #expect(client.connectionsOpened == 2)
            await client.close()
            await listener.close()
            group.cancelAll()
        }
    }

    @Test func responseHeadParser() throws {
        let parser = HTTPResponseHeadParser()
        let bytes = Array("HTTP/1.1 200 OK\r\ncontent-length: 5\r\nx-a: b\r\n\r\nhello".utf8)
        let (head, used) = try #require(try parser.parseHead(bytes))
        #expect(head.status.code == 200)
        #expect(head.framing == .length(5))
        #expect(!head.closeAfter)
        #expect(used == bytes.count - 5)
        #expect(try parser.parseHead(Array("HTTP/1.1 200 OK\r\n".utf8)) == nil)
        #expect(throws: HTTPClientError.malformedResponse("bad status line")) {
            try parser.parseHead(Array("HTTX/1.1 200 OK\r\n\r\n".utf8))
        }
        let head10 = try #require(try parser.parseHead(Array("HTTP/1.0 200 OK\r\n\r\n".utf8)))
        #expect(head10.0.framing == .close && head10.0.closeAfter)
    }
}
