import Foundation
import HTTP1
import HTTPCore
import HTTPServer
import NetworkTransport
import Router
import Synchronization
import Testing
import WebSockets

/// A ``Server`` on a ``UnixSocketListener`` (#0178): HTTP/1.1 and WebSocket upgrades over a
/// socket in a 0700 folder under `$TMPDIR`; Router and WebSocket handlers see the peer's uid.
@Suite struct UnixSocketServerTests {
    final class Seen: Sendable {
        let uids = Mutex<[UInt32?]>([])
    }

    static func folder() throws -> String {
        var template = Array((NSTemporaryDirectory() + "pus.XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else { throw TransportError.failed(code: errno) }
        let path = String(cString: made)
        chmod(path, 0o700)
        return path
    }

    static func withServer(seen: Seen, _ body: @Sendable (String) async throws -> Void) async throws {
        let folder = try folder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let path = folder + "/photon.sock"
        let listener = try UnixSocketListener(path: path)
        let router = try Router {
            GET("/whoami") { _, context in
                let uid = context.connection.peerCredentials.map { String($0.uid) } ?? "none"
                var body = ByteBuffer()
                body.append(contentsOf: Array("uid=\(uid) local=\(context.connection.localAddress?.description ?? "-")".utf8))
                return HTTPResponse(body: .bytes(body))
            }
        }
        let server = Server(configuration: ServerConfiguration(drainTimeout: .milliseconds(200)),
                            listeners: [listener], protocols: [HTTP1()]) {
            WebSocketUpgrade(path: "/ws") { socket, request in
                seen.uids.withLock { $0.append(request.connection.peerCredentials?.uid) }
                #expect(socket.connectionInfo.peerCredentials?.uid == getuid())
                for await message in socket.messages { try await socket.send(message) }
            }
            router
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await server.run() }
            defer { server.requestShutdown() }
            let addresses = try await server.waitUntilRunning()
            #expect(addresses.first?.unixPath == path)
            try await body(path)
            server.requestShutdown()
            try await group.waitForAll()
        }
        var info = stat()
        #expect(lstat(path, &info) != 0, "the socket file is removed when the server stops")
    }

    static func exchange(_ path: String, _ request: String, until marker: String? = nil) async throws -> String {
        let client = try await BSDSocketTransport.connect(unixPath: path)
        try await client.send(ByteBuffer(bytes: Array(request.utf8)), endOfStream: false)
        var received = ByteBuffer()
        while try await client.receive(into: &received, maxLength: 4096) > 0 {
            if let marker, received.withUnsafeReadableBytes({ String(decoding: $0, as: UTF8.self) }).contains(marker) { break }
        }
        await client.close(.normal)
        return received.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
    }

    @Test(.timeLimit(.minutes(1)))
    func routerHandlerSeesThePeerUID() async throws {
        try await Self.withServer(seen: Seen()) { path in
            let response = try await Self.exchange(path, "GET /whoami HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 200"), "\(response)")
            #expect(response.hasSuffix("\r\n\r\nuid=\(getuid()) local=unix:\(path)"), "\(response)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func webSocketHandlerSeesThePeerUID() async throws {
        let seen = Seen()
        try await Self.withServer(seen: seen) { path in
            let upgrade = "GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
            let response = try await Self.exchange(path, upgrade, until: "\r\n\r\n")
            #expect(response.hasPrefix("HTTP/1.1 101"), "\(response)")
            #expect(response.contains("s3pPLMBiTxaQ9kYGzzhZRbK+xOo="))
            let deadline = ContinuousClock.now + .seconds(10)
            while seen.uids.withLock({ $0.isEmpty }), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(seen.uids.withLock { $0 } == [getuid()])
    }
}
