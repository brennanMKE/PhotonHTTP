#if !canImport(CryptoKit) && canImport(COpenSSL)
@testable import ACME
import COpenSSL
import Foundation
import HTTP1
import HTTPCore
import NetworkTransport
import Synchronization

// Linux (#0165): the CryptoKit and Network.framework surface the ACME tests use, over OpenSSL
// and the epoll transports, so the same tests run on both platforms. Test code only; nothing
// here is used by the ACME target.

/// The subset of CryptoKit's `P256` the tests use, over ``OpenSSLSigningKey``.
enum P256 {
    enum Signing {
        struct PrivateKey: Sendable {
            let base: OpenSSLSigningKey

            init() {
                // swiftlint:disable:next force_try force_cast
                base = try! OpenSSLACMECrypto().generateKey(.p256) as! OpenSSLSigningKey
            }

            init(rawRepresentation: some DataProtocol) throws {
                let sec1 = DER.sequence([DER.integer(1), DER.octetString(Array(rawRepresentation)),
                                         DER.explicit(0, DER.oid(OID.prime256v1))])
                try self.init(derRepresentation: sec1)
            }

            init(derRepresentation: some DataProtocol) throws {
                guard let key = try OpenSSLACMECrypto().importKey(der: Array(derRepresentation)) as? OpenSSLSigningKey,
                      key.algorithm == .p256 else { throw ACMECryptoError.unsupportedKey("not P-256") }
                base = key
            }

            init(pemRepresentation: String) throws {
                guard let key = try OpenSSLACMECrypto().importKey(pem: pemRepresentation) as? OpenSSLSigningKey,
                      key.algorithm == .p256 else { throw ACMECryptoError.unsupportedKey("not P-256") }
                base = key
            }

            var publicKey: PublicKey {
                // swiftlint:disable:next force_try
                try! PublicKey(derRepresentation: base.subjectPublicKeyInfo)
            }

            /// The 32-byte scalar, from the PKCS#8's SEC1 key.
            var rawRepresentation: Data {
                guard case .p256PKCS8(let sec1) = try? ACMEKeyDER.classify(base.pkcs8) else { return Data() }
                var reader = DERReader(sec1)
                let fields = (try? reader.read().children()) ?? []
                return fields.count > 1 ? Data(fields[1].content) : Data()
            }

            var derRepresentation: Data { Data(base.pkcs8) }

            var pemRepresentation: String { base.pemRepresentation }

            func signature(for data: some DataProtocol) throws -> ECDSASignature {
                try ECDSASignature(rawRepresentation: base.jwsSignature(for: Array(data)))
            }
        }

        struct PublicKey: Sendable {
            let point: [UInt8]

            init(x963Representation: some DataProtocol) throws {
                let point = Array(x963Representation)
                guard point.count == 65, point[0] == 0x04 else { throw ACMECryptoError.unsupportedKey("not an uncompressed point") }
                self.point = point
                guard OpenSSLTest.publicKey(spki: derRepresentation.map { $0 }) != nil else {
                    throw ACMECryptoError.unsupportedKey("not a point on P-256")
                }
            }

            init(derRepresentation: some DataProtocol) throws {
                var reader = DERReader(Array(derRepresentation))
                let fields = try reader.read().children()
                guard fields.count == 2, fields[1].tag == DER.bitStringTag else { throw ACMECryptoError.unsupportedKey("not SPKI") }
                try self.init(x963Representation: Array(fields[1].content.dropFirst()))
            }

            var x963Representation: Data { Data(point) }

            /// X || Y, as CryptoKit's `rawRepresentation`.
            var rawRepresentation: Data { Data(point.dropFirst()) }

            var derRepresentation: Data { Data(ECKeyEncoding.subjectPublicKeyInfo(x963PublicKey: point)) }

            func isValidSignature(_ signature: ECDSASignature, for data: some DataProtocol) -> Bool {
                OpenSSLTest.verify(spki: Array(derRepresentation), signature: Array(signature.derRepresentation), message: Array(data))
            }
        }

        struct ECDSASignature: Sendable {
            let raw: [UInt8]

            init(rawRepresentation: some DataProtocol) throws {
                raw = Array(rawRepresentation)
                guard raw.count == 64 else { throw ACMECryptoError.failed("not a 64-byte ECDSA signature") }
            }

            init(derRepresentation: some DataProtocol) throws {
                raw = try OpenSSLSigningKey.rawECDSA(Array(derRepresentation))
            }

            var rawRepresentation: Data { Data(raw) }

            var derRepresentation: Data {
                Data(DER.sequence([DER.unsignedInteger(Array(raw[0..<32])), DER.unsignedInteger(Array(raw[32..<64]))]))
            }
        }
    }
}

enum SHA256 {
    static func hash(data: some DataProtocol) -> [UInt8] {
        OpenSSLACMECrypto().sha256(Array(data))
    }
}

enum Insecure {
    enum SHA1 {
        static func hash(data: some DataProtocol) -> [UInt8] {
            let input = Array(data)
            var digest = [UInt8](repeating: 0, count: 20)
            var length: UInt32 = 0
            _ = EVP_Digest(input, input.count, &digest, &length, EVP_sha1(), nil)
            return digest
        }
    }
}

