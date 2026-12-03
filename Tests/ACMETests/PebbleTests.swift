#if canImport(Security) // Security.framework (PKCS#12 import, trust evaluation): macOS only (#0165)
@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import HTTP1
import HTTPCore
import HTTPTestSupport
import NetworkTransport
#if canImport(Security)
import Security
#endif
import Synchronization
import Testing

// #0148: the ACME client, the HTTP-01 responder, the certificate manager and the `photon`
// binary against Pebble, Let's Encrypt's test CA, on loopback. Pebble validates HTTP-01 with
// a real GET to the server under test (its `httpPort` is that server's port), so these are
// the deferred Pebble criteria of #0149–#0152. Skipped when Pebble is not installed.

/// An HTTP/1.1 server on 127.0.0.1 (port 0) whose chain is the challenge middleware and a
/// teapot: what Pebble validates against.
struct ChallengeServer {
    let challenges = HTTP01ChallengeStore()
    let listener: TCPListener
    let port: UInt16

    init() async throws {
        listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0))
        port = try await listener.start()
    }

    /// Serves while `body` runs, then closes the listener.
    func serving<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        let handler = MiddlewareBuilder.build { ACMEChallengeMiddleware(store: challenges); Teapot() }
        let listener = listener
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withThrowingDiscardingTaskGroup { connections in
                    for try await connection in listener.connections {
                        connections.addTask {
                            await HTTP1().run(connection, handler: handler, context: ConnectionContext(info: connection.info))
                        }
                    }
                }
            }
            defer { group.cancelAll() }
            let result = try await body()
            await listener.close()
            return result
        }
    }
}

/// Counts what a transport sends and how often Pebble answers `badNonce`.
final class CountingTransport: ACMETransport {
    struct Counts { var requests = 0; var badNonces = 0 }
    let inner: any ACMETransport
    let counts = Mutex(Counts())

    init(_ inner: any ACMETransport) { self.inner = inner }

    func send(_ request: ACMEHTTPRequest) async throws -> ACMEHTTPResponse {
        let response = try await inner.send(request)
        let badNonce = response.status == 400 && String(decoding: response.body, as: UTF8.self).contains("badNonce")
        counts.withLock { $0.requests += 1; if badNonce { $0.badNonces += 1 } }
        return response
    }
}

enum PebbleChecks {
    static var fast: ACMEClient.Options {
        var options = ACMEClient.Options()
        options.pollInterval = .milliseconds(100)
        options.maxPollAttempts = 200
        return options
    }

    static func options(httpPort: UInt16 = 0, _ edit: (inout Pebble.Options) -> Void = { _ in }) -> Pebble.Options {
        var options = Pebble.Options()
        options.httpPort = httpPort
        edit(&options)
        return options
    }

    static func transport(_ pebble: Pebble) -> URLSessionACMETransport {
        URLSessionACMETransport(anchors: [pebble.httpsCertificateAuthorityDER], timeout: .seconds(10))
    }

    /// Verifies `chain` (leaf first) up to `root` in process with the basic X.509 policy.
    static func verify(_ chain: [[UInt8]], root: [UInt8]) -> Bool {
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
        guard certificates.count == chain.count, let anchor = SecCertificateCreateWithData(nil, Data(root) as CFData) else { return false }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust,
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess else { return false }
        return SecTrustEvaluateWithError(trust, nil)
    }

    /// The process with `pid` is gone (reaped or never existed).
    static func isGone(_ pid: Int32) -> Bool {
        kill(pid, 0) != 0
    }
}

