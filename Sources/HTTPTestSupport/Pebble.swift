#if canImport(Security) && canImport(Darwin)
public import Foundation
import Darwin
import Security
import Synchronization

/// Let's Encrypt's test CA, [Pebble](https://github.com/letsencrypt/pebble), on loopback
/// (#0148): `pebble` plus `pebble-challtestsrv` as its DNS server, so every test domain
/// resolves to `127.0.0.1` and Pebble validates HTTP-01 against the server under test.
///
/// ``start(_:)`` writes a config into `$TMPDIR` with free `127.0.0.1` ports, starts both
/// processes (challtestsrv with only its DNS listener; its HTTP-01, HTTPS-01, TLS-ALPN-01 and
/// DoH servers are off), and waits until the directory answers. ``stop()`` (or `deinit`, or
/// any failure inside ``start(_:)``) SIGKILLs both, so nothing outlives the test.
///
/// Pebble's HTTPS certificate is issued by its test root (`pebble.minica.pem`, from the
/// Pebble source in the Go module cache). It is trusted in process only, through
/// `SecTrustSetAnchorCertificates`; nothing touches the keychain or trust settings
/// (AGENTS.md). Install: `go install github.com/letsencrypt/pebble/v2/cmd/...@latest`.
public final class Pebble: Sendable {
    /// What the Pebble instance is configured with.
    public struct Options: Sendable {
        /// The port Pebble's VA connects to for HTTP-01: the cleartext port of the server
        /// under test. `0` picks an unused port (tests that never validate a challenge).
        public var httpPort: UInt16 = 0
        /// The `default` profile's certificate validity, in seconds (Pebble's own default
        /// is 90 days). A few seconds makes renewal tests run in real time.
        public var validity: Int = 7_776_000
        /// More profiles: name → validity in seconds (for example `shortlived`).
        public var profiles: [String: Int] = [:]
        /// `PEBBLE_WFE_NONCEREJECT`: the percentage of good nonces rejected as `badNonce`
        /// (0…99). Pebble's default is 5; the harness defaults to 0 for determinism.
        public var nonceRejectPercent: Int = 0
        /// `PEBBLE_VA_NOSLEEP=1`: validate challenges at once instead of after 0–15 s.
        public var noSleep = true
        /// `Retry-After` seconds on pending authorizations and processing orders; `0` sends
        /// none.
        public var retryAfterAuthorization = 0
        public var retryAfterOrder = 0
        /// `PEBBLE_AUTHZREUSE`: percentage of orders that reuse a valid authorization.
        /// Pebble's default is 50; the harness defaults to 0 so every order validates.
        public var authorizationReusePercent = 0
        /// The issuing key algorithm: `ecdsa` or `rsa`.
        public var keyAlgorithm = "ecdsa"
        /// How long ``start(_:)`` waits for the directory.
        public var startTimeout: Duration = .seconds(15)

        public init() {}
    }

    /// Why Pebble cannot run here.
    public enum Failure: Error, Sendable, CustomStringConvertible {
        case notInstalled(String)
        case didNotStart(String)
        case http(String)

        public var description: String {
            switch self {
            case .notInstalled(let message): message
            case .didNotStart(let message): "Pebble did not start: \(message)"
            case .http(let message): "Pebble request failed: \(message)"
            }
        }
    }

    /// The executables and test certificates found on this machine.
    public struct Installation: Sendable {
        public var pebble: URL
        public var challengeTestServer: URL
        /// Pebble's `test/certs` folder: `pebble.minica.pem` and `localhost/{cert,key}.pem`.
        public var certificates: URL
    }

    /// `pebble`, `pebble-challtestsrv` and Pebble's `test/certs`, or why not.
    ///
    /// Executables: `$PEBBLE` / `$PEBBLE_CHALLTESTSRV`, then `$PATH`, then `$GOBIN`,
    /// `$GOPATH/bin` and `~/go/bin`. Certificates: `$PEBBLE_CERTS`, else the newest
    /// `github.com/letsencrypt/pebble/v2@*/test/certs` in the Go module cache
    /// (`$GOMODCACHE`, `$GOPATH/pkg/mod` or `~/go/pkg/mod`; `go install` puts it there).
    public static let installation: Result<Installation, Failure> = locate()

    /// Whether Pebble tests can run; use with `.enabled(if: Pebble.isInstalled, Pebble.skipMessage)`.
    public static var isInstalled: Bool {
        if case .success = installation { return true }
        return false
    }

    /// Why Pebble tests are skipped.
    public static var skipMessage: String {
        if case .failure(let failure) = installation { return failure.description }
        return "Pebble is installed"
    }

