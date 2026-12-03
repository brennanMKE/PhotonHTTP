@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import HTTP1
import HTTPCore
import HTTPTestSupport
#if canImport(Network)
import Network
#endif
import NetworkTransport
import Synchronization
import Testing

/// ``FakeACMEServer`` over HTTPS on 127.0.0.1 (port 0), so the shipped `photon` binary can
/// order from it like from Let's Encrypt (#0152). The TLS certificate is for `127.0.0.1` from
/// a test root that the server under test trusts through `tls.acme.caCertificates`.
final class LoopbackACMEServer: Sendable {
    #if canImport(Network)
    let listener: TCPListener
    #else
    let listener: TLSSocketListener   // Linux (#0165): OpenSSL over epoll
    #endif
    let port: UInt16
    let fake: FakeACMEServer
    /// The root to trust, PEM.
    let rootPEM: String
    /// The cleartext port of the server under test, once known.
    let photonPort = PortBox()
    let fetches = FetchLog()

    struct Bridge: HTTPHandler {
        let fake: FakeACMEServer
        let base: String

        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            let method: ACMEHTTPRequest.Method
            switch "\(request.method)" {
            case "GET": method = .get
            case "HEAD": method = .head
            case "POST": method = .post
            default: return HTTPResponse(status: HTTPStatus(code: 405))
            }
            var headers: [String: String] = [:]
            for index in 0..<request.headers.count {
                let name = request.headers.nameString(at: index)
                let canonical = ["content-type": "Content-Type", "user-agent": "User-Agent", "accept": "Accept"][name.lowercased()] ?? name
                headers[canonical] = request.headers.valueString(at: index)
            }
            let body = try await request.body.collect(upTo: 1 << 20)
            let bytes = body.withSpan(of: body.readableView) { span in
                var bytes: [UInt8] = []
                for i in span.indices { bytes.append(span[i]) }
                return bytes
            }
            let response = try await fake.send(ACMEHTTPRequest(method: method, url: base + request.string(of: request.path),
                                                               headers: headers, body: bytes))
            var fields = HTTPFields()
            for (name, value) in response.headers where name != "content-length" {
                fields.append(name: name, value: value)
            }
            // Poll at once: the client otherwise waits 2 s per poll.
            if response.status < 400, response.headers["retry-after"] == nil { fields.append(name: "Retry-After", value: "0") }
            return HTTPResponse(status: HTTPStatus(code: response.status), headers: fields,
                                body: method == .head || response.body.isEmpty ? .empty : .bytes(ByteBuffer(bytes: response.body)))
        }
    }

    init() async throws {
        let (key, chain, root) = try Fixtures.issuedChain()
        rootPEM = PEM.encode(label: "CERTIFICATE", der: root)
        let identity = try InMemoryIdentity.viaPKCS12(privateKey: key, chain: chain)
        #if canImport(Network)
        listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0), tls: TLSConfiguration(identity: identity))
        #else
        listener = try TLSSocketListener(configuration: .init(host: "127.0.0.1", port: 0), tls: TLSConfiguration(identity: identity))
        #endif
        port = try await listener.start()
        let photonPort = self.photonPort
        let fetches = self.fetches
        var faults = FakeACMEServer.Faults()
        faults.issueForCSR = true
        faults.pendingPolls = 0
        faults.processingPolls = 0
        faults.validity = 30 * 86_400
        // HTTP-01 the way a CA validates: GET on the server's cleartext port, Host the name.
        fake = try FakeACMEServer(faults: faults, base: "https://127.0.0.1:\(port)", fetch: { identifier, token in
            await HTTP01EndToEndTests.fetch(port: photonPort.value.withLock { $0 }, host: identifier.value,
                                            path: "/.well-known/acme-challenge/\(token)", log: fetches)
        })
    }

    var directory: String { "https://127.0.0.1:\(port)/directory" }

    /// Serves until cancelled.
    func serve() async throws {
        let handler = Bridge(fake: fake, base: "https://127.0.0.1:\(port)")
        #if !canImport(Network)
        try await serveTLS(listener, handler: handler)
        #else
        try await withThrowingDiscardingTaskGroup { group in
            for try await connection in listener.connections {
                group.addTask {
                    await HTTP1().run(connection, handler: handler, context: ConnectionContext(info: connection.info))
                }
            }
        }
        #endif
    }
}

