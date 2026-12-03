@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import HTTPTestSupport
#if canImport(Network)
import Network
#endif
import NetworkTransport
import Synchronization
import Testing

/// openssl for cross-checks only (never used by the ACME target at runtime). Homebrew OpenSSL
/// when installed, else the system LibreSSL.
enum OpenSSL {
    static var executable: URL {
        let brew = "/opt/homebrew/bin/openssl"
        return URL(fileURLWithPath: FileManager.default.isExecutableFile(atPath: brew) ? brew : "/usr/bin/openssl")
    }

    static var isOpenSSL3: Bool {
        #if os(Linux)
        true   // the distribution's OpenSSL 3 (libssl-dev's openssl)
        #else
        executable.path.hasPrefix("/opt/homebrew")
        #endif
    }

    /// Runs openssl with `files` written to a private temporary folder; `{name}` in arguments
    /// is replaced by the file's path. Returns stdout+stderr and the exit status.
    static func run(_ arguments: [String], files: [String: [UInt8]] = [:]) async throws -> (status: Int32, output: String, dir: URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("acme-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, bytes) in files {
            try Data(bytes).write(to: dir.appendingPathComponent(name))
        }
        let resolved = arguments.map { argument in
            var a = argument
            for name in files.keys { a = a.replacingOccurrences(of: "{\(name)}", with: dir.appendingPathComponent(name).path) }
            return a.replacingOccurrences(of: "{dir}", with: dir.path)
        }
        let result = try await ChildProcess.run(executable, resolved, timeout: .seconds(30), mergeStandardError: true)
        return (result.status, result.stdout, dir)
    }
}

enum Fixtures {
    static let names: [SubjectAlternativeName] = [.dns("localhost"), SubjectAlternativeName("127.0.0.1"), SubjectAlternativeName("::1")]

    /// A self-signed P-256 leaf for `names`.
    static func selfSigned(key: P256.Signing.PrivateKey = .init(), days: Double = 7) throws -> (P256.Signing.PrivateKey, [UInt8]) {
        let now = Date()
        let der = try CertificateBuilder.make(
            subjectKey: key.publicKey, names: names,
            notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(days * 86_400),
            issuerKey: key)
        return (key, der)
    }

    /// Root → intermediate → leaf, shaped like an ACME `fullchain.pem`:
    /// `(leafKey, [leaf, intermediate], root)`.
    static func issuedChain() throws -> (P256.Signing.PrivateKey, [[UInt8]], [UInt8]) {
        let now = Date()
        let rootKey = P256.Signing.PrivateKey()
        let root = try CertificateBuilder.make(
            subjectKey: rootKey.publicKey, names: [], commonName: "Photon Spike Test Root",
            notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(60 * 86_400),
            isCA: true, issuerKey: rootKey)
        let intermediateKey = P256.Signing.PrivateKey()
        let intermediate = try CertificateBuilder.make(
            subjectKey: intermediateKey.publicKey, names: [], commonName: "Photon Spike Test Intermediate",
            notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(30 * 86_400),
            isCA: true, issuerName: "Photon Spike Test Root", issuerKey: rootKey)
        let leafKey = P256.Signing.PrivateKey()
        let leaf = try CertificateBuilder.make(
            subjectKey: leafKey.publicKey, names: names,
            notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(7 * 86_400),
            issuerName: "Photon Spike Test Intermediate", issuerKey: intermediateKey)
        return (leafKey, [leaf, intermediate], root)
    }
}

#if canImport(Network)
/// A loopback TLS handshake against a ``TCPListener`` serving `identity`. The client accepts
/// any chain whose leaf equals `expectedLeaf` (no trust evaluation, no keychain) and returns
/// the certificates the server presented, as Network.framework received them.
func handshake(serving identity: TLSIdentity, expectedLeaf: [UInt8]) async throws -> [[UInt8]] {
    try await handshake(tls: TLSConfiguration(identity: identity), expectedLeaf: expectedLeaf)
}

func handshake(tls serverTLS: TLSConfiguration, expectedLeaf: [UInt8]) async throws -> [[UInt8]] {
    let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0), tls: serverTLS)
    let port = try await listener.start()
    var connections = listener.connections.makeAsyncIterator()

    let presented = Mutex<[[UInt8]]>([])
    let tls = NWProtocolTLS.Options()
    sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
    sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { metadata, _, complete in
        var chain: [[UInt8]] = []
        _ = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
            let ref = sec_certificate_copy_ref(certificate).takeRetainedValue()
            chain.append([UInt8](SecCertificateCopyData(ref) as Data))
        }
        presented.withLock { $0 = chain }
        complete(chain.first == expectedLeaf)
    }, DispatchQueue.global())
    let connection = NWConnection(
        to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!),
        using: NWParameters(tls: tls))

    let resumed = Mutex(false)
    let outcome: Result<Void, any Error> = await withCheckedContinuation { continuation in
        @Sendable func finish(_ result: Result<Void, any Error>) {
            if resumed.withLock({ let was = $0; $0 = true; return !was }) { continuation.resume(returning: result) }
        }
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(.success(()))
            case .failed(let error), .waiting(let error): finish(.failure(error))
            case .cancelled: finish(.failure(CancellationError()))
            default: break
            }
        }
        connection.start(queue: DispatchQueue.global())
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) { finish(.failure(TimeoutError())) }
    }
    connection.cancel()
    if case .success = outcome, let server = try await connections.next() {
        await server.close(.normal)
    }
    await listener.close()
    try outcome.get()
    return presented.withLock { $0 }
}

struct TimeoutError: Error {}
#endif
