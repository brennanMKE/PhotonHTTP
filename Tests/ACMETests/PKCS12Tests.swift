#if canImport(Security) // Security.framework (PKCS#12 import, trust evaluation): macOS only (#0165)
@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import NetworkTransport
#if canImport(Security)
import Security
#endif
import Testing

/// PKCS#12 bundles written in Swift are accepted by `SecPKCS12Import` (memory only) and by
/// openssl, and the resulting identity completes a TLS handshake on loopback (#0147).
/// Nothing here touches the keychain: every import goes through `TLSIdentity(pkcs12:)`, which
/// passes `kSecImportToMemoryOnly`.
@Suite struct PKCS12Tests {
    static let allLayouts: [PKCS12.Layout] = {
        var layouts: [PKCS12.Layout] = []
        for key in PKCS12.Encryption.allCases {
            for certs in PKCS12.Encryption.allCases {
                for mac in PKCS12.MAC.allCases {
                    layouts.append(PKCS12.Layout(keyEncryption: key, certificateEncryption: certs, mac: mac))
                }
            }
        }
        return layouts
    }()

    /// Imports a bundle the way the server does; nil on success, else the OSStatus.
    static func importStatus(_ bundle: [UInt8], password: String) -> Int32? {
        do {
            _ = try TLSIdentity(pkcs12: bundle, password: password)
            return nil
        } catch .importFailed(let status) {
            return status
        } catch {
            return -1
        }
    }

    /// Records which layouts `SecPKCS12Import` accepts (docs/spikes/acme-spike.md, table 1).
    /// The ones it must accept are pinned; the full matrix is printed.
    @Test func layoutMatrix() throws {
        let (key, leaf) = try Fixtures.selfSigned()
        var accepted: Set<PKCS12.Layout> = []
        var lines: [String] = []
        for layout in Self.allLayouts {
            let bundle = try PKCS12.make(privateKey: key, certificates: [leaf], password: "pw", layout: layout)
            let status = Self.importStatus(bundle, password: "pw")
            if status == nil { accepted.insert(layout) }
            lines.append("\(layout): \(status.map { "OSStatus \($0)" } ?? "accepted")")
        }
        print("PKCS12 layout matrix (SecPKCS12Import, kSecImportToMemoryOnly):\n" + lines.joined(separator: "\n"))
        #expect(accepted.contains(.legacy))
        #expect(accepted.contains(.modern))
        // The simplest accepted layout: shrouded key, plain certificates, a MAC.
        #expect(accepted.contains(PKCS12.Layout(keyEncryption: .pbeSHA1TripleDES, certificateEncryption: .none, mac: .hmacSHA1)))
        #expect(accepted.contains(PKCS12.Layout(keyEncryption: .pbes2AES256, certificateEncryption: .none, mac: .hmacSHA256)))
        for layout in Self.allLayouts {
            // A MAC is required, and a plain keyBag never yields an identity.
            #expect(accepted.contains(layout) == (layout.mac != .none && layout.keyEncryption != .none), "\(layout)")
        }
    }

    @Test func wrongPasswordIsRejected() throws {
        let (key, leaf) = try Fixtures.selfSigned()
        for layout in [PKCS12.Layout.legacy, .modern] {
            let bundle = try PKCS12.make(privateKey: key, certificates: [leaf], password: "right", layout: layout)
            let status = Self.importStatus(bundle, password: "wrong")
            #expect(status == errSecAuthFailed || status == errSecPkcs12VerifyFailure, "\(layout): \(String(describing: status))")
        }
    }