struct SymmetricKey {
    let bytes: [UInt8]
    init(data: some DataProtocol) { bytes = Array(data) }
}

enum HMAC<H> {
    static func authenticationCode(for message: some DataProtocol, using key: SymmetricKey) -> [UInt8] {
        OpenSSLACMECrypto().hmacSHA256(key: key.bytes, message: Array(message))
    }

    static func isValidAuthenticationCode(_ mac: some DataProtocol, authenticating message: some DataProtocol, using key: SymmetricKey) -> Bool {
        Array(mac) == authenticationCode(for: message, using: key)
    }
}

/// OpenSSL helpers for verifying what the backend produced.
enum OpenSSLTest {
    final class Key {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        deinit { EVP_PKEY_free(pointer) }
    }

    static func publicKey(spki: [UInt8]) -> Key? {
        let key: OpaquePointer? = spki.withUnsafeBufferPointer { buffer in
            var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
            return d2i_PUBKEY(nil, &cursor, buffer.count)
        }
        return key.map(Key.init)
    }

    /// ECDSA (DER signature) or RSA PKCS#1 v1.5 with SHA-256.
    static func verify(spki: [UInt8], signature: [UInt8], message: [UInt8]) -> Bool {
        guard let key = publicKey(spki: spki), let ctx = EVP_MD_CTX_new() else { return false }
        defer { EVP_MD_CTX_free(ctx) }
        guard EVP_DigestVerifyInit(ctx, nil, EVP_sha256(), nil, key.pointer) == 1 else { return false }
        return EVP_DigestVerify(ctx, signature, signature.count, message, message.count) == 1
    }

    /// A TLS client handshake to 127.0.0.1:`port` that accepts any chain and returns it as
    /// the server sent it (leaf first).
    static func presentedChain(port: UInt16) async throws -> [[UInt8]] {
        let session = try TLSClientSession(anchors: [], host: "127.0.0.1")
        SSL_set_verify(session.ssl, SSL_VERIFY_NONE, nil)
        let connection = try await BSDSocketTransport.connect(host: "127.0.0.1", port: port)
        do {
            try await session.handshake(over: connection)
        } catch {
            await connection.close(.normal)
            throw error
        }
        await connection.close(.normal)
        let stack = SSL_get_peer_cert_chain(session.ssl)
        var chain: [[UInt8]] = []
        for index in 0..<photon_x509_stack_count(stack) {
            guard let certificate = photon_x509_stack_value(stack, index) else { continue }
            let length = i2d_X509(certificate, nil)
            var der = [UInt8](repeating: 0, count: Int(max(length, 0)))
            der.withUnsafeMutableBufferPointer { buffer in
                var cursor: UnsafeMutablePointer<UInt8>? = buffer.baseAddress
                _ = i2d_X509(certificate, &cursor)
            }
            chain.append(der)
        }
        return chain
    }
}

// Network.framework names → the epoll transports.
typealias TCPTransport = BSDSocketTransport
typealias TCPListener = BSDSocketListener

/// Serves TLS connections from `listener` with HTTP/1.1, handshaking each first.
func serveTLS(_ listener: TLSSocketListener, handler: some HTTPHandler) async throws {
    try await withThrowingDiscardingTaskGroup { group in
        for try await connection in listener.connections {
            group.addTask {
                guard (try? await connection.handshake()) != nil else {
                    await connection.close(.protocolError)
                    return
                }
                await HTTP1().run(connection, handler: handler, context: ConnectionContext(info: connection.info))
            }
        }
    }
}

/// `InMemoryIdentity.viaPKCS12(privateKey:chain:)` on Linux: the OpenSSL identity directly.
enum InMemoryIdentity {
    static func viaPKCS12(privateKey: P256.Signing.PrivateKey, chain: [[UInt8]]) throws -> TLSIdentity {
        try TLSIdentity(privateKeyDER: privateKey.base.pkcs8, chainDER: chain)
    }
}

/// A loopback TLS handshake against a ``TLSSocketListener`` serving `tls`; returns the chain the
/// server presented when its leaf is `expectedLeaf`.
func handshake(serving identity: TLSIdentity, expectedLeaf: [UInt8]) async throws -> [[UInt8]] {
    try await handshake(tls: TLSConfiguration(identity: identity), expectedLeaf: expectedLeaf)
}

func handshake(tls serverTLS: TLSConfiguration, expectedLeaf: [UInt8]) async throws -> [[UInt8]] {
    let listener = try TLSSocketListener(configuration: .init(host: "127.0.0.1", port: 0), tls: serverTLS)
    let port = try await listener.start()
    return try await withThrowingTaskGroup(of: [[UInt8]]?.self) { group in
        group.addTask {
            var connections = listener.connections.makeAsyncIterator()
            if let server = try await connections.next() {
                try? await server.handshake()
                var buffer = ByteBuffer()
                _ = try? await server.receive(into: &buffer, maxLength: 1)
                await server.close(.normal)
            }
            return nil
        }
        defer { group.cancelAll() }
        let chain = try await OpenSSLTest.presentedChain(port: port)
        await listener.close()
        guard chain.first == expectedLeaf else { throw TimeoutError() }
        return chain
    }
}

struct TimeoutError: Error {}
#endif
