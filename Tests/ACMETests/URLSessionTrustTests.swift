@testable import ACME
import Foundation
import HTTPCore
import NetworkTransport
import Testing

/// Outbound HTTPS for ACME with a private CA trusted in process only (#0147): `URLSession`
/// with ``AnchoredTrustDelegate`` against a loopback TLS listener whose certificate chains to a
/// test root, the way #0149 will talk to Pebble (#0148). No trust settings, no keychain.
@Suite struct URLSessionTrustTests {
    /// Serves one canned HTTP/1.1 response per connection on 127.0.0.1, port 0.
    static func withServer<T: Sendable>(
        identity: TLSIdentity,
        _ body: @Sendable (UInt16) async throws -> T
    ) async throws -> T {
        #if canImport(Network)
        let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0),
                                       tls: TLSConfiguration(identity: identity, alpn: ["http/1.1"]))
        #else
        let listener = try TLSSocketListener(configuration: .init(host: "127.0.0.1", port: 0),
                                             tls: TLSConfiguration(identity: identity, alpn: ["http/1.1"]))
        #endif
        let port = try await listener.start()
        return try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                for try await connection in listener.connections {
                    #if !canImport(Network)
                    // Linux (#0165): the handshake runs on the connection's task.
                    guard (try? await connection.handshake()) != nil else {
                        await connection.close(.protocolError)
                        continue
                    }
                    #endif
                    var buffer = ByteBuffer(capacity: 4096)
                    var head: [UInt8] = []
                    while !head.ends(with: Array("\r\n\r\n".utf8)) {
                        buffer = ByteBuffer(capacity: 4096)
                        let n = try await connection.receive(into: &buffer, maxLength: 4096)
                        if n == 0 { break }
                        head += buffer.withUnsafeReadableBytes { Array($0) }
                    }
                    try await connection.send(ByteBuffer("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"newNonce\":\"\"}"), endOfStream: true)
                    await connection.close(.normal)
                }
                return nil
            }
            defer { group.cancelAll() }
            let result = try await body(port)
            await listener.close()
            return result
        }
    }

    #if canImport(Security)   // AnchoredTrustDelegate: Security.framework trust evaluation
    @Test(.timeLimit(.minutes(1)))
    func trustsAPrivateRootInProcessOnly() async throws {
        let (key, chain, root) = try Fixtures.issuedChain()
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain)
        try await Self.withServer(identity: identity) { port in
            let url = URL(string: "https://127.0.0.1:\(port)/directory")!

            // Anchored to the test root: accepted.
            let anchored = URLSession(configuration: AnchoredTrustDelegate.ephemeralConfiguration(),
                                      delegate: AnchoredTrustDelegate(anchors: [root]), delegateQueue: nil)
            defer { anchored.invalidateAndCancel() }
            let (data, response) = try await anchored.data(from: url)
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
            #expect(String(decoding: data, as: UTF8.self) == #"{"newNonce":""}"#)

            // System trust (no anchors): the private root is not trusted.
            let system = URLSession(configuration: AnchoredTrustDelegate.ephemeralConfiguration(),
                                    delegate: AnchoredTrustDelegate(anchors: []), delegateQueue: nil)
            defer { system.invalidateAndCancel() }
            await #expect(throws: (any Error).self) { _ = try await system.data(from: url) }

            // Anchored to a different root: rejected.
            let other = try Fixtures.issuedChain().2
            let wrong = URLSession(configuration: AnchoredTrustDelegate.ephemeralConfiguration(),
                                   delegate: AnchoredTrustDelegate(anchors: [other]), delegateQueue: nil)
            defer { wrong.invalidateAndCancel() }
            await #expect(throws: (any Error).self) { _ = try await wrong.data(from: url) }
        }
    }
    #endif
}

extension Array where Element == UInt8 {
    func ends(with suffix: [UInt8]) -> Bool { count >= suffix.count && Array(self[(count - suffix.count)...]) == suffix }
}
