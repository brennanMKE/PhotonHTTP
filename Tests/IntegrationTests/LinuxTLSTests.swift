#if os(Linux) && OpenSSL // TLS over the system OpenSSL (M19 #0159); macOS TLS is covered by TLSIntegrationTests
import Foundation
import HTTPTestSupport
import Testing

/// `photon` serving HTTPS on Linux: a throwaway self-signed certificate made with the
/// `openssl` CLI in a temporary folder, loaded as PEM (`tls.identity` + `tls.key`); curl
/// fetches over HTTP/1.1 and HTTP/2 (ALPN), and a reload swaps the certificate.
@Suite struct LinuxTLSTests {
    static let openssl = URL(fileURLWithPath: "/usr/bin/openssl")
    static let curl = URL(fileURLWithPath: "/usr/bin/curl")

    final class Site {
        let directory: URL
        init(http3: Bool = false, engineThreads: Int = 1) throws {
            directory = FileManager.default.temporaryDirectory.appending(path: "photon-tls-\(UInt64.random(in: 0...UInt64.max))")
            try FileManager.default.createDirectory(at: directory.appending(path: "site"), withIntermediateDirectories: true)
            try Data("hello tls\n".utf8).write(to: directory.appending(path: "site/index.html"))
            var big = [UInt8](repeating: 0, count: 2 << 20)
            for index in big.indices { big[index] = UInt8(truncatingIfNeeded: index &* 31 &+ index >> 11) }
            try Data(big).write(to: directory.appending(path: "site/big.bin"))
            let h3 = http3 ? #", "http3": {"engineThreads": "# + "\(engineThreads)}" : ""
            let config = #"{"root": "site", "port": 0, "host": "127.0.0.1", "tls": {"identity": "cert.pem", "key": "key.pem", "port": 0}, "http2": {"enabled": true}"# + h3 + "}"
            try Data(config.utf8).write(to: directory.appending(path: "http-config.json"))
        }
        deinit { try? FileManager.default.removeItem(at: directory) }
        var configPath: String { directory.appending(path: "http-config.json").path }

        func makeCertificate(commonName: String) async throws {
            let output = try await ChildProcess.run(LinuxTLSTests.openssl, [
                "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes",
                "-keyout", directory.appending(path: "key.pem").path, "-out", directory.appending(path: "cert.pem").path,
                "-days", "1", "-subj", "/CN=\(commonName)", "-addext", "subjectAltName=DNS:localhost,IP:127.0.0.1",
            ], mergeStandardError: true)
            #expect(output.status == 0, "\(output.stdout)")
        }
    }

    static var available: Bool {
        FileManager.default.isExecutableFile(atPath: openssl.path) && FileManager.default.isExecutableFile(atPath: curl.path)
    }

    /// The HTTPS port from the child's `listening 127.0.0.1:PORT (https)` line.
    static func httpsPort(_ child: ChildProcess) async throws -> UInt16 {
        try await child.waitForLine(timeout: .seconds(10)) { line in
            guard line.hasPrefix("listening "), line.hasSuffix(" (https)"), let colon = line.lastIndex(of: ":") else { return nil }
            return UInt16(line[line.index(after: colon)...].prefix { $0.isNumber })
        }
    }