    static func locate() -> Result<Installation, Failure> {
        let environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var binFolders = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        if let gobin = environment["GOBIN"] { binFolders.append(gobin) }
        if let gopath = environment["GOPATH"] {
            binFolders += gopath.split(separator: ":").map { "\($0)/bin" }
        }
        binFolders.append(home + "/go/bin")
        func find(_ name: String, override: String) -> URL? {
            if let path = environment[override], !path.isEmpty {
                return FileManager.default.isExecutableFile(atPath: path) ? URL(fileURLWithPath: path) : nil
            }
            return binFolders.lazy.map { URL(fileURLWithPath: $0).appending(path: name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        let install = "install it with `go install github.com/letsencrypt/pebble/v2/cmd/...@latest`"
        guard let pebble = find("pebble", override: "PEBBLE") else {
            return .failure(.notInstalled("Pebble not installed (no `pebble` in $PEBBLE, $PATH or ~/go/bin): \(install)"))
        }
        guard let challtestsrv = find("pebble-challtestsrv", override: "PEBBLE_CHALLTESTSRV") else {
            return .failure(.notInstalled("Pebble not installed (no `pebble-challtestsrv` in $PEBBLE_CHALLTESTSRV, $PATH or ~/go/bin): \(install)"))
        }

        func hasCertificates(_ folder: URL) -> Bool {
            ["pebble.minica.pem", "localhost/cert.pem", "localhost/key.pem"].allSatisfy {
                FileManager.default.isReadableFile(atPath: folder.appending(path: $0).path)
            }
        }
        var certificates: URL?
        if let path = environment["PEBBLE_CERTS"], !path.isEmpty {
            certificates = URL(fileURLWithPath: path)
        } else {
            var caches: [String] = []
            if let cache = environment["GOMODCACHE"] { caches.append(cache) }
            if let gopath = environment["GOPATH"] { caches += gopath.split(separator: ":").map { "\($0)/pkg/mod" } }
            caches.append(home + "/go/pkg/mod")
            for cache in caches {
                // The module `github.com/letsencrypt/pebble/v2@vX.Y.Z`: newest version first.
                let pebbleFolder = URL(fileURLWithPath: cache).appending(path: "github.com/letsencrypt/pebble")
                let modules = ((try? FileManager.default.contentsOfDirectory(atPath: pebbleFolder.path)) ?? [])
                    .filter { $0.hasPrefix("v2@") }
                    .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                if let found = modules.lazy.map({ pebbleFolder.appending(path: "\($0)/test/certs") }).first(where: hasCertificates) {
                    certificates = found
                    break
                }
            }
        }
        guard let certificates, hasCertificates(certificates) else {
            return .failure(.notInstalled(
                "Pebble's test certificates not found (set $PEBBLE_CERTS to Pebble's test/certs, or \(install) to fill the Go module cache)"))
        }
        return .success(Installation(pebble: pebble, challengeTestServer: challtestsrv, certificates: certificates))
    }

    /// The ACME directory, `https://127.0.0.1:<port>/dir`.
    public let directoryURL: String
    /// The management interface, `https://127.0.0.1:<port>` (`/roots/0`, `/set-renewal-info/`).
    public let managementURL: String
    /// The `httpPort` Pebble validates HTTP-01 on.
    public let httpPort: UInt16
    /// The root of Pebble's HTTPS certificate (`pebble.minica.pem`): the anchor for
    /// `URLSessionACMETransport(anchors:)` and `tls.acme.caCertificates`.
    public let httpsCertificateAuthorityPEM: String
    public let httpsCertificateAuthorityDER: [UInt8]
    /// The root Pebble issues certificates under (`/roots/0`; new at every start), to verify
    /// issued chains.
    public let issuingRootPEM: String
    public let issuingRootDER: [UInt8]
    /// The folder holding the generated config; removed by ``stop()``.
    public let folder: URL

    let pebble: ChildProcess
    let dns: ChildProcess
    let session: URLSession

    private init(directoryURL: String, managementURL: String, httpPort: UInt16, httpsCA: (String, [UInt8]),
                 root: (String, [UInt8]), folder: URL, pebble: ChildProcess, dns: ChildProcess, session: URLSession) {
        self.directoryURL = directoryURL
        self.managementURL = managementURL
        self.httpPort = httpPort
        (httpsCertificateAuthorityPEM, httpsCertificateAuthorityDER) = httpsCA
        (issuingRootPEM, issuingRootDER) = root
        self.folder = folder
        self.pebble = pebble
        self.dns = dns
        self.session = session
    }

    deinit {
        pebble.kill()
        dns.kill()
        session.invalidateAndCancel()
    }

    /// Pebble's log (stdout and stderr): validations, `ARI: order … is a replacement of …`.
    public var log: String { pebble.stdout }
    /// pebble-challtestsrv's log.
    public var dnsLog: String { dns.stdout }
    /// The process ids of `pebble` and `pebble-challtestsrv`.
    public var processIDs: [Int32] { [pebble.pid, dns.pid] }

    /// Starts Pebble and its DNS server and waits until the directory answers. Throws
    /// ``Failure/notInstalled(_:)`` when the binaries are missing; kills whatever it started
    /// on any failure.
    public static func start(_ options: Options = Options()) async throws -> Pebble {
        let installation = try installation.get()
        let folder = FileManager.default.temporaryDirectory.appending(path: "sws-pebble-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var started: [ChildProcess] = []
        do {
            let ports = try freeLoopbackPorts(5)
            let (listen, management, dnsPort, dnsManagement, tlsPort) = (ports[0], ports[1], ports[2], ports[3], ports[4])
            let httpPort = options.httpPort != 0 ? options.httpPort : try freeLoopbackPorts(1)[0]

            var profiles: [String: Any] = ["default": ["description": "PhotonHTTP tests", "validityPeriod": options.validity]]
            for (name, validity) in options.profiles {
                profiles[name] = ["description": "PhotonHTTP tests: \(name)", "validityPeriod": validity]
            }
            let config: [String: Any] = ["pebble": [
                "listenAddress": "127.0.0.1:\(listen)",
                "managementListenAddress": "127.0.0.1:\(management)",
                "certificate": installation.certificates.appending(path: "localhost/cert.pem").path,
                "privateKey": installation.certificates.appending(path: "localhost/key.pem").path,
                "httpPort": Int(httpPort),
                "tlsPort": Int(tlsPort),
                "ocspResponderURL": "",
                "externalAccountBindingRequired": false,
                "keyAlgorithm": options.keyAlgorithm,
                "retryAfter": ["authz": options.retryAfterAuthorization, "order": options.retryAfterOrder],
                "profiles": profiles,
            ] as [String: Any]]
            let configFile = folder.appending(path: "pebble-config.json")
            try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: configFile)

            // DNS only: every name answers 127.0.0.1, no AAAA (the server under test is IPv4).
            let dns = try ChildProcess(executable: installation.challengeTestServer, arguments: [
                "-defaultIPv4", "127.0.0.1", "-defaultIPv6", "",
                "-dnsserver", "127.0.0.1:\(dnsPort)", "-management", "127.0.0.1:\(dnsManagement)",
                "-http01", "", "-https01", "", "-tlsalpn01", "", "-doh", "",
            ], mergeStandardError: true)
            started.append(dns)

            var environment = ProcessInfo.processInfo.environment
            environment["PEBBLE_VA_NOSLEEP"] = options.noSleep ? "1" : "0"
            environment["PEBBLE_WFE_NONCEREJECT"] = String(options.nonceRejectPercent)
            environment["PEBBLE_AUTHZREUSE"] = String(options.authorizationReusePercent)
            let pebble = try ChildProcess(executable: installation.pebble,
                                          arguments: ["-config", configFile.path, "-dnsserver", "127.0.0.1:\(dnsPort)"],
                                          environment: environment, mergeStandardError: true)
            started.append(pebble)

            let caPEM = try String(contentsOf: installation.certificates.appending(path: "pebble.minica.pem"), encoding: .utf8)
            guard let caDER = Self.firstCertificate(inPEM: caPEM) else {
                throw Failure.didNotStart("pebble.minica.pem holds no certificate")
            }
            let session = URLSession(configuration: .ephemeral, delegate: AnchorTrust(anchor: caDER), delegateQueue: nil)
            let directoryURL = "https://127.0.0.1:\(listen)/dir"
            let managementURL = "https://127.0.0.1:\(management)"

            // Wait for both listeners: the directory, then the root on the management port.
            let deadline = ContinuousClock.now + options.startTimeout
            var rootPEM: String?
            while rootPEM == nil {
                for child in started where child.exitStatus != nil {
                    throw Failure.didNotStart("\(child === pebble ? "pebble" : "pebble-challtestsrv") exited \(child.exitStatus!): \(child.stdout)")
                }
                guard ContinuousClock.now < deadline else {
                    throw Failure.didNotStart("no directory at \(directoryURL) after \(options.startTimeout); log: \(pebble.stdout)")
                }
                if let (status, _) = try? await Self.get(directoryURL, session: session), status == 200,
                   let (status, body) = try? await Self.get(managementURL + "/roots/0", session: session), status == 200 {
                    rootPEM = String(decoding: body, as: UTF8.self)
                } else {
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
            guard let rootPEM, let rootDER = Self.firstCertificate(inPEM: rootPEM) else {
                throw Failure.didNotStart("/roots/0 is not a PEM certificate")
            }
            return Pebble(directoryURL: directoryURL, managementURL: managementURL, httpPort: httpPort,
                          httpsCA: (caPEM, caDER), root: (rootPEM, rootDER), folder: folder,
                          pebble: pebble, dns: dns, session: session)
        } catch {
            for child in started { child.kill() }
            for child in started { _ = try? await child.waitForExit(timeout: .seconds(5)) }
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Kills both processes, waits for them to exit, and removes the config folder.
    public func stop() async {
        pebble.kill()
        dns.kill()
        _ = try? await pebble.waitForExit(timeout: .seconds(5))
        _ = try? await dns.waitForExit(timeout: .seconds(5))
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(at: folder)
    }

    /// Runs `body` with a started Pebble and stops it afterwards, also when `body` throws.
    public static func run<T: Sendable>(_ options: Options = Options(), _ body: (Pebble) async throws -> T) async throws -> T {
        let pebble = try await start(options)
        do {
            let result = try await body(pebble)
            await pebble.stop()
            return result
        } catch {
            await pebble.stop()
            throw error
        }
    }

    /// GET on Pebble (directory or management interface), trusting only its HTTPS root.
    public func get(_ url: String) async throws -> (status: Int, body: [UInt8]) {
        try await Self.get(url, session: session)
    }

    /// Overrides the renewalInfo (RFC 9773) Pebble returns for `certificatePEM` (the leaf)
    /// with `response`, a JSON text such as
    /// `{"suggestedWindow": {"start": "…", "end": "…"}}`.
    public func setRenewalInfo(certificatePEM: String, response: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["certificate": certificatePEM, "ariResponse": response])
        var request = URLRequest(url: URL(string: managementURL + "/set-renewal-info/")!, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.httpBody = body
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http("set-renewal-info: \(status) \(String(decoding: data, as: UTF8.self))") }
    }

    static func get(_ url: String, session: URLSession) async throws -> (status: Int, body: [UInt8]) {
        guard let url = URL(string: url) else { throw Failure.http("bad URL \(url)") }
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 5))
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, [UInt8](data))
    }

    /// The DER of the first `CERTIFICATE` block in `pem`.
    public static func firstCertificate(inPEM pem: String) -> [UInt8]? {
        certificates(inPEM: pem).first
    }

    /// The DER of every `CERTIFICATE` block in `pem`, in order.
    public static func certificates(inPEM pem: String) -> [[UInt8]] {
        var result: [[UInt8]] = []
        var base64: String?
        for line in pem.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line == "-----BEGIN CERTIFICATE-----" {
                base64 = ""
            } else if line == "-----END CERTIFICATE-----" {
                if let text = base64, let data = Data(base64Encoded: text) { result.append([UInt8](data)) }
                base64 = nil
            } else if base64 != nil {
                base64! += line
            }
        }
        return result
    }

    /// `count` distinct TCP ports that were free on 127.0.0.1 a moment ago: each is bound with
    /// port 0, read back, and released (all are held until the last is read, so they differ).
    /// Another process could take one in between; tests accept that small race.
    public static func freeLoopbackPorts(_ count: Int) throws -> [UInt16] {
        var sockets: [Int32] = []
        defer { for fd in sockets { close(fd) } }
        var ports: [UInt16] = []
        for _ in 0..<count {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.didNotStart("socket: errno \(errno)") }
            sockets.append(fd)
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr.s_addr = in_addr_t(0x7F00_0001).bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    bind(fd, sockaddrPointer, length) == 0 && getsockname(fd, sockaddrPointer, &length) == 0
                }
            }
            guard bound else { throw Failure.didNotStart("bind 127.0.0.1:0: errno \(errno)") }
            ports.append(UInt16(bigEndian: address.sin_port))
        }
        return ports
    }
}

/// Trusts server certificates that chain to `anchor` only, evaluated in process
/// (`SecTrustSetAnchorCertificatesOnly`). No keychain, no trust settings.
final class AnchorTrust: NSObject, URLSessionDelegate, Sendable {
    let anchor: [UInt8]

    init(anchor: [UInt8]) {
        self.anchor = anchor
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let certificate = SecCertificateCreateWithData(nil, Data(anchor) as CFData),
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}
#endif