@Suite(.enabled(if: Pebble.isInstalled, "\(Pebble.skipMessage)"))
struct PebbleTests {
    /// The harness: directory, both roots, an account over `URLSession`, and no process left
    /// after `stop()`.
    @Test(.timeLimit(.minutes(1)))
    func directoryAndAccount() async throws {
        let pebble = try await Pebble.start()
        let pids = pebble.processIDs
        do {
            #expect(pebble.directoryURL.hasPrefix("https://127.0.0.1:"))
            let root = try CertificateInfo(der: pebble.issuingRootDER)
            #expect(root.issuer.contains("Pebble Root CA"), "\(root.issuer)")
            #expect(try CertificateInfo(der: pebble.httpsCertificateAuthorityDER).issuer.contains("minica"))

            let client = ACMEClient(directory: ACMEDirectoryURL(pebble.directoryURL), accountKey: P256.Signing.PrivateKey(),
                                    transport: PebbleChecks.transport(pebble), options: PebbleChecks.fast)
            let directory = try await client.directory()
            #expect(directory.newAccount.hasPrefix("https://127.0.0.1:"))
            #expect(directory.renewalInfo != nil)
            let account = try await client.register(contact: ["mailto:ops@pebble.test"], termsOfServiceAgreed: true)
            #expect(account.status == .valid)
            #expect(client.accountURL?.hasPrefix("https://127.0.0.1:") == true)
            // The same key finds the same account.
            let again = ACMEClient(directory: ACMEDirectoryURL(pebble.directoryURL), accountKey: client.accountKey,
                                   transport: PebbleChecks.transport(pebble), options: PebbleChecks.fast)
            _ = try await again.lookupAccount()
            #expect(again.accountURL == client.accountURL)
        } catch {
            await pebble.stop()
            throw error
        }
        await pebble.stop()
        #expect(pids.allSatisfy(PebbleChecks.isGone), "\(pids)")
        #expect(!FileManager.default.fileExists(atPath: pebble.folder.path))
    }

