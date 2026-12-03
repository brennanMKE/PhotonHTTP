@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import NetworkTransport
#if canImport(Security)
import Security
#endif
import Synchronization
import Testing

/// What a ``RecordingCryptoBackend`` and its keys were asked to do.
final class CryptoRecord: Sendable {
    struct Counts: Sendable, Hashable {
        var generated: [ACMEKeyAlgorithm] = []
        var imported = 0
        var identities = 0
        var jwsSignatures: [ACMEKeyAlgorithm] = []
        var x509Signatures: [ACMEKeyAlgorithm] = []
    }

    let counts = Mutex(Counts())
    var snapshot: Counts { counts.withLock { $0 } }
}

/// A key that forwards to another backend's key and records every signature.
struct RecordingKey: ACMESigningKey {
    let base: any ACMESigningKey
    let record: CryptoRecord

    var algorithm: ACMEKeyAlgorithm { base.algorithm }
    var jwk: JWK { base.jwk }
    var subjectPublicKeyInfo: [UInt8] { base.subjectPublicKeyInfo }
    var pkcs8: [UInt8] { base.pkcs8 }
    var pemRepresentation: String { base.pemRepresentation }

    func jwsSignature(for signingInput: [UInt8]) throws -> [UInt8] {
        record.counts.withLock { $0.jwsSignatures.append(algorithm) }
        return try base.jwsSignature(for: signingInput)
    }

    func x509Signature(for message: [UInt8]) throws -> [UInt8] {
        record.counts.withLock { $0.x509Signatures.append(algorithm) }
        return try base.x509Signature(for: message)
    }
}

/// The test backend (#0164): the macOS backend underneath, every call recorded, and every
/// key it hands out a ``RecordingKey``. `makeTLSIdentity` refuses keys it did not make, so a
/// test fails if anything bypasses the seam.
struct RecordingCryptoBackend: ACMECryptoBackend {
    let base = PlatformACMECrypto()
    let record = CryptoRecord()

    func generateKey(_ algorithm: ACMEKeyAlgorithm) throws -> any ACMESigningKey {
        record.counts.withLock { $0.generated.append(algorithm) }
        return RecordingKey(base: try base.generateKey(algorithm), record: record)
    }

    func importKey(der: [UInt8]) throws -> any ACMESigningKey {
        record.counts.withLock { $0.imported += 1 }
        return RecordingKey(base: try base.importKey(der: der), record: record)
    }

    func sha256(_ bytes: [UInt8]) -> [UInt8] { base.sha256(bytes) }

    func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] { base.hmacSHA256(key: key, message: message) }

    func makeTLSIdentity(key: any ACMESigningKey, chain: [[UInt8]]) throws -> TLSIdentity {
        guard key is RecordingKey else { throw ACMECryptoError.identity("a key from outside the seam") }
        record.counts.withLock { $0.identities += 1 }
        return try base.makeTLSIdentity(key: key, chain: chain)
    }
}