    @Test func importedIdentityHasOurCertificate() throws {
        let (key, chain, _) = try Fixtures.issuedChain()
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain)
        #expect(identity.certificateDER == chain[0])
    }

    /// The known-good openssl layout decrypts our bundle (checks the App. B KDF, 3DES and the
    /// MAC independently of Security.framework).
    @Test(.timeLimit(.minutes(1)), arguments: [PKCS12.Layout.legacy, .modern])
    func opensslReadsOurBundle(layout: PKCS12.Layout) async throws {
        let (key, chain, _) = try Fixtures.issuedChain()
        let bundle = try PKCS12.make(privateKey: key, certificates: chain, password: "s3cret-Pw_", friendlyName: "spike", layout: layout)
        var arguments = ["pkcs12", "-in", "{b.p12}", "-passin", "pass:s3cret-Pw_", "-nodes", "-info"]
        if OpenSSL.isOpenSSL3, layout == .legacy { arguments.append("-legacy") }
        let result = try await OpenSSL.run(arguments, files: ["b.p12": bundle])
        if !OpenSSL.isOpenSSL3, layout == .modern {
            return   // LibreSSL has no PBES2-in-PKCS#12 support worth asserting on.
        }
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("MAC verified OK") || result.output.contains("MAC: sha"), "\(result.output)")
        let blocks = try PEM.decodeAll(result.output)
        #expect(blocks.filter { $0.label == "CERTIFICATE" }.map(\.der).sorted { $0.lexicographicallyPrecedes($1) }
                == chain.sorted { $0.lexicographicallyPrecedes($1) })
        let keyBlock = try #require(blocks.first { $0.label == "PRIVATE KEY" })
        #expect(keyBlock.der == ECKeyEncoding.pkcs8(key))
    }

    /// The reverse: an openssl `-legacy` bundle's MAC matches our KDF + HMAC-SHA1 when we
    /// recompute it from its salt and iterations.
    /// openssl reads the plain-keyBag layout that Security.framework ignores, so the bag is
    /// well formed and the rejection is Security.framework's.
    @Test(.timeLimit(.minutes(1)))
    func opensslReadsAPlainKeyBag() async throws {
        let (key, leaf) = try Fixtures.selfSigned()
        let layout = PKCS12.Layout(keyEncryption: .none, certificateEncryption: .none, mac: .hmacSHA1)
        let bundle = try PKCS12.make(privateKey: key, certificates: [leaf], password: "pw", layout: layout)
        var arguments = ["pkcs12", "-in", "{b.p12}", "-passin", "pass:pw", "-nodes"]
        if OpenSSL.isOpenSSL3 { arguments.append("-legacy") }
        let result = try await OpenSSL.run(arguments, files: ["b.p12": bundle])
        #expect(result.status == 0, "\(result.output)")
        #expect(try PEM.decodeAll(result.output).first { $0.label == "PRIVATE KEY" }?.der == ECKeyEncoding.pkcs8(key))
        #expect(Self.importStatus(bundle, password: "pw") == -1)   // TLSIdentityError.noIdentity
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["secret", "Rand0m-base64url_Pw"])
    func kdfMatchesOpenSSLMac(password: String) async throws {
        let (key, leaf) = try Fixtures.selfSigned()
        var arguments = ["pkcs12", "-export", "-inkey", "{key.pem}", "-in", "{cert.pem}", "-out", "{dir}/out.p12",
                         "-passout", "pass:\(password)", "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"]
        if OpenSSL.isOpenSSL3 { arguments.append("-legacy") }
        let result = try await OpenSSL.run(arguments, files: [
            "key.pem": Array(PEM.encode(label: "PRIVATE KEY", der: ECKeyEncoding.pkcs8(key)).utf8),
            "cert.pem": Array(PEM.encode(label: "CERTIFICATE", der: leaf).utf8),
        ])
        #expect(result.status == 0, "\(result.output)")
        let p12 = try [UInt8](Data(contentsOf: result.dir.appendingPathComponent("out.p12")))
        // PFX: version, authSafe ContentInfo, MacData.
        var reader = DERReader(p12)
        let pfx = try reader.read().children()
        let authSafeOctets = try pfx[1].children()[1].children()[0]   // [0] EXPLICIT OCTET STRING
        let macData = try pfx[2].children()
        let digest = try macData[0].children()[1].content
        let salt = Array(macData[1].content)
        let iterations = macData[2].content.reduce(0) { $0 << 8 | Int($1) }
        func mac(_ passwordBytes: [UInt8]) -> [UInt8] {
            let macKey = PKCS12.kdf(Insecure.SHA1.self, password: passwordBytes, salt: salt, id: 3, iterations: iterations, length: 20)
            return Array(HMAC<Insecure.SHA1>.authenticationCode(for: Array(authSafeOctets.content), using: SymmetricKey(data: macKey)))
        }
        let utf16 = mac(DER.bmpBytes(password) + [0, 0])
        #expect(utf16 == Array(digest))
        // Security.framework accepts openssl's bundle as before.
        #expect(Self.importStatus(p12, password: password) == nil)
    }
}

