@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import HTTPTestSupport
import Testing

@Suite struct ACMEModuleTests {
    @Test func moduleIsLinked() {
        #expect(ACMEModule.name == "ACME")
        #expect(ACMEModule.dependencies == ["HTTPCore", "NetworkTransport"])
    }
}

/// The DER writer and reader (#0147).
@Suite struct DERTests {
    @Test func integers() {
        #expect(DER.integer(0) == [0x02, 0x01, 0x00])
        #expect(DER.integer(127) == [0x02, 0x01, 0x7F])
        #expect(DER.integer(128) == [0x02, 0x02, 0x00, 0x80])
        #expect(DER.integer(2048) == [0x02, 0x02, 0x08, 0x00])
        #expect(DER.unsignedInteger([0x00, 0x00, 0x01]) == [0x02, 0x01, 0x01])
        #expect(DER.unsignedInteger([0xFF]) == [0x02, 0x02, 0x00, 0xFF])
    }

    @Test func lengths() {
        #expect(DER.octetString([UInt8](repeating: 1, count: 127)).prefix(2) == [0x04, 0x7F])
        #expect(DER.octetString([UInt8](repeating: 1, count: 128)).prefix(3) == [0x04, 0x81, 0x80])
        #expect(DER.octetString([UInt8](repeating: 1, count: 300)).prefix(4) == [0x04, 0x82, 0x01, 0x2C])
    }

    @Test func objectIdentifiers() throws {
        // 1.2.840.10045.2.1 = 06 07 2A 86 48 CE 3D 02 01 (RFC 5480).
        #expect(DER.oid(OID.ecPublicKey) == [0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
        for oid in [OID.ecPublicKey, OID.prime256v1, OID.aes256CBC, OID.pkcs8ShroudedKeyBag, "2.5.29.17", "2.999.3"] {
            var reader = DERReader(DER.oid(oid))
            #expect(try reader.read().oid() == oid)
        }
    }

    @Test func setOfIsSorted() {
        #expect(DER.set([[0x04, 0x01, 0x02], [0x04, 0x01, 0x01]]) == [0x31, 0x06, 0x04, 0x01, 0x01, 0x04, 0x01, 0x02])
    }

    @Test func timesRoundTrip() throws {
        for seconds: TimeInterval in [0, 1_800_000_000, 2_524_608_000 /* 2050-01-01 */, 2_600_000_000] {
            let date = Date(timeIntervalSince1970: seconds)
            var reader = DERReader(DER.time(date))
            let node = try reader.read()
            #expect(node.tag == (seconds >= 2_524_608_000 ? DER.generalizedTimeTag : DER.utcTimeTag))
            #expect(try node.time() == date)
        }
    }

    @Test func readerRejectsTruncatedInput() {
        var reader = DERReader([0x30, 0x05, 0x02, 0x01])
        #expect(throws: DERError.self) { try reader.read() }
        var indefinite = DERReader([0x30, 0x80, 0x00, 0x00])
        #expect(throws: DERError.self) { try indefinite.read() }
    }

    @Test func nestedChildren() throws {
        let encoded = DER.sequence([DER.integer(5), DER.sequence([DER.null, DER.boolean(true)])])
        var reader = DERReader(encoded)
        let top = try reader.read()
        let children = try top.children()
        #expect(children.count == 2)
        #expect(Array(children[0].content) == [5])
        #expect(try children[1].children().map(\.tag) == [DER.nullTag, DER.booleanTag])
        #expect(Array(children[1].encoded) == DER.sequence([DER.null, DER.boolean(true)]))
    }
}

/// P-256 key encodings agree with CryptoKit and openssl (#0147).
@Suite struct KeyEncodingTests {
    @Test func pkcs8AndSPKIMatchCryptoKit() {
        for _ in 0..<20 {
            let key = P256.Signing.PrivateKey()
            #expect(ECKeyEncoding.pkcs8(key) == [UInt8](key.derRepresentation))
            #expect(ECKeyEncoding.subjectPublicKeyInfo(key.publicKey) == [UInt8](key.publicKey.derRepresentation))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func sec1IsReadByOpenSSL() async throws {
        let key = P256.Signing.PrivateKey()
        let pem = PEM.encode(label: "EC PRIVATE KEY", der: ECKeyEncoding.sec1(key))
        let result = try await OpenSSL.run(["ec", "-in", "{key.pem}", "-check", "-noout"], files: ["key.pem": Array(pem.utf8)])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("EC Key valid"))
        // CryptoKit reads it back as the same key.
        let reread = try P256.Signing.PrivateKey(pemRepresentation: pem)
        #expect(reread.rawRepresentation == key.rawRepresentation)
    }
}

/// PEM splitting (#0147).
@Suite struct PEMTests {
    @Test func splitsAChainAndIgnoresOtherText() throws {
        let chain = try Fixtures.issuedChain().1
        let text = "# leaf\n" + PEM.encode(label: "CERTIFICATE", der: chain[0]) + "\nsome text\r\n"
            + PEM.encode(label: "CERTIFICATE", der: chain[1]).replacingOccurrences(of: "\n", with: "\r\n")
            + PEM.encode(label: "EC PRIVATE KEY", der: [1, 2, 3])
        #expect(try PEM.certificates(in: text) == chain)
        #expect(try PEM.decodeAll(text).map(\.label) == ["CERTIFICATE", "CERTIFICATE", "EC PRIVATE KEY"])
    }