final class PortBox: Sendable {
    let value = Mutex<UInt16>(0)
}

/// #0152 end to end: the `photon` binary with `tls.acme` on 127.0.0.1 port 0 (cleartext and
/// TLS) gets a certificate from the loopback fake CA through HTTP-01 on its own cleartext
/// port, serves it on HTTPS, reports it through `photon status` / `photon cert status`,
/// renews it with `photon cert renew --force`, redirects cleartext requests, and orders again
/// when a reload adds a name. No outbound network, no keychain; the server is killed on every
/// path. Pebble (#0148) is not installed.
@Suite(.serialized) struct PhotonACMEProcessTests {
    #if os(Linux)
    static let isLinux = true
    #else
    static let isLinux = false
    #endif

    static var packageRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    static func binary() throws -> URL {
        var candidates: [URL] = []
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            candidates.append(bundle.bundleURL.deletingLastPathComponent().appending(path: "photon"))
        }
        candidates.append(packageRoot.appending(path: ".build/debug/photon"))
        guard let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ChildProcess.Failure.executableNotFound(candidates.map(\.path))
        }
        return found
    }

    func photon(_ arguments: [String]) async throws -> ChildProcess.Output {
        try await ChildProcess.run(try Self.binary(), arguments, timeout: .seconds(40))
    }

    func curl(_ arguments: [String]) async throws -> String {
        try await ChildProcess.run(URL(fileURLWithPath: "/usr/bin/curl"), ["-sS", "--max-time", "10"] + arguments,
                                   timeout: .seconds(20), mergeStandardError: true).stdout
    }

    func status(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func certificate(_ url: URL) -> [String: Any]? { status(url)?["certificate"] as? [String: Any] }

    func waitFor(_ what: String, seconds: Int = 20, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ChildProcess.Failure.timedOut(what) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The leaf the server presents on `port` (any chain accepted: the test compares it).
    static func presentedLeaf(port: UInt16) async throws -> [UInt8] {
        #if !canImport(Network)
        return try await OpenSSLTest.presentedChain(port: port).first ?? []
        #else
        let presented = Mutex<[UInt8]>([])
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { metadata, _, complete in
            var leaf: [UInt8]?
            _ = sec_protocol_metadata_access_peer_certificate_chain(metadata) { certificate in
                if leaf == nil {
                    let ref = sec_certificate_copy_ref(certificate).takeRetainedValue()
                    leaf = [UInt8](SecCertificateCopyData(ref) as Data)
                }
            }
            presented.withLock { $0 = leaf ?? [] }
            complete(true)
        }, DispatchQueue.global())
        let connection = NWConnection(to: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!),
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
        try outcome.get()
        return presented.withLock { $0 }
        #endif
    }

    static func names(of leaf: [UInt8]) throws -> [String] {
        try CertificateInfo(der: leaf).names
    }

    @Test(.timeLimit(.minutes(1)))
    func issuesServesRenewsRedirectsAndReorders() async throws {
        let ca = try await LoopbackACMEServer()
        let temp = FileManager.default.temporaryDirectory.appending(path: "sws-acme-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp.appending(path: "Public"), withIntermediateDirectories: true)
        try Data("site\n".utf8).write(to: temp.appending(path: "Public/index.html"))
        try Data(ca.rootPEM.utf8).write(to: temp.appending(path: "ca.pem"))
        let config = temp.appending(path: "http-config.json")
        func write(domains: [String]) throws {
            let list = domains.map { "\"\($0)\"" }.joined(separator: ", ")
            try Data(#"""
            {"port": 0, "root": "Public", "reload": false,
             "tls": {"port": 0, "acme": {"email": "ops@a.test", "domains": [\#(list)], "directory": "\#(ca.directory)",
                     "agreeToTerms": true, "caCertificates": "ca.pem", "redirectHTTP": 8443}}}
            """#.utf8).write(to: config)
        }
        try write(domains: ["a.test", "b.test"])
        let statusFile = temp.appending(path: "run/status.json")

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await ca.serve() }
            defer { group.cancelAll() }

            let check = try await photon(["check", "--config", config.path])
            #expect(check.status == 0, "\(check.stdout)\(check.stderr)")
            #expect(check.stdout.contains("acme: certificate for a.test, b.test from \(ca.directory)"), "\(check.stdout)")

            let server = try ChildProcess(executable: try Self.binary(), arguments: ["--config", config.path])
            defer { server.kill() }
            let port: UInt16 = try await server.waitForLine { line in
                guard line.hasPrefix("listening "), !line.hasSuffix(")"), let colon = line.lastIndex(of: ":") else { return nil }
                return UInt16(line[line.index(after: colon)...])
            }
            ca.photonPort.value.withLock { $0 = port }
            let tlsPort: UInt16 = try await server.waitForLine { line in
                guard line.hasPrefix("listening "), line.hasSuffix(" (https)") else { return nil }
                let address = line.dropFirst("listening ".count).dropLast(" (https)".count)
                return address.lastIndex(of: ":").flatMap { UInt16(address[address.index(after: $0)...]) }
            }

            // The first order runs in the background; HTTPS serves the placeholder meanwhile.
            try await waitFor("the first certificate") { certificate(statusFile)?["isPlaceholder"] as? Bool == false }
            let first = try #require(certificate(statusFile))
            #expect(first["certificateNames"] as? [String] == ["a.test", "b.test"])
            #expect(first["issuer"] as? String == "Fake ACME Intermediate")
            let fetched = ca.fetches.lines.withLock { $0 }
            #expect(fetched.count == 2 && fetched.allSatisfy { $0.hasPrefix("200 ") }, "\(fetched)")
            #expect(try Self.names(of: try await Self.presentedLeaf(port: tlsPort)) == ["a.test", "b.test"])

            // State: folder 0700, files 0600, inside the config's folder.
            let state = temp.appending(path: "acme")
            #expect((try FileManager.default.attributesOfItem(atPath: state.path)[.posixPermissions] as? Int) == 0o700)
            #expect((try FileManager.default.attributesOfItem(atPath: state.appending(path: "certificate.pem").path)[.posixPermissions] as? Int) == 0o600)

            var output = try await photon(["status", "--config", config.path])
            #expect(output.status == 0)
            #expect(output.stdout.contains("certificate: a.test,b.test from Fake ACME Intermediate, expires "), "\(output.stdout)")
            output = try await photon(["cert", "status", "--config", config.path])
            #expect(output.status == 0, "\(output.stderr)")
            for line in ["names: a.test, b.test", "certificate: a.test, b.test", "issuer: Fake ACME Intermediate",
                         "next renewal: ", "last error: none", "directory: \(ca.directory)"] {
                #expect(output.stdout.contains(line), "\(line) in \(output.stdout)")
            }

            // Cleartext: challenges answer 404 when unknown; everything else redirects.
            var response = try await curl(["-i", "-H", "Host: a.test", "http://127.0.0.1:\(port)/page?x=1"])
            #expect(response.hasPrefix("HTTP/1.1 308"), "\(response)")
            #expect(response.lowercased().contains("location: https://a.test:8443/page?x=1"), "\(response)")
            response = try await curl(["-i", "-H", "Host: a.test", "http://127.0.0.1:\(port)/.well-known/acme-challenge/unknown"])
            #expect(response.hasPrefix("HTTP/1.1 404"), "\(response)")

            // Not due: nothing happens; --force: a new certificate.
            let serial = first["serial"] as? String
            output = try await photon(["cert", "renew", "--config", config.path])
            #expect(output.status == 0, "\(output.stdout)\(output.stderr)")
            #expect(output.stdout.contains("not due: next renewal"), "\(output.stdout)")
            output = try await photon(["cert", "renew", "--force", "--config", config.path])
            #expect(output.status == 0, "\(output.stdout)\(output.stderr)")
            #expect(output.stdout.contains("renewed: certificate for a.test,b.test renewed"), "\(output.stdout)")
            let renewed = try #require(certificate(statusFile))
            #expect(renewed["serial"] as? String != serial)
            #expect(ca.fake.newOrderCount == 2)

            // A reload that adds a name orders again; the current certificate serves meanwhile.
            try write(domains: ["a.test", "b.test", "c.test"])
            output = try await photon(["check", "--config", config.path])
            #expect(output.stdout.contains("can hot-reload: tls.acme changed"), "\(output.stdout)")
            output = try await photon(["reload", "--config", config.path])
            #expect(output.status == 0, "\(output.stdout)\(output.stderr)")
            #expect(output.stdout.contains("changed: tls.acme"), "\(output.stdout)")
            try await waitFor("the certificate with c.test") {
                (certificate(statusFile)?["certificateNames"] as? [String]) == ["a.test", "b.test", "c.test"]
            }
            #expect(ca.fake.newOrderCount == 3)
            #expect(try Self.names(of: try await Self.presentedLeaf(port: tlsPort)) == ["a.test", "b.test", "c.test"])
            #expect(server.stderr.contains("acme: certificate for a.test,b.test,c.test issued"), "\(server.stderr)")

            server.signal(SIGINT)
            #expect(try await server.waitForExit(timeout: .seconds(15)) == 0, "\(server.stderr)")
            await ca.listener.close()
        }
    }

    /// `photon check` prints why a `tls.acme` block is invalid and exits 1; the server does not
    /// start with it either. Nothing here reaches a network.
    @Test(.timeLimit(.minutes(1)), arguments: [
        (#""identity": "a.p12", "password": "x", "acme": {"agreeToTerms": true, "domains": ["a.example"]}"#,
         #""tls" has both "acme" and "identity""#),
        (#""acme": {"domains": ["a.example"]}"#, #""tls.acme.agreeToTerms" must be true"#),
        (#""acme": {"agreeToTerms": true}"#, #""tls.acme.domains" is not set and "hosts" names no site"#),
        (#""acme": {"agreeToTerms": true, "domains": ["*.a.example"]}"#, "HTTP-01 cannot validate wildcards"),
        (#""acme": {"agreeToTerms": true, "domains": ["a.example"], "directory": "staging"}"#, #""tls.acme.directory" must be "letsencrypt""#),
        (#""acme": {"agreeToTerms": true, "domains": ["a.example"], "caCertificates": "missing.pem"}"#, #""tls.acme.caCertificates": cannot read"#),
        (#""acme": {"agreeToTerms": true, "domains": ["a.example"], "externalAccountBinding": {"keyID": "k", "hmacKeyEnv": "SWS_TEST_UNSET_EAB"}}"#,
         "SWS_TEST_UNSET_EAB is not set"),
        (#""acme": {"agreeToTerms": true, "domains": ["a.example"], "stateDirectory": "http-config.json"}"#, "exists and is not a folder"),
    ])
    func checkExplainsACMEErrors(tls: String, message: String) async throws {
        let temp = FileManager.default.temporaryDirectory.appending(path: "sws-acme-check-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp.appending(path: "Public"), withIntermediateDirectories: true)
        let config = temp.appending(path: "http-config.json")
        // Never Let's Encrypt, even if a case were to start: a closed loopback port.
        let block = tls.contains("\"directory\"") ? tls
            : tls.replacingOccurrences(of: #""acme": {"#, with: #""acme": {"directory": "https://127.0.0.1:9/directory", "#)
        try Data(#"{"port": 0, "root": "Public", "tls": {"port": 0, \#(block)}}"#.utf8).write(to: config)
        let output = try await photon(["check", "--config", config.path])
        #expect(output.status == 1, "\(output.stdout)\(output.stderr)")
        #expect(output.stdout.contains("invalid: "), "\(output.stdout)")
        #expect(output.stdout.contains(message), "\(message) in \(output.stdout)")
        if !message.contains("not a folder") {
            let server = try await ChildProcess.run(try Self.binary(), ["--config", config.path], timeout: .seconds(20))
            #expect(server.status == 1)
            #expect(server.stderr.contains(message), "\(server.stderr)")
        }
    }

    /// `startup: "wait"`: no HTTPS listener until the certificate is issued, then a restart
    /// adds it.
    ///
    /// Not on Linux yet: the restart binds the new cleartext listener beside the running one,
    /// and Linux only shares a port when `SO_REUSEPORT` was set before the running socket bound
    /// (`EADDRINUSE` otherwise). A graceful-restart issue of the epoll transport (M19), not ACME.
    @Test(.timeLimit(.minutes(1)), .disabled(if: Self.isLinux, "graceful restart cannot share a port on Linux yet (M19)"))
    func waitStartupStartsHTTPSOnceIssued() async throws {
        let ca = try await LoopbackACMEServer()
        let temp = FileManager.default.temporaryDirectory.appending(path: "sws-acme-wait-\(UInt64.random(in: 0...UInt64.max))")
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp.appending(path: "Public"), withIntermediateDirectories: true)
        try Data(ca.rootPEM.utf8).write(to: temp.appending(path: "ca.pem"))
        let config = temp.appending(path: "http-config.json")
        try Data(#"""
        {"port": 0, "root": "Public", "reload": false,
         "tls": {"port": 0, "acme": {"domains": ["w.test"], "directory": "\#(ca.directory)", "agreeToTerms": true,
                 "caCertificates": "ca.pem", "startup": "wait", "stateDirectory": "state/acme"}}}
        """#.utf8).write(to: config)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await ca.serve() }
            defer { group.cancelAll() }
            let server = try ChildProcess(executable: try Self.binary(), arguments: ["--config", config.path])
            defer { server.kill() }
            let port: UInt16 = try await server.waitForLine { line in
                guard line.hasPrefix("listening "), !line.hasSuffix(")"), let colon = line.lastIndex(of: ":") else { return nil }
                return UInt16(line[line.index(after: colon)...])
            }
            ca.photonPort.value.withLock { $0 = port }
            let tlsPort: UInt16 = try await server.waitForLine(timeout: .seconds(30)) { line in
                guard line.hasPrefix("listening "), line.hasSuffix(" (https)") else { return nil }
                let address = line.dropFirst("listening ".count).dropLast(" (https)".count)
                return address.lastIndex(of: ":").flatMap { UInt16(address[address.index(after: $0)...]) }
            }
            #expect(server.stderr.contains("startup \"wait\""), "\(server.stderr)")
            let leaf = try CertificateInfo(der: try await Self.presentedLeaf(port: tlsPort))
            #expect(leaf.names == ["w.test"])
            #expect(leaf.issuer.contains("Fake ACME Intermediate"), "not the placeholder: \(leaf.issuer)")
            #expect(FileManager.default.fileExists(atPath: temp.appending(path: "state/acme/certificate.pem").path))
            server.signal(SIGINT)
            #expect(try await server.waitForExit(timeout: .seconds(15)) == 0, "\(server.stderr)")
            await ca.listener.close()
        }
    }
}