    /// #0149 + #0150: `ACMEClient` orders two names; Pebble validates both HTTP-01 challenges
    /// against `ACMEChallengeMiddleware` on a port-0 server; the chain verifies to Pebble's
    /// issuing root and the leaf holds the certificate key.
    @Test(.timeLimit(.minutes(1)))
    func clientIssuesThroughTheChallengeMiddleware() async throws {
        let server = try await ChallengeServer()
        try await server.serving {
            try await Pebble.run(PebbleChecks.options(httpPort: server.port)) { pebble in
                let client = ACMEClient(directory: ACMEDirectoryURL(pebble.directoryURL), accountKey: P256.Signing.PrivateKey(),
                                        transport: PebbleChecks.transport(pebble), options: PebbleChecks.fast)
                _ = try await client.register(termsOfServiceAgreed: true)
                let key = P256.Signing.PrivateKey()
                let chain = try await client.issue(names: ["a.pebble.test", "b.pebble.test"], certificateKey: key,
                                                   responder: ACMEChallengeMiddleware(store: server.challenges))
                #expect(chain.certificates.count >= 2)
                let leaf = try CertificateInfo(der: chain.certificates[0])
                #expect(Set(leaf.names) == ["a.pebble.test", "b.pebble.test"])
                #expect(leaf.subjectPublicKeyInfo == [UInt8](key.publicKey.derRepresentation))
                #expect(leaf.issuer.contains("Pebble Intermediate"), "\(leaf.issuer)")
                #expect(PebbleChecks.verify(chain.certificates, root: pebble.issuingRootDER))
                // Pebble fetched both tokens from our port (three times each: it validates from
                // several "perspectives"), and they were removed after.
                for name in ["a.pebble.test", "b.pebble.test"] {
                    #expect(pebble.log.contains("Attempting to validate w/ HTTP: http://\(name):\(server.port)/.well-known/acme-challenge/"),
                            "\(pebble.log)")
                }
                #expect(server.challenges.tokens.isEmpty)
            }
        }
    }

    /// #0150: a served value that is not the key authorization fails the order at a real CA,
    /// and the token is cleaned up.
    @Test(.timeLimit(.minutes(1)))
    func wrongKeyAuthorizationIsRejected() async throws {
        let server = try await ChallengeServer()
        try await server.serving {
            try await Pebble.run(PebbleChecks.options(httpPort: server.port)) { pebble in
                let client = ACMEClient(directory: ACMEDirectoryURL(pebble.directoryURL), accountKey: P256.Signing.PrivateKey(),
                                        transport: PebbleChecks.transport(pebble), options: PebbleChecks.fast)
                _ = try await client.register(termsOfServiceAgreed: true)
                do {
                    _ = try await client.issue(names: ["bad.pebble.test"], certificateKey: P256.Signing.PrivateKey(),
                                               responder: HTTP01EndToEndTests.Corrupting(store: server.challenges))
                    Issue.record("issued with a wrong key authorization")
                } catch ACMEError.authorizationFailed(let identifier, let status, let problem) {
                    #expect(identifier.value == "bad.pebble.test")
                    #expect(status == .invalid)
                    #expect(problem?.kind == .unauthorized, "\(String(describing: problem))")
                }
                #expect(server.challenges.tokens.isEmpty)
            }
        }
    }

    /// #0149: with Pebble rejecting half of all good nonces, every `badNonce` is retried with
    /// the fresh nonce and the order still completes.
    @Test(.timeLimit(.minutes(1)))
    func badNonceIsRetried() async throws {
        let server = try await ChallengeServer()
        try await server.serving {
            try await Pebble.run(PebbleChecks.options(httpPort: server.port) { $0.nonceRejectPercent = 50 }) { pebble in
                var options = PebbleChecks.fast
                options.maxBadNonceRetries = 20
                let transport = CountingTransport(PebbleChecks.transport(pebble))
                let client = ACMEClient(directory: ACMEDirectoryURL(pebble.directoryURL), accountKey: P256.Signing.PrivateKey(),
                                        transport: transport, options: options)
                _ = try await client.register(termsOfServiceAgreed: true)
                let chain = try await client.issue(names: ["nonce.pebble.test"], certificateKey: P256.Signing.PrivateKey(),
                                                   responder: server.challenges)
                #expect(try CertificateInfo(der: chain.certificates[0]).names == ["nonce.pebble.test"])
                let counts = transport.counts.withLock { $0 }
                #expect(counts.badNonces > 0, "\(counts.requests) requests, no badNonce at 50%")
            }
        }
    }

    /// #0151: the manager issues from Pebble, takes Pebble's renewalInfo window for a short
    /// (20 s) certificate, renews inside it with `replaces` (Pebble logs the replacement),
    /// swaps the identity a new TLS handshake sees, and a new manager on the same folder
    /// serves the stored certificate without ordering.
    @Test(.timeLimit(.minutes(1)))
    func managerIssuesAndRenewsWithRenewalInfo() async throws {
        let server = try await ChallengeServer()
        let state = FileManager.default.temporaryDirectory.appending(path: "sws-pebble-manager-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: state) }
        try await server.serving {
            try await Pebble.run(PebbleChecks.options(httpPort: server.port) { $0.validity = 20 }) { pebble in
                var configuration = ACMECertificateManager.Configuration(
                    names: ["m.pebble.test"], directory: ACMEDirectoryURL(pebble.directoryURL), stateDirectory: state.path)
                configuration.termsOfServiceAgreed = true
                configuration.contact = ["mailto:ops@pebble.test"]
                configuration.clientOptions = PebbleChecks.fast
                let logs = LogLines()
                let manager = try ACMECertificateManager(configuration: configuration, responder: server.challenges,
                                                         transport: PebbleChecks.transport(pebble),
                                                         log: { line in logs.lines.withLock { $0.append(line) } })
                #expect(manager.status.isPlaceholder)
                let served = try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await manager.run() }
                    defer { group.cancelAll() }
                    await manager.certificateReady()
                    let first = manager.identityStore.identity.certificateDER
                    let firstInfo = try CertificateInfo(der: first)
                    #expect(firstInfo.names == ["m.pebble.test"])
                    #expect(firstInfo.issuer.contains("Pebble Intermediate"))
                    #expect(firstInfo.notAfter.timeIntervalSince(firstInfo.notBefore) < 30)
                    // Pebble's renewalInfo window is the whole short lifetime.
                    try await waitUntil("the renewalInfo window", seconds: 10) { manager.status.renewalWindowStart != nil }
                    #expect(manager.status.renewalBasis == "inside the CA's renewal window", "\(logs.lines.withLock { $0 })")
                    try await waitUntil("the renewal", seconds: 40) { manager.identityStore.identity.certificateDER != first }
                    let renewed = manager.identityStore.identity.certificateDER
                    #expect(try CertificateInfo(der: renewed).serial != firstInfo.serial)
                    #expect(pebble.log.contains("is a replacement of"), "\(pebble.log)")
                    #expect(logs.lines.withLock { $0 }.contains { $0.contains("renewed, expires") }, "\(logs.lines.withLock { $0 })")
                    // A fresh handshake sees the renewed leaf.
                    let presented = try await handshake(tls: TLSConfiguration(identityStore: manager.identityStore), expectedLeaf: renewed)
                    #expect(presented.first == renewed)
                    return renewed
                }
                // Restart: the stored certificate serves at once; nothing is ordered.
                let orders = pebble.log.components(separatedBy: "There are now").count
                let restarted = try ACMECertificateManager(configuration: configuration, responder: server.challenges,
                                                           transport: PebbleChecks.transport(pebble), log: { _ in })
                #expect(!restarted.status.isPlaceholder)
                #expect(restarted.identityStore.identity.certificateDER == served)
                #expect(pebble.log.components(separatedBy: "There are now").count == orders)
            }
        }
    }

    /// #0151 without ARI: renewal when one third of a 12 s lifetime remains.
    @Test(.timeLimit(.minutes(1)))
    func managerRenewsAtOneThirdWithoutRenewalInfo() async throws {
        let server = try await ChallengeServer()
        let state = FileManager.default.temporaryDirectory.appending(path: "sws-pebble-third-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: state) }
        try await server.serving {
            try await Pebble.run(PebbleChecks.options(httpPort: server.port) { $0.validity = 12 }) { pebble in
                var configuration = ACMECertificateManager.Configuration(
                    names: ["third.pebble.test"], directory: ACMEDirectoryURL(pebble.directoryURL), stateDirectory: state.path)
                configuration.termsOfServiceAgreed = true
                configuration.useRenewalInfo = false
                configuration.clientOptions = PebbleChecks.fast
                let manager = try ACMECertificateManager(configuration: configuration, responder: server.challenges,
                                                         transport: PebbleChecks.transport(pebble), log: { _ in })
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await manager.run() }
                    defer { group.cancelAll() }
                    await manager.certificateReady()
                    let first = try CertificateInfo(der: manager.identityStore.identity.certificateDER)
                    try await waitUntil("the plan", seconds: 10) { manager.status.nextRenewal != nil }
                    let status = manager.status
                    #expect(status.renewalBasis == "one third of the lifetime remaining")
                    let lifetime = first.notAfter.timeIntervalSince(first.notBefore)
                    let planned = try #require(status.nextRenewal).timeIntervalSince(first.notBefore)
                    #expect(planned <= lifetime * 2 / 3 + 1 && planned >= lifetime * 0.6 - 1, "planned \(planned) of \(lifetime)")
                    try await waitUntil("the renewal", seconds: 30) {
                        (try? CertificateInfo(der: manager.identityStore.identity.certificateDER).serial) != first.serial
                    }
                    #expect(!pebble.log.contains("is a replacement of"))
                }
            }
        }
    }
}

