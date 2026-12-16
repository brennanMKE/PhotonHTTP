#if canImport(Network) && NGTCP2 // macOS builds with the NGTCP2 trait (#0186)
import HTTPCore
@testable import NetworkTransport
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

    @Test(.timeLimit(.minutes(1)))
    func identityBuiltInMemoryHasNoPKCS12ForOpenSSL() throws {
        let (identity, _) = try quicTestIdentity()
        #expect(identity.pkcs12Source != nil)
        let rebuilt = try TLSIdentity(secIdentity: identity.secIdentity)
        #expect(rebuilt.pkcs12Source == nil)
    }
}
#endif