    static func curl(_ arguments: [String]) async throws -> ChildProcess.Output {
        try await ChildProcess.run(curl, ["-s", "--max-time", "20"] + arguments)
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)))
    func servesHTTP1AndHTTP2OverTLS() async throws {
        let site = try Site()
        try await site.makeCertificate(commonName: "first")
        let child = try ParityTests.launch(["--config", site.configPath])
        defer { child.kill() }
        let port = try await Self.httpsPort(child)
        let base = "https://localhost:\(port)"
        let resolve = ["--resolve", "localhost:\(port):127.0.0.1", "--cacert", site.directory.appending(path: "cert.pem").path]

        let h1 = try await Self.curl(resolve + ["--http1.1", "-w", "|%{http_code}|%{http_version}", base + "/"])
        #expect(h1.stdout == "hello tls\n|200|1.1", "\(h1.stdout) \(child.stderr)")
        let h2 = try await Self.curl(resolve + ["--http2", "-w", "|%{http_code}|%{http_version}", base + "/"])
        #expect(h2.stdout == "hello tls\n|200|2", "\(h2.stdout) \(child.stderr)")

        let expected = try Data(contentsOf: site.directory.appending(path: "site/big.bin"))
        for version in ["--http1.1", "--http2"] {
            let out = site.directory.appending(path: "download\(version)").path
            let big = try await Self.curl(resolve + [version, "-o", out, "-w", "%{http_code}", base + "/big.bin"])
            #expect(big.stdout == "200")
            #expect(try Data(contentsOf: URL(fileURLWithPath: out)) == expected, "\(version)")
        }

        child.signal(SIGTERM)
        #expect(try await child.waitForExit(timeout: .seconds(10)) == 0, "\(child.stderr)")
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)))
    func reloadSwapsTheCertificate() async throws {
        let site = try Site()
        try await site.makeCertificate(commonName: "first")
        let child = try ParityTests.launch(["--config", site.configPath])
        defer { child.kill() }
        let port = try await Self.httpsPort(child)

        func subject() async throws -> String {
            let output = try await ChildProcess.run(Self.curl, ["-sk", "-v", "--max-time", "10", "-o", "/dev/null", "https://127.0.0.1:\(port)/"],
                                                    mergeStandardError: true)
            return output.stdout.split(separator: "\n").first { $0.contains("subject:") }.map(String.init) ?? output.stdout
        }
        #expect(try await subject().contains("CN=first"))
        try await site.makeCertificate(commonName: "second")
        child.signal(SIGHUP)
        let deadline = ContinuousClock.now + .seconds(10)
        while !child.stderr.contains("reloaded the configuration"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(try await subject().contains("CN=second"))
    }

    @Test(.enabled(if: available, "needs openssl and curl"), .timeLimit(.minutes(1)))
    func plaintextClientDoesNotStopTheListener() async throws {
        let site = try Site()
        try await site.makeCertificate(commonName: "first")
        let child = try ParityTests.launch(["--config", site.configPath])
        defer { child.kill() }
        let port = try await Self.httpsPort(child)
        // Cleartext HTTP to the TLS port fails its handshake; the next client is still served.
        let plain = try await Self.curl(["http://127.0.0.1:\(port)/"])
        #expect(plain.status != 0)
        let tls = try await Self.curl(["-k", "-w", "%{http_code}", "-o", "/dev/null", "https://127.0.0.1:\(port)/"])
        #expect(tls.stdout == "200")
    }
}
#endif

#if os(Linux) && OpenSSL
import NetworkTransport

/// The identity constructors on Linux (#0159): PEM files, PEM bytes, and DER key + chain
/// (the ACME manager's form, #0164) give the same certificate.
@Suite struct LinuxTLSIdentityTests {
    @Test(.enabled(if: LinuxTLSTests.available, "needs openssl"), .timeLimit(.minutes(1)))
    func pemAndDERLoadTheSameCertificate() async throws {
        let site = try LinuxTLSTests.Site()
        try await site.makeCertificate(commonName: "der")
        let certPath = site.directory.appending(path: "cert.pem").path
        let keyPath = site.directory.appending(path: "key.pem").path
        let fromFiles = try TLSIdentity(pemCertificatePath: certPath, keyPath: keyPath)

        let keyDERPath = site.directory.appending(path: "key.der").path
        let certDERPath = site.directory.appending(path: "cert.der").path
        _ = try await ChildProcess.run(LinuxTLSTests.openssl, ["pkcs8", "-topk8", "-nocrypt", "-in", keyPath, "-outform", "DER", "-out", keyDERPath])
        _ = try await ChildProcess.run(LinuxTLSTests.openssl, ["x509", "-in", certPath, "-outform", "DER", "-out", certDERPath])
        let fromDER = try TLSIdentity(privateKeyDER: [UInt8](Data(contentsOf: URL(fileURLWithPath: keyDERPath))),
                                      chainDER: [[UInt8](Data(contentsOf: URL(fileURLWithPath: certDERPath)))])
        #expect(fromDER.certificateDER == fromFiles.certificateDER)

        let combined = try Data(contentsOf: URL(fileURLWithPath: certPath)) + Data(contentsOf: URL(fileURLWithPath: keyPath))
        let fromBundle = try TLSIdentity(pkcs12: [UInt8](combined), password: "")
        #expect(fromBundle.certificateDER == fromFiles.certificateDER)

        #expect(throws: TLSIdentityError.self) { try TLSIdentity(privateKeyDER: [1, 2, 3], chainDER: []) }
    }
}
#endif
