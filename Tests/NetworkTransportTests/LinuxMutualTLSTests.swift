#if os(Linux) && OpenSSL // mutual TLS over the system OpenSSL (#0181); macOS is covered by TLSTransportTests
import Foundation
import HTTPCore
import HTTPTestSupport
import NetworkTransport
import Synchronization
import Testing

/// Client certificates on ``TLSSocketListener``: curl presents throwaway self-signed P-256
/// certificates (made with the `openssl` CLI in a temporary folder, never trusted anywhere),
/// the app's `verify` pins one of them by its DER, and the accepted chain reaches
/// `ConnectionInfo.peerCertificateChain`.
@Suite struct LinuxMutualTLSTests {
    static let openssl = URL(fileURLWithPath: "/usr/bin/openssl")
    static let curl = URL(fileURLWithPath: "/usr/bin/curl")

    static var available: Bool {
        FileManager.default.isExecutableFile(atPath: openssl.path) && FileManager.default.isExecutableFile(atPath: curl.path)
    }

    struct Certificate {
        var certificatePath: String
        var keyPath: String
        var der: [UInt8]
    }

    /// Self-signed certificates in a temporary folder, removed with the value.
    final class Certificates {
        let directory: URL

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "photon-mtls-\(UInt64.random(in: 0...UInt64.max))")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func make(_ name: String) async throws -> Certificate {
            let certificate = directory.appending(path: "\(name).pem").path
            let key = directory.appending(path: "\(name)-key.pem").path
            let der = directory.appending(path: "\(name).der").path
            let made = try await ChildProcess.run(LinuxMutualTLSTests.openssl, [
                "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
                "-keyout", key, "-out", certificate, "-days", "1", "-subj", "/CN=\(name)",
                "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
            ], mergeStandardError: true)
            #expect(made.status == 0, "\(made.stdout)")
            let converted = try await ChildProcess.run(LinuxMutualTLSTests.openssl, [
                "x509", "-in", certificate, "-outform", "DER", "-out", der,
            ], mergeStandardError: true)
            #expect(converted.status == 0, "\(converted.stdout)")
            let bytes = try #require(FileManager.default.contents(atPath: der))
            return Certificate(certificatePath: certificate, keyPath: key, der: [UInt8](bytes))
        }
    }

    /// What one request produced: curl's result and the server connection's info (`nil` when
    /// its handshake failed).
    struct Exchange {
        var curl: ChildProcess.Output
        var info: ConnectionInfo?
    }

    /// Serves one HTTPS request with `clientAuthentication`, made by curl presenting `client`.
    static func exchange(
        server: Certificate, clientAuthentication: TLSConfiguration.ClientAuthentication?,
        client: Certificate?, tlsVersion: String = "1.3"
    ) async throws -> Exchange {
        let identity = try TLSIdentity(pemCertificatePath: server.certificatePath, keyPath: server.keyPath)
        let tls = TLSConfiguration(identity: identity, clientAuthentication: clientAuthentication,
                                   handshakeTimeout: .seconds(5))
        let listener = try TLSSocketListener(configuration: .init(host: "127.0.0.1", port: 0), tls: tls)
        let port = try await listener.start()
        async let served = serveOne(listener)
        var arguments = ["-sk", "--max-time", "10", "--tlsv\(tlsVersion)", "--tls-max", tlsVersion]
        if let client { arguments += ["--cert", client.certificatePath, "--key", client.keyPath] }
        arguments.append("https://127.0.0.1:\(port)/")
        let output = try await ChildProcess.run(curl, arguments, timeout: .seconds(20))
        await listener.close()
        return Exchange(curl: output, info: await served)
    }

    /// Accepts one connection, handshakes, reads the request head and answers `ok`.
    static func serveOne(_ listener: TLSSocketListener) async -> ConnectionInfo? {
        var connections = listener.connections.makeAsyncIterator()
        guard let connection = try? await connections.next() else { return nil }
        guard (try? await connection.handshake()) != nil else {
            await connection.close(.protocolError)
            return nil
        }
        let info = connection.info
        var head: [UInt8] = []
        while !head.ends(with: Array("\r\n\r\n".utf8)) {
            var buffer = ByteBuffer(capacity: 4096)
            guard let count = try? await connection.receive(into: &buffer, maxLength: 4096), count > 0 else { break }
            buffer.withUnsafeReadableBytes { head.append(contentsOf: $0) }
        }
        let response = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
        try? await connection.send(ByteBuffer(bytes: Array(response.utf8)), endOfStream: true)
        await connection.close(.normal)
        return info
    }

    /// Every chain `verify` was called with, and its answer.
    final class Verifier: Sendable {
        let seen = Mutex<[[[UInt8]]]>([])
        let accept: @Sendable ([[UInt8]]) -> Bool

        init(accept: @escaping @Sendable ([[UInt8]]) -> Bool) {
            self.accept = accept
        }

        func authentication(required: Bool) -> TLSConfiguration.ClientAuthentication {
            .init(required: required) { chain in
                self.seen.withLock { $0.append(chain) }
                return self.accept(chain)
            }
        }

        var calls: [[[UInt8]]] { seen.withLock { $0 } }
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)), arguments: ["1.2", "1.3"])
    func pinnedSelfSignedClientIsAcceptedAndItsChainReachesTheConnection(tlsVersion: String) async throws {
        let certificates = try Certificates()
        let server = try await certificates.make("server")
        let client = try await certificates.make("paired")
        let verifier = Verifier { chain in chain.first == client.der }
        let exchange = try await Self.exchange(server: server, clientAuthentication: verifier.authentication(required: true),
                                               client: client, tlsVersion: tlsVersion)
        #expect(exchange.curl.status == 0)
        #expect(exchange.curl.stdout == "ok")
        let info = try #require(exchange.info)
        #expect(info.tlsVersion == (tlsVersion == "1.2" ? .v1_2 : .v1_3))
        #expect(info.peerCertificateChain == [client.der])
        #expect(verifier.calls == [[client.der]])
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)), arguments: ["1.2", "1.3"])
    func verifyRefusingAnUnknownKeyFailsTheHandshake(tlsVersion: String) async throws {
        let certificates = try Certificates()
        let server = try await certificates.make("server")
        let paired = try await certificates.make("paired")
        let stranger = try await certificates.make("stranger")
        let verifier = Verifier { chain in chain.first == paired.der }
        let exchange = try await Self.exchange(server: server, clientAuthentication: verifier.authentication(required: true),
                                               client: stranger, tlsVersion: tlsVersion)
        #expect(exchange.curl.status != 0)
        #expect(exchange.curl.stdout != "ok")
        #expect(exchange.info == nil)
        #expect(verifier.calls == [[stranger.der]])
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)))
    func requiredCertificateMissingFailsTheHandshake() async throws {
        let certificates = try Certificates()
        let server = try await certificates.make("server")
        let verifier = Verifier { _ in true }
        let exchange = try await Self.exchange(server: server, clientAuthentication: verifier.authentication(required: true),
                                               client: nil)
        #expect(exchange.curl.status != 0)
        #expect(exchange.info == nil)
        #expect(verifier.calls.isEmpty)
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)))
    func optionalCertificateMayBeOmittedOrPresented() async throws {
        let certificates = try Certificates()
        let server = try await certificates.make("server")
        let client = try await certificates.make("paired")
        let verifier = Verifier { _ in true }

        let without = try await Self.exchange(server: server, clientAuthentication: verifier.authentication(required: false),
                                              client: nil)
        #expect(without.curl.stdout == "ok")
        let anonymous = try #require(without.info)
        #expect(anonymous.peerCertificateChain == nil)
        #expect(verifier.calls.isEmpty)

        let with = try await Self.exchange(server: server, clientAuthentication: verifier.authentication(required: false),
                                           client: client)
        #expect(with.curl.stdout == "ok")
        #expect(with.info?.peerCertificateChain == [client.der])
        #expect(verifier.calls == [[client.der]])
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)))
    func withoutClientAuthenticationNoCertificateIsAskedFor() async throws {
        let certificates = try Certificates()
        let server = try await certificates.make("server")
        let client = try await certificates.make("paired")
        let exchange = try await Self.exchange(server: server, clientAuthentication: nil, client: client)
        #expect(exchange.curl.stdout == "ok")
        let info = try #require(exchange.info)
        #expect(info.isSecure)
        #expect(info.peerCertificateChain == nil)
    }
}

private extension Array where Element == UInt8 {
    func ends(with suffix: [UInt8]) -> Bool {
        count >= suffix.count && Array(self[(count - suffix.count)...]) == suffix
    }
}
#endif