/// The end-to-end proof: a key generated in process, a certificate built with our DER code,
/// a PKCS#12 written in Swift (or no PKCS#12 at all), served by a TLS listener on loopback,
/// and the presented leaf checked by a client (#0147).
@Suite struct InMemoryIdentityHandshakeTests {
    @Test(.timeLimit(.minutes(1)))
    func selfSignedViaPKCS12() async throws {
        let (key, leaf) = try Fixtures.selfSigned()
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: [leaf])
        let presented = try await handshake(serving: identity, expectedLeaf: leaf)
        #expect(presented == [leaf])
    }

    @Test(.timeLimit(.minutes(1)), arguments: [PKCS12.Layout.legacy, .modern, PKCS12.Layout(keyEncryption: .pbeSHA1TripleDES, certificateEncryption: .none, mac: .hmacSHA1)])
    func eachAcceptedLayoutHandshakes(layout: PKCS12.Layout) async throws {
        let (key, leaf) = try Fixtures.selfSigned()
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: [leaf], layout: layout)
        #expect(try await handshake(serving: identity, expectedLeaf: leaf).first == leaf)
    }

    /// Leaf + intermediate: the listener must send both (an ACME chain needs the intermediate).
    @Test(.timeLimit(.minutes(1)))
    func chainViaPKCS12PresentsTheIntermediate() async throws {
        let (key, chain, _) = try Fixtures.issuedChain()
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain)
        #expect(try await handshake(serving: identity, expectedLeaf: chain[0]) == chain)
    }

    /// `TLSIdentity(pkcs12:)` presents the bundle's intermediates and leaves out a root
    /// (the certbot path of #0146 depends on it too). Before #0147 it presented the leaf alone.
    @Test(.timeLimit(.minutes(1)))
    func pkcs12ImportPresentsIntermediatesButNotTheRoot() async throws {
        let (key, chain, root) = try Fixtures.issuedChain()
        let bundle = try PKCS12.make(privateKey: key, certificates: chain + [root], password: "pw")
        let identity = try TLSIdentity(pkcs12: bundle, password: "pw")
        #expect(try await handshake(serving: identity, expectedLeaf: chain[0]) == chain)
    }

    /// OpenSSL 3+'s default export (PBES2/AES-256-CBC, HMAC-SHA256 MAC) imports too, on this
    /// macOS; docs/guide/tls.md still recommends the legacy flags for older systems.
    @Test(.timeLimit(.minutes(1)))
    func opensslDefaultBundleImports() async throws {
        guard OpenSSL.isOpenSSL3 else { return }
        let (key, leaf) = try Fixtures.selfSigned()
        let result = try await OpenSSL.run(
            ["pkcs12", "-export", "-inkey", "{key.pem}", "-in", "{cert.pem}", "-out", "{dir}/out.p12", "-passout", "pass:pw"],
            files: ["key.pem": Array(PEM.encode(label: "PRIVATE KEY", der: ECKeyEncoding.pkcs8(key)).utf8),
                    "cert.pem": Array(PEM.encode(label: "CERTIFICATE", der: leaf).utf8)])
        #expect(result.status == 0, "\(result.output)")
        let bundle = try [UInt8](Data(contentsOf: result.dir.appendingPathComponent("out.p12")))
        #expect(PKCS12Tests.importStatus(bundle, password: "pw") == nil)
    }

    /// An openssl-made bundle of a fullchain (leaf + intermediate) presents both as well.
    @Test(.timeLimit(.minutes(1)))
    func opensslFullchainBundlePresentsTheIntermediate() async throws {
        let (key, chain, _) = try Fixtures.issuedChain()
        var arguments = ["pkcs12", "-export", "-inkey", "{key.pem}", "-in", "{fullchain.pem}", "-out", "{dir}/out.p12",
                         "-passout", "pass:pw", "-keypbe", "PBE-SHA1-3DES", "-certpbe", "PBE-SHA1-3DES", "-macalg", "sha1"]
        if OpenSSL.isOpenSSL3 { arguments.append("-legacy") }
        let result = try await OpenSSL.run(arguments, files: [
            "key.pem": Array(PEM.encode(label: "PRIVATE KEY", der: ECKeyEncoding.pkcs8(key)).utf8),
            "fullchain.pem": Array(chain.map { PEM.encode(label: "CERTIFICATE", der: $0) }.joined().utf8),
        ])
        #expect(result.status == 0, "\(result.output)")
        let bundle = try [UInt8](Data(contentsOf: result.dir.appendingPathComponent("out.p12")))
        let identity = try TLSIdentity(pkcs12: bundle, password: "pw")
        #expect(try await handshake(serving: identity, expectedLeaf: chain[0]) == chain)
    }

    @Test(.timeLimit(.minutes(1)))
    func directSecIdentityCreate() async throws {
        let (key, chain, _) = try Fixtures.issuedChain()
        let identity = try InMemoryIdentity.direct(privateKey: key, chain: chain)
        #expect(identity.certificateDER == chain[0])
        #expect(try await handshake(serving: identity, expectedLeaf: chain[0]) == chain)
    }

    @Test func directRejectsAMismatchedKey() throws {
        let (_, leaf) = try Fixtures.selfSigned()
        #expect(throws: InMemoryIdentity.Failure.self) {
            _ = try InMemoryIdentity.secIdentity(privateKey: P256.Signing.PrivateKey(), leaf: leaf)
        }
    }

    /// RSA-2048: openssl makes the key and certificate (no RSA code in the ACME target), our
    /// writer makes the PKCS#12, and the identity handshakes.
    @Test(.timeLimit(.minutes(1)))
    func rsa2048ViaPKCS12() async throws {
        let result = try await OpenSSL.run([
            "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "{dir}/key.pem", "-out", "{dir}/cert.pem",
            "-days", "2", "-subj", "/CN=localhost",
        ])
        #expect(result.status == 0, "\(result.output)")
        var keyText = try String(contentsOf: result.dir.appendingPathComponent("key.pem"), encoding: .utf8)
        if !keyText.contains("BEGIN PRIVATE KEY") {
            // LibreSSL writes PKCS#1; convert to PKCS#8 for the key bag.
            let converted = try await OpenSSL.run(["pkcs8", "-topk8", "-nocrypt", "-in", "{k.pem}"], files: ["k.pem": Array(keyText.utf8)])
            keyText = converted.output
        }
        let pkcs8 = try #require(try PEM.decodeAll(keyText).first { $0.label == "PRIVATE KEY" }).der
        let leaf = try #require(try PEM.certificates(in: String(contentsOf: result.dir.appendingPathComponent("cert.pem"), encoding: .utf8)).first)
        for layout in [PKCS12.Layout.legacy, .modern] {
            let bundle = try PKCS12.make(privateKeyPKCS8: pkcs8, certificates: [leaf], password: "rsa", layout: layout)
            let identity = try TLSIdentity(pkcs12: bundle, password: "rsa")
            #expect(try await handshake(serving: identity, expectedLeaf: leaf) == [leaf])
        }
    }

    /// The swap path #0151 will use: a store serving the old test identity is replaced with an
    /// in-memory one, and the next handshake presents it.
    @Test(.timeLimit(.minutes(1)))
    func inMemoryIdentitySwapsIntoTheStore() async throws {
        let (placeholderKey, placeholder) = try Fixtures.selfSigned()
        let store = TLSIdentityStore(try InMemoryIdentity.viaPKCS12(privateKey: placeholderKey, chain: [placeholder]))
        let tls = TLSConfiguration(identityStore: store)
        #expect(try await handshake(tls: tls, expectedLeaf: placeholder) == [placeholder])
        let (key, chain, _) = try Fixtures.issuedChain()
        store.replace(with: try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain))
        #expect(try await handshake(tls: tls, expectedLeaf: chain[0]) == chain)
    }
}

/// Cost of building an identity, printed for docs/spikes/acme-spike.md. Not a gate: it runs
/// once per issued or renewed certificate.
@Suite struct InMemoryIdentityCostTests {
    @Test func buildCost() throws {
        let (key, chain, _) = try Fixtures.issuedChain()
        func median(_ body: () throws -> Void) rethrows -> Duration {
            var samples: [Duration] = []
            for _ in 0..<15 { samples.append(try ContinuousClock().measure(body)) }
            return samples.sorted()[samples.count / 2]
        }
        let write = try median { _ = try PKCS12.make(privateKey: key, certificates: chain, password: "pw") }
        let legacy = try median { _ = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain, layout: .legacy) }
        let modern = try median { _ = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain, layout: .modern) }
        let direct = try median { _ = try InMemoryIdentity.direct(privateKey: key, chain: chain) }
        let csr = try median { _ = try CSR.make(key: key, names: Fixtures.names) }
        print("identity cost (median of 15): PKCS12.make legacy \(write), viaPKCS12 legacy \(legacy), modern \(modern), direct \(direct), CSR \(csr)")
        #expect(legacy < .seconds(1))
    }
}
#endif
