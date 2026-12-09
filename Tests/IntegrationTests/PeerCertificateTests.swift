#if canImport(Network) // Network.framework, Security.framework or URLSession WebSockets: Apple platforms only (#0154)
import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import HTTPTestSupport
import NetworkTransport
import Router
import Synchronization
import Testing
import WebSockets

/// The mTLS client certificate reaches handlers (#0177): `RequestContext.connection` in Router
/// routes, `WebSocketRequest.connection` and `WebSocket.connectionInfo` in WebSocket handlers.
/// Loopback, port 0; every identity is the gitignored test material imported in memory only,
/// and the client pins the server certificate in-process (AGENTS.md).
@Suite struct PeerCertificateTests {
    static func identity(_ name: String? = nil) throws -> TLSIdentity {
        let material = try TestIdentity.load(name: name)
        return try TLSIdentity(pkcs12: material.pkcs12, password: TestIdentity.password)
    }

    /// What the WebSocket handler saw.
    final class Seen: Sendable {
        let leaves = Mutex<[(request: [UInt8]?, socket: [UInt8]?)]>([])
    }

    /// Names a leaf certificate: `a`, `b`, `other` or `none`.
    struct Names: Sendable {
        let a: [UInt8]
        let b: [UInt8]

        func name(_ chain: [[UInt8]]?) -> String {
            guard let leaf = chain?.first else { return "none" }
            return leaf == a ? "a" : leaf == b ? "b" : "other"
        }
    }

    /// Runs a server whose `/whoami` route answers the name of the client's leaf and whose
    /// `/ws` WebSocket records the leaf, then calls `body` with the port.
    static func withServer(
        tls: TLSConfiguration?, names: Names, seen: Seen,
        _ body: @Sendable (UInt16) async throws -> Void
    ) async throws {
        let listener = try TCPListener(configuration: .init(
            host: "127.0.0.1", port: 0, tcp: TCPConfiguration(allowLocalEndpointReuse: false)), tls: tls)
        let router = try Router {
            GET("/whoami") { _, context in
                var body = ByteBuffer()
                body.append(contentsOf: Array(names.name(context.connection.peerCertificateChain).utf8))
                return HTTPResponse(body: .bytes(body))
            }
        }
        let server = Server(configuration: ServerConfiguration(drainTimeout: .milliseconds(200)),
                            listeners: [listener], protocols: [HTTP1()]) {
            WebSocketUpgrade(path: "/ws") { socket, request in
                seen.leaves.withLock {
                    $0.append((request.connection.peerCertificateChain?.first,
                               socket.connectionInfo.peerCertificateChain?.first))
                }
                try await socket.close(code: .normalClosure, reason: "")
            }
            router
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { server.requestShutdown() }
            guard let port = try await server.waitUntilRunning().first?.port else {
                Issue.record("no address"); return
            }
            try await body(port)
            server.requestShutdown()
            try await group.waitForAll()
        }
    }

    /// Sends `request` and reads until the server closes (or `until` appears), returning the
    /// bytes as text.
    static func exchange(port: UInt16, tls: TLSClientConfiguration?, _ request: String,
                         until marker: String? = nil) async throws -> String {
        let client = try await TCPTransport.connect(host: "127.0.0.1", port: port, tls: tls)
        var out = ByteBuffer()
        out.append(contentsOf: Array(request.utf8))
        try await client.send(out, endOfStream: false)
        var received = ByteBuffer()
        while try await client.receive(into: &received, maxLength: 4096) > 0 {
            if let marker, received.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }.contains(marker) { break }
        }
        await client.close(.normal)
        return received.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
    }

    static func clientTLS(_ identity: TLSIdentity?) throws -> TLSClientConfiguration {
        TLSClientConfiguration(pinnedCertificate: try TestIdentity.load().certificateDER, identity: identity)
    }

    static let whoami = "GET /whoami HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    static let upgrade = "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

    /// Two clients with different certificates are told apart by a Router handler and by a
    /// WebSocket handler.
    @Test(.timeLimit(.minutes(1)))
    func handlersSeeEachClientsCertificate() async throws {
        let clientA = try Self.identity("mtls-client-a")
        let clientB = try Self.identity("mtls-client-b")
        let names = Names(a: clientA.certificateDER, b: clientB.certificateDER)
        let seen = Seen()
        let tls = TLSConfiguration(identity: try Self.identity(), clientAuthentication: .init(required: true) { chain in
            chain.first == names.a || chain.first == names.b
        })
        try await Self.withServer(tls: tls, names: names, seen: seen) { port in
            for (identity, expected) in [(clientA, "a"), (clientB, "b")] {
                let response = try await Self.exchange(port: port, tls: try Self.clientTLS(identity), Self.whoami)
                #expect(response.hasPrefix("HTTP/1.1 200"), "\(response)")
                #expect(response.hasSuffix("\r\n\r\n\(expected)"), "\(response)")
            }
            for identity in [clientA, clientB] {
                let response = try await Self.exchange(port: port, tls: try Self.clientTLS(identity), Self.upgrade,
                                                       until: "\r\n\r\n")
                #expect(response.hasPrefix("HTTP/1.1 101"), "\(response)")
            }
            try await Self.waitUntil { seen.leaves.withLock { $0.count } == 2 }
        }
        let leaves = seen.leaves.withLock { $0 }
        #expect(leaves.map(\.request) == [names.a, names.b])
        #expect(leaves.map(\.socket) == [names.a, names.b])
    }

    /// A TLS server that does not ask for client certificates gives handlers no chain, even
    /// when the client has an identity to present.
    @Test(.timeLimit(.minutes(1)))
    func tlsWithoutClientAuthenticationHandlersSeeNoCertificate() async throws {
        let clientA = try Self.identity("mtls-client-a")
        let names = Names(a: clientA.certificateDER, b: [2])
        let seen = Seen()
        let tls = TLSConfiguration(identity: try Self.identity())
        try await Self.withServer(tls: tls, names: names, seen: seen) { port in
            for identity in [nil, clientA] {
                let response = try await Self.exchange(port: port, tls: try Self.clientTLS(identity), Self.whoami)
                #expect(response.hasSuffix("\r\n\r\nnone"), "\(response)")
            }
            let upgraded = try await Self.exchange(port: port, tls: try Self.clientTLS(nil), Self.upgrade, until: "\r\n\r\n")
            #expect(upgraded.hasPrefix("HTTP/1.1 101"), "\(upgraded)")
            try await Self.waitUntil { seen.leaves.withLock { $0.count } == 1 }
        }
        let leaves = seen.leaves.withLock { $0 }
        #expect(leaves.count == 1 && leaves[0].request == nil && leaves[0].socket == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func cleartextHandlersSeeNoCertificate() async throws {
        let names = Names(a: [1], b: [2])
        let seen = Seen()
        try await Self.withServer(tls: nil, names: names, seen: seen) { port in
            let response = try await Self.exchange(port: port, tls: nil, Self.whoami)
            #expect(response.hasSuffix("\r\n\r\nnone"), "\(response)")
            let upgraded = try await Self.exchange(port: port, tls: nil, Self.upgrade, until: "\r\n\r\n")
            #expect(upgraded.hasPrefix("HTTP/1.1 101"), "\(upgraded)")
            try await Self.waitUntil { seen.leaves.withLock { $0.count } == 1 }
        }
        let leaves = seen.leaves.withLock { $0 }
        #expect(leaves.count == 1 && leaves[0].request == nil && leaves[0].socket == nil)
    }

    static func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { Issue.record("timed out"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
#endif