@Suite(.timeLimit(.minutes(1))) struct CryptoSeamTests {
    @Test func clientSignsEverythingThroughTheSeam() async throws {
        let crypto = RecordingCryptoBackend()
        let responder = MemoryResponder()
        let server = try FakeACMEServer(lookup: { responder.lookup($0) })
        let accountKey = try crypto.generateKey(.p256)
        let client = ACMEClient(directory: ACMEDirectoryURL("\(FakeACMEServer.base)/directory"), accountKey: accountKey,
                                transport: server, options: ACMEClientTests.fast)
        _ = try await client.register(termsOfServiceAgreed: true)
        let certificateKey = try crypto.generateKey(.p256)
        let chain = try await client.issue(names: ["a.example"], certificateKey: certificateKey, responder: responder)
        #expect(chain.certificates == server.chain)
        #expect(server.state.withLock { $0.rejectedSignatures } == 0)

        let counts = crypto.record.snapshot
        #expect(counts.generated == [.p256, .p256])
        // One JWS per POST the CA saw, and one X.509 signature: the CSR.
        let posts = server.log.filter { $0.hasPrefix("POST ") }.count
        #expect(posts > 0 && counts.jwsSignatures.count == posts)
        #expect(counts.x509Signatures == [.p256])
        let csr = try #require(server.state.withLock { $0.orders.values.first?.csr })
        #expect(csr.firstRange(of: certificateKey.subjectPublicKeyInfo) != nil)
    }

    @Test func managerUsesOnlyTheBackend() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let crypto = RecordingCryptoBackend()
        let manager = try ACMECertificateManager(configuration: h.configuration(), responder: h.challenges, transport: h.ca,
                                                 clock: h.clock, crypto: crypto, log: { _ in })
        // A new account key and a self-signed placeholder, both from the backend.
        var counts = crypto.record.snapshot
        #expect(counts.generated == [.p256, .p256] && counts.imported == 0 && counts.identities == 1)
        #expect(counts.x509Signatures == [.p256])
        #expect(manager.status.isPlaceholder)

        try await h.running(manager) {
            await manager.certificateReady()
            _ = try await h.idle()
        }
        counts = crypto.record.snapshot
        #expect(counts.generated == [.p256, .p256, .p256])   // + the certificate key
        #expect(counts.identities == 2)
        #expect(counts.x509Signatures == [.p256, .p256])     // + the CSR
        #expect(!counts.jwsSignatures.isEmpty)
        let served = manager.identityStore.identity.certificateDER
        #expect(try CertificateInfo(der: served).issuer == "Fake ACME Intermediate")

        // A restart imports both stored keys through the backend and generates nothing.
        let again = RecordingCryptoBackend()
        let second = try ACMECertificateManager(configuration: h.configuration(), responder: h.challenges, transport: h.ca,
                                                clock: h.clock, crypto: again, log: { _ in })
        #expect(second.identityStore.identity.certificateDER == served)
        let restart = again.record.snapshot
        #expect(restart.generated.isEmpty && restart.imported == 2 && restart.identities == 1)
    }

    @Test func storedP256KeysAreUnchanged() throws {
        let directory = ACMEStateDirectory(path: FileManager.default.temporaryDirectory
            .appendingPathComponent("acme-seam-\(UUID().uuidString)").path)
        try directory.prepare()
        defer { try? FileManager.default.removeItem(atPath: directory.path) }
        let key = P256.Signing.PrivateKey()
        // The seam writes what CryptoKit wrote before it, and reads what CryptoKit reads.
        try directory.writeKey("a.pem", try PlatformACMECrypto().importKey(pem: key.pemRepresentation))
        #expect(try directory.read("a.pem") == Array(key.pemRepresentation.utf8))
        let sec1 = PEM.encode(label: "EC PRIVATE KEY", der: ECKeyEncoding.sec1(key))
        try directory.write("b.pem", Array(sec1.utf8))
        let read = try #require(try directory.readSigningKey("b.pem", backend: PlatformACMECrypto()))
        #expect(read.algorithm == .p256 && read.pkcs8 == ECKeyEncoding.pkcs8(key))
        #expect(try directory.readKey("b.pem")?.rawRepresentation == key.rawRepresentation)
        #expect(read.jwk == JWK(key.publicKey))
    }

    @Test func rejectsUnsupportedKeys() throws {
        let crypto = PlatformACMECrypto()
        #expect(throws: (any Error).self) { try crypto.importKey(der: [0x30, 0x03, 0x02, 0x01, 0x00]) }
        #expect(throws: (any Error).self) { try crypto.importKey(pem: "no key here") }
        #if canImport(CryptoKit)
        let p384 = P384.Signing.PrivateKey()
        #expect(throws: ACMECryptoError.self) { try crypto.importKey(der: [UInt8](p384.derRepresentation)) }
        #endif
    }

    @Test func sha256AndHMACMatchKnownAnswers() {
        let crypto = PlatformACMECrypto()
        // FIPS 180-2 "abc"; RFC 4231 test case 2.
        #expect(Base64URL.encode(crypto.sha256(Array("abc".utf8))) == "ungWv48Bz-pBQUDeXa4iI7ADYaOWF3qctBD_YfIAFa0")
        let mac = crypto.hmacSHA256(key: Array("Jefe".utf8), message: Array("what do ya want for nothing?".utf8))
        #expect(mac.map { String(format: "%02x", $0) }.joined() == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
    }
}

