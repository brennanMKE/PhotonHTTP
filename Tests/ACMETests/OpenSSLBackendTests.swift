#if canImport(COpenSSL) && !canImport(Security)
@testable import ACME
import Foundation
import Testing

/// The Linux pieces (#0165) the shared suites do not reach: keys OpenSSL made, the key sizes
/// and curves the backend refuses, and the HTTP/1.1 response framing of the anchored transport.
@Suite(.timeLimit(.minutes(1))) struct OpenSSLBackendTests {
    let crypto = OpenSSLACMECrypto()

    /// Keys written by `openssl genpkey` (PKCS#8) and `openssl ec`/`rsa -traditional` import;
    /// other curves and RSA sizes are refused.
    @Test func importsWhatOpenSSLWrites() async throws {
        let p256 = try await OpenSSL.run(["genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", "{dir}/k.pem"])
        #expect(p256.status == 0, "\(p256.output)")
        let pem = try String(contentsOf: p256.dir.appendingPathComponent("k.pem"), encoding: .utf8)
        let key = try crypto.importKey(pem: pem)
        #expect(key.algorithm == .p256)
        let sec1 = try await OpenSSL.run(["ec", "-in", "{k.pem}", "-out", "{dir}/sec1.pem"], files: ["k.pem": Array(pem.utf8)])
        let sec1Key = try crypto.importKey(pem: try String(contentsOf: sec1.dir.appendingPathComponent("sec1.pem"), encoding: .utf8))
        #expect(sec1Key.pkcs8 == key.pkcs8)

        let rsa = try await OpenSSL.run(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", "{dir}/r.pem"])
        let rsaPEM = try String(contentsOf: rsa.dir.appendingPathComponent("r.pem"), encoding: .utf8)
        let rsaKey = try crypto.importKey(pem: rsaPEM)
        #expect(rsaKey.algorithm == .rsa2048)
        let pkcs1 = try await OpenSSL.run(["rsa", "-in", "{r.pem}", "-traditional", "-out", "{dir}/p1.pem"], files: ["r.pem": Array(rsaPEM.utf8)])
        let pkcs1Text = try String(contentsOf: pkcs1.dir.appendingPathComponent("p1.pem"), encoding: .utf8)
        #expect(pkcs1Text.contains("BEGIN RSA PRIVATE KEY"))
        #expect(try crypto.importKey(pem: pkcs1Text).pkcs8 == rsaKey.pkcs8)

        for arguments in [["-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-384"], ["-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:3072"]] {
            let other = try await OpenSSL.run(["genpkey"] + arguments + ["-out", "{dir}/o.pem"])
            let otherPEM = try String(contentsOf: other.dir.appendingPathComponent("o.pem"), encoding: .utf8)
            #expect(throws: ACMECryptoError.self) { try crypto.importKey(pem: otherPEM) }
        }
    }

    /// The backend's signatures verify with openssl's own `dgst -verify`.
    @Test(arguments: ACMEKeyAlgorithm.allCases) func signaturesVerifyWithOpenSSL(algorithm: ACMEKeyAlgorithm) async throws {
        let key = try crypto.generateKey(algorithm)
        let message = Array("signing input".utf8)
        let signature = try key.x509Signature(for: message)
        let result = try await OpenSSL.run(["dgst", "-sha256", "-verify", "{pub.pem}", "-signature", "{sig}", "{msg}"],
                                           files: ["pub.pem": Array(PEM.encode(label: "PUBLIC KEY", der: key.subjectPublicKeyInfo).utf8),
                                                   "sig": signature, "msg": message])
        #expect(result.status == 0 && result.output.contains("Verified OK"), "\(result.output)")
        let jws = try key.jwsSignature(for: message)
        #expect(jws.count == (algorithm == .p256 ? 64 : 256))
        if algorithm == .p256 {
            #expect(try OpenSSLSigningKey.rawECDSA(signature).count == 64)
        }
    }

    @Test func readsResponseFraming() throws {
        let reader = HTTP1ResponseReader(isHead: false)
        let head = Array("HTTP/1.1 201 Created\r\nLocation: /o/1\r\nReplay-Nonce: n\r\n".utf8)
        let fixed = head + Array("Content-Length: 5\r\n\r\nhello".utf8)
        #expect(try reader.response(Array(fixed.dropLast()), atEnd: false) == nil)
        let response = try #require(try reader.response(fixed, atEnd: false))
        #expect(response.status == 201 && response.body == Array("hello".utf8) && response[header: "replay-nonce"] == "n")

        let chunked = head + Array("Transfer-Encoding: chunked\r\n\r\n3\r\nhel\r\n2;x=y\r\nlo\r\n0\r\n\r\n".utf8)
        #expect(try reader.response(Array(chunked.dropLast(2)), atEnd: false) == nil)
        #expect(try reader.response(chunked, atEnd: false)?.body == Array("hello".utf8))

        let interim = Array("HTTP/1.1 100 Continue\r\n\r\n".utf8) + head + Array("\r\nto the end".utf8)
        #expect(try reader.response(interim, atEnd: false) == nil)
        #expect(try reader.response(interim, atEnd: true)?.body == Array("to the end".utf8))
        #expect(try HTTP1ResponseReader(isHead: true).response(head + Array("Content-Length: 9\r\n\r\n".utf8), atEnd: false)?.body == [])
        #expect(throws: ACMEError.self) { try reader.response(Array("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nshort".utf8), atEnd: true) }
    }
}
#endif
