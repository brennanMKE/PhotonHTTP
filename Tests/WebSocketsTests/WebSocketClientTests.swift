import Foundation
import HTTP1
import HTTPClient
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Synchronization
import Testing
@testable import WebSockets

/// The WebSocket client (#0180) against Photon's own server over TCP, a Unix socket and
/// (Apple platforms) TLS: echo, close handshakes both ways, ping/pong both ways,
/// subprotocols, refused and invalid handshakes. Loopback and `$TMPDIR` only.
@Suite struct WebSocketClientTests {
    final class Record: Sendable {
        let uids = Mutex<[UInt32?]>([])
        let serverPings = Mutex<[Bool]>([])
        let closeCodes = Mutex<[WebSocketCloseCode?]>([])
    }

    struct Endpoints: Sendable {
        var tcp: HTTPClientEndpoint
        var unix: HTTPClientEndpoint
        var tls: HTTPClientEndpoint?
        var all: [HTTPClientEndpoint] { [tcp, unix] + (tls.map { [$0] } ?? []) }
    }

    static func folder() throws -> String {
        var template = Array((NSTemporaryDirectory() + "pwc.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw TransportError.failed(code: errno) }
        let path = String(cString: made)
        chmod(path, 0o700)
        return path
    }

    static func withServer(_ record: Record, _ body: @Sendable (Endpoints) async throws -> Void) async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let socketPath = folder + "/w.sock"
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
        let server = Server(configuration: ServerConfiguration(drainTimeout: .milliseconds(200)),
                            listeners: listeners, protocols: [HTTP1()]) {
            WebSocketUpgrade(path: "/echo", subprotocol: { request in
                request.offeredSubprotocols.contains("chat") ? "chat" : nil
            }) { socket, request in
                record.uids.withLock { $0.append(request.connection.peerCredentials?.uid) }
                for await message in socket.messages {
                    if case .text(let text) = message, text == "ping me" {
                        let answered = (try? await socket.ping(ByteBuffer(bytes: [1, 2, 3]), timeout: .seconds(5))) != nil
                        record.serverPings.withLock { $0.append(answered) }
                        try await socket.send(text: "pinged")
                        continue
                    }
                    if case .text(let text) = message, text == "close me" {
                        try await socket.close(code: WebSocketCloseCode(rawValue: 4000), reason: "bye")
                        continue
                    }
                    try await socket.send(message)
                }
                record.closeCodes.withLock { $0.append(socket.closeCode) }
            }
            NotFoundHandler()
        }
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

    static func payload(_ count: Int) -> ByteBuffer {
        ByteBuffer(bytes: (0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
    }

    @Test(.timeLimit(.minutes(1)))
    func echoAndClientInitiatedCloseOnEveryTransport() async throws {
        let record = Record()
        try await Self.withServer(record) { endpoints in
            for endpoint in endpoints.all {
                let (messages, code) = try await WebSocket.connect(to: endpoint, path: "/echo") { socket in
                    #expect(socket.subprotocol == nil)
                    try await socket.send(text: "héllo")
                    try await socket.send(binary: Self.payload(100_000))
                    try await socket.send(binary: ByteBuffer())
                    var received: [WebSocketMessage] = []
                    for await message in socket.messages {
                        received.append(message)
                        if received.count == 3 { break }
                    }
                    try await socket.close(code: .normalClosure, reason: "done")
                    for await _ in socket.messages {}
                    return (received, socket.closeCode)
                }
                #expect(messages == [.text("héllo"), .binary(Self.payload(100_000)), .binary(ByteBuffer())], "\(endpoint)")
                #expect(code == .normalClosure, "the server echoed our Close (\(endpoint))")
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while record.closeCodes.withLock({ $0.count }) < endpoints.all.count, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(record.closeCodes.withLock { $0 }.allSatisfy { $0 == .normalClosure })
        // The Unix connection carried our uid to the server's handler; TCP and TLS none.
        #expect(record.uids.withLock { $0 }.compactMap { $0 } == [getuid()])
    }

    @Test(.timeLimit(.minutes(1)))
    func serverInitiatedCloseAndPingsBothWays() async throws {
        let record = Record()
        try await Self.withServer(record) { endpoints in
            for endpoint in [endpoints.unix, endpoints.tcp] {
                let (code, reason, replies) = try await WebSocket.connect(to: endpoint, path: "/echo") { socket in
                    // Our ping, answered by the server.
                    try await socket.ping(ByteBuffer(bytes: [9]), timeout: .seconds(5))
                    // The server's ping, answered by us while we wait for its reply.
                    try await socket.send(text: "ping me")
                    var replies: [WebSocketMessage] = []
                    for await message in socket.messages {
                        replies.append(message)
                        break
                    }
                    try await socket.send(text: "close me")
                    for await message in socket.messages { replies.append(message) }
                    return (socket.closeCode, socket.closeReason, replies)
                }
                #expect(replies == [.text("pinged")], "\(endpoint)")
                #expect(code == WebSocketCloseCode(rawValue: 4000), "\(endpoint)")
                #expect(reason == "bye")
            }
        }
        #expect(record.serverPings.withLock { $0 } == [true, true])
    }

    @Test(.timeLimit(.minutes(1)))
    func subprotocolsAndHeaders() async throws {
        try await Self.withServer(Record()) { endpoints in
            var headers = HTTPFields()
            headers.append(.origin, "http://localhost")
            let chosen = try await WebSocket.connect(to: endpoints.unix, path: "/echo", headers: headers,
                                                     subprotocols: ["v2.example", "chat"]) { socket in
                socket.subprotocol
            }
            #expect(chosen == "chat")
            let none = try await WebSocket.connect(to: endpoints.unix, path: "/echo", subprotocols: ["other"]) { socket in
                socket.subprotocol
            }
            #expect(none == nil)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func refusedUpgradeAndHandlerErrors() async throws {
        struct Boom: Error, Equatable {}
        try await Self.withServer(Record()) { endpoints in
            await #expect(throws: HTTPClientError.upgradeRefused(status: .notFound)) {
                try await WebSocket.connect(to: endpoints.tcp, path: "/nope") { _ in 0 }
            }
            await #expect(throws: Boom()) {
                try await WebSocket.connect(to: endpoints.unix, path: "/echo") { _ -> Int in throw Boom() }
            }
        }
    }

    @Test func handshakeValidation() throws {
        let key = "dGhlIHNhbXBsZSBub25jZQ=="
        func head(_ fields: [(String, String)]) -> HTTPResponseHead {
            var headers = HTTPFields()
            for (name, value) in fields { headers.append(name: name, value: value) }
            return HTTPResponseHead(status: .switchingProtocols, headers: headers, framing: .none, closeAfter: false)
        }
        let good: [(String, String)] = [("Upgrade", "websocket"), ("Connection", "Upgrade"),
                                        ("Sec-WebSocket-Accept", "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")]
        #expect(try WebSocket.validate(head(good), key: key, offered: []) == nil)
        #expect(try WebSocket.validate(head(good + [("Sec-WebSocket-Protocol", "chat")]), key: key, offered: ["chat"]) == "chat")
        #expect(throws: WebSocketClientError.self) {
            try WebSocket.validate(head(good + [("Sec-WebSocket-Protocol", "chat")]), key: key, offered: [])
        }
        #expect(throws: WebSocketClientError.self) {
            try WebSocket.validate(head([("Upgrade", "websocket"), ("Connection", "Upgrade"),
                                         ("Sec-WebSocket-Accept", "wrong=")]), key: key, offered: [])
        }
        #expect(throws: WebSocketClientError.self) {
            try WebSocket.validate(head(good + [("Sec-WebSocket-Extensions", "permessage-deflate")]), key: key, offered: [])
        }
        #expect(throws: WebSocketClientError.self) {
            try WebSocket.validate(head(Array(good.dropFirst())), key: key, offered: [])
        }
        let made = WebSocketHandshake.makeKey()
        #expect(made.utf8.count == 24 && made != WebSocketHandshake.makeKey())
    }
}