/// RSA-2048 through the platform backend: Security.framework keys, memory only, on macOS
/// (#0164); OpenSSL on Linux (#0165).
@Suite(.timeLimit(.minutes(1))) struct RSABackendTests {
    static let crypto = PlatformACMECrypto()

    @Test func generatesAndRoundTripsThroughPEM() throws {
        let key = try Self.crypto.generateKey(.rsa2048)
        #expect(key.algorithm == .rsa2048)
        let imported = try Self.crypto.importKey(pem: key.pemRepresentation)
        #expect(imported.pkcs8 == key.pkcs8 && imported.subjectPublicKeyInfo == key.subjectPublicKeyInfo)
        guard case .rsaPKCS8(let pkcs1) = try ACMEKeyDER.classify(key.pkcs8) else { Issue.record("not RSA PKCS#8"); return }
        let bare = try Self.crypto.importKey(pem: PEM.encode(label: "RSA PRIVATE KEY", der: pkcs1))
        #expect(bare.pkcs8 == key.pkcs8)
        guard case .rsa(let n, let e) = key.jwk else { Issue.record("not an RSA JWK"); return }
        #expect(e == "AQAB" && Base64URL.decode(n)?.count == 256)
        #expect(key.jwk.canonicalJSON.hasPrefix(#"{"e":"AQAB","kty":"RSA","n":""#))
    }

    @Test func rs256JWSVerifies() throws {
        let key = try Self.crypto.generateKey(.rsa2048)
        let body = try JWS.sign(payload: Array("{}".utf8), url: "https://ca.test/x", nonce: "n", keyIdentifier: .jwk, key: key)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(body)) as? [String: String])
        let protected = try #require(json["protected"])
        let headerBytes = try #require(Base64URL.decode(protected))
        let header = try #require(try JSONSerialization.jsonObject(with: Data(headerBytes)) as? [String: Any])
        #expect(header["alg"] as? String == "RS256")
        #expect((header["jwk"] as? [String: String])?["kty"] == "RSA")
        let signature = try #require(json["signature"].flatMap(Base64URL.decode))
        let input = Array("\(protected).\(json["payload"]!)".utf8)
        #expect(try Self.verify(signature, input, spki: key.subjectPublicKeyInfo))
        #expect(try !Self.verify(signature, input + [0], spki: key.subjectPublicKeyInfo))
    }

    @Test func csrAndCertificateVerifyWithOpenSSL() async throws {
        let key = try Self.crypto.generateKey(.rsa2048)
        let csr = try CSR.make(key: key, names: [.dns("example.com"), .dns("www.example.com")])
        let request = try await OpenSSL.run(["req", "-in", "{csr.pem}", "-verify", "-noout", "-text"],
                                            files: ["csr.pem": Array(PEM.encode(label: "CERTIFICATE REQUEST", der: csr).utf8)])
        #expect(request.status == 0 && request.output.contains("verify OK"), "\(request.output)")
        #expect(request.output.contains("sha256WithRSAEncryption"), "\(request.output)")

        let now = Date()
        let der = try CertificateBuilder.make(subjectPublicKeyInfo: key.subjectPublicKeyInfo, names: Fixtures.names,
                                              notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(86_400),
                                              issuerKey: key)
        let pem = Array(PEM.encode(label: "CERTIFICATE", der: der).utf8)
        let verify = try await OpenSSL.run(["verify", "-CAfile", "{cert.pem}", "{cert.pem}"], files: ["cert.pem": pem])
        #expect(verify.status == 0, "\(verify.output)")
        #expect(try CertificateInfo(der: der).subjectPublicKeyInfo == key.subjectPublicKeyInfo)
    }

    @Test func rsaIdentityHandshakes() async throws {
        let key = try Self.crypto.generateKey(.rsa2048)
        let now = Date()
        let leaf = try CertificateBuilder.make(subjectPublicKeyInfo: key.subjectPublicKeyInfo, names: Fixtures.names,
                                               notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(86_400),
                                               issuerKey: key)
        let identity = try Self.crypto.makeTLSIdentity(key: key, chain: [leaf])
        #expect(identity.certificateDER == leaf)
        let presented = try await handshake(serving: identity, expectedLeaf: leaf)
        #expect(presented == [leaf])
    }

    /// RS256 verification with an in-memory public `SecKey` (no keychain); OpenSSL on Linux.
    static func verify(_ signature: [UInt8], _ message: [UInt8], spki: [UInt8]) throws -> Bool {
        #if !canImport(Security)
        return OpenSSLTest.verify(spki: spki, signature: signature, message: message)
        #else
        var reader = DERReader(spki)
        let bitString = try reader.read().children()[1]
        let pkcs1 = Array(bitString.content.dropFirst())
        let attributes: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        let publicKey = try #require(SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, nil))
        return SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, Data(message) as CFData, Data(signature) as CFData, nil)
        #endif
    }
}