    @Test func rejectsMismatchedOrUnterminatedBlocks() {
        #expect(throws: DERError.self) { try PEM.decodeAll("-----BEGIN A-----\nAAAA\n-----END B-----\n") }
        #expect(throws: DERError.self) { try PEM.decodeAll("-----BEGIN A-----\nAAAA\n") }
    }
}

/// CSRs and certificates written with ``DER`` are accepted by openssl, and ``CertificateInfo``
/// reads them and openssl's (#0147).
@Suite struct CertificateTests {
    @Test(.timeLimit(.minutes(1)))
    func csrVerifiesWithOpenSSL() async throws {
        let key = P256.Signing.PrivateKey()
        let csr = try CSR.make(key: key, names: [.dns("example.com"), .dns("www.example.com"), SubjectAlternativeName("192.0.2.7")])
        let pem = PEM.encode(label: "CERTIFICATE REQUEST", der: csr)
        let result = try await OpenSSL.run(["req", "-in", "{csr.pem}", "-verify", "-noout", "-text"], files: ["csr.pem": Array(pem.utf8)])
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("verify OK"), "\(result.output)")
        #expect(result.output.contains("DNS:example.com, DNS:www.example.com, IP Address:192.0.2.7"), "\(result.output)")
        #expect(result.output.contains("Subject: CN=example.com") || result.output.contains("Subject: CN = example.com"), "\(result.output)")
        #expect(result.output.contains("ecdsa-with-SHA256"))
    }

    @Test func csrWithALongNameHasAnEmptySubject() throws {
        let long = String(repeating: "a", count: 60) + ".example.com"
        let csr = try CSR.make(key: P256.Signing.PrivateKey(), names: [.dns(long)])
        var reader = DERReader(csr)
        let info = try reader.read().children()[0].children()
        #expect(info[1].content.isEmpty)   // subject: empty SEQUENCE
    }

    @Test(.timeLimit(.minutes(1)))
    func selfSignedCertificateVerifiesWithOpenSSL() async throws {
        let (_, der) = try Fixtures.selfSigned()
        let pem = Array(PEM.encode(label: "CERTIFICATE", der: der).utf8)
        let text = try await OpenSSL.run(["x509", "-in", "{cert.pem}", "-noout", "-text"], files: ["cert.pem": pem])
        #expect(text.status == 0, "\(text.output)")
        #expect(text.output.contains("DNS:localhost, IP Address:127.0.0.1, IP Address:0:0:0:0:0:0:0:1"), "\(text.output)")
        let verify = try await OpenSSL.run(["verify", "-CAfile", "{cert.pem}", "{cert.pem}"], files: ["cert.pem": pem])
        #expect(verify.status == 0, "\(verify.output)")
    }

    @Test(.timeLimit(.minutes(1)))
    func issuedChainVerifiesWithOpenSSL() async throws {
        let (_, chain, root) = try Fixtures.issuedChain()
        let verify = try await OpenSSL.run(
            ["verify", "-purpose", "sslserver", "-CAfile", "{root.pem}", "-untrusted", "{intermediate.pem}", "{leaf.pem}"],
            files: ["root.pem": Array(PEM.encode(label: "CERTIFICATE", der: root).utf8),
                    "intermediate.pem": Array(PEM.encode(label: "CERTIFICATE", der: chain[1]).utf8),
                    "leaf.pem": Array(PEM.encode(label: "CERTIFICATE", der: chain[0]).utf8)])
        #expect(verify.status == 0, "\(verify.output)")
    }

    @Test func certificateInfoReadsOurCertificate() throws {
        let notAfter = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 86_400 * 90).rounded(.down))
        let key = P256.Signing.PrivateKey()
        let der = try CertificateBuilder.make(
            subjectKey: key.publicKey, names: Fixtures.names,
            notBefore: Date(timeIntervalSince1970: 1_800_000_000), notAfter: notAfter, issuerKey: key)
        let info = try CertificateInfo(der: der)
        #expect(info.notAfter == notAfter)
        #expect(info.notBefore == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(info.subjectAlternativeNames == Fixtures.names)
        #expect(info.subjectPublicKeyInfo == [UInt8](key.publicKey.derRepresentation))
    }

    @Test(.timeLimit(.minutes(1)))
    func certificateInfoMatchesOpenSSLOnTheTestIdentity() async throws {
        let material = try TestIdentity.load()
        let info = try CertificateInfo(der: material.certificateDER)
        let pem = Array(PEM.encode(label: "CERTIFICATE", der: material.certificateDER).utf8)
        let result = try await OpenSSL.run(["x509", "-in", "{cert.pem}", "-noout", "-enddate"], files: ["cert.pem": pem])
        // notAfter=Mon DD HH:MM:SS YYYY GMT
        let line = result.output.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "notAfter=", with: "")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "MMM d HH:mm:ss yyyy 'GMT'"
        let collapsed = line.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        #expect(formatter.date(from: collapsed) == info.notAfter, "\(line)")
        #expect(info.subjectAlternativeNames.contains(.dns("localhost")))
    }
}