/// Polls `condition` every 20 ms for up to `seconds` (real time).
func waitUntil(_ what: String, seconds: Int, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw ChildProcess.Failure.timedOut(what) }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// #0152 against Pebble: the shipped `photon` binary with `tls.acme` pointed at Pebble
/// (`caCertificates`: Pebble's HTTPS root) gets a certificate through HTTP-01 on its own
/// cleartext port, serves it on HTTPS, and renews it with `photon cert renew --force`.
@Suite(.serialized, .enabled(if: Pebble.isInstalled, "\(Pebble.skipMessage)"))
struct PhotonPebbleTests {
    @Test(.timeLimit(.minutes(1)))
    func photonIssuesAndRenewsFromPebble() async throws {
        // Pebble needs the cleartext port before photon starts: reserve one.
        let port = try Pebble.freeLoopbackPorts(1)[0]
        let process = PhotonACMEProcessTests()
        let temp = FileManager.default.temporaryDirectory.appending(path: "sws-pebble-photon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        // Retry-After on polls (seconds or HTTP-date, at random) exercises that path too.
        try await Pebble.run(PebbleChecks.options(httpPort: port) { $0.retryAfterAuthorization = 1; $0.retryAfterOrder = 1 }) { pebble in
            try FileManager.default.createDirectory(at: temp.appending(path: "Public"), withIntermediateDirectories: true)
            try Data("site\n".utf8).write(to: temp.appending(path: "Public/index.html"))
            try Data(pebble.httpsCertificateAuthorityPEM.utf8).write(to: temp.appending(path: "pebble-ca.pem"))
            let config = temp.appending(path: "http-config.json")
            try Data(#"""
            {"port": \#(port), "host": "127.0.0.1", "root": "Public", "reload": false,
             "tls": {"port": 0, "acme": {"email": "ops@pebble.test", "domains": ["p.pebble.test", "q.pebble.test"],
                     "directory": "\#(pebble.directoryURL)", "agreeToTerms": true, "caCertificates": "pebble-ca.pem"}}}
            """#.utf8).write(to: config)
            let statusFile = temp.appending(path: "run/status.json")

            let server = try ChildProcess(executable: try PhotonACMEProcessTests.binary(), arguments: ["--config", config.path])
            defer { server.kill() }
            let tlsPort: UInt16 = try await server.waitForLine { line in
                guard line.hasPrefix("listening "), line.hasSuffix(" (https)") else { return nil }
                let address = line.dropFirst("listening ".count).dropLast(" (https)".count)
                return address.lastIndex(of: ":").flatMap { UInt16(address[address.index(after: $0)...]) }
            }
            try await process.waitFor("the first certificate", seconds: 30) {
                process.certificate(statusFile)?["isPlaceholder"] as? Bool == false
            }
            let first = try #require(process.certificate(statusFile))
            #expect(first["certificateNames"] as? [String] == ["p.pebble.test", "q.pebble.test"])
            #expect((first["issuer"] as? String)?.contains("Pebble Intermediate") == true, "\(first)")
            let leaf = try await PhotonACMEProcessTests.presentedLeaf(port: tlsPort)
            #expect(try PhotonACMEProcessTests.names(of: leaf) == ["p.pebble.test", "q.pebble.test"])
            #expect(try CertificateInfo(der: leaf).issuer.contains("Pebble Intermediate"))
            #expect(pebble.log.contains("http://p.pebble.test:\(port)/.well-known/acme-challenge/"), "\(pebble.log)")

            var output = try await process.photon(["cert", "renew", "--force", "--config", config.path])
            #expect(output.status == 0, "\(output.stdout)\(output.stderr)")
            #expect(output.stdout.contains("renewed: certificate for p.pebble.test,q.pebble.test renewed"), "\(output.stdout)")
            let renewed = try #require(process.certificate(statusFile))
            #expect(renewed["serial"] as? String != first["serial"] as? String)
            // Pebble serves renewalInfo, so the renewal names the certificate it replaces.
            #expect(pebble.log.contains("is a replacement of"), "\(pebble.log)")
            #expect(try await PhotonACMEProcessTests.presentedLeaf(port: tlsPort) != leaf)

            output = try await process.photon(["cert", "status", "--config", config.path])
            #expect(output.stdout.contains("directory: \(pebble.directoryURL)"), "\(output.stdout)")
            #expect(output.stdout.contains("last error: none"), "\(output.stdout)")

            server.signal(SIGINT)
            #expect(try await server.waitForExit(timeout: .seconds(15)) == 0, "\(server.stderr)")
        }
    }
}
#endif
