#if canImport(Network) // Network.framework, Security.framework or URLSession WebSockets: Apple platforms only (#0154)
import Foundation
import HTTPTestSupport
import NetworkTransport
import Testing

/// #0146: `scripts/acme-deploy-hook.sh` turns the PEM chain and key an ACME client writes into
/// a PKCS#12 bundle `TLSIdentity` loads (in memory only), installs it atomically, and reloads
/// a running server through `photon reload`. The inputs are the test identities' PEMs from
/// `make-test-identity.sh`; everything is written under `$TMPDIR`, the server binds
/// 127.0.0.1 port 0 and is SIGKILLed on every path. Only openssl runs on files: no keychain.
@Suite struct AcmeDeployHookTests {
    static let password = "acme-hook-test-password"

    var script: URL { ParityTests.packageRoot.appending(path: "scripts/acme-deploy-hook.sh") }

    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "sws-acme-hook-\(UInt64.random(in: 0...UInt64.max))")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Runs the hook with `environment` set (through `/usr/bin/env`, as a hook runner would).
    func hook(_ arguments: [String], environment: [String: String]) async throws -> ChildProcess.Output {
        let assignments = environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        return try await ChildProcess.run(URL(fileURLWithPath: "/usr/bin/env"),
                                          assignments + ["/bin/sh", script.path] + arguments,
                                          timeout: .seconds(60))
    }

    /// The PEM files of a test identity (`nil`: the shared one).
    func pems(_ name: String? = nil) throws -> (cert: String, key: String) {
        let directory = try TestIdentity.load(name: name).directory
        return (directory + "/cert.pem", directory + "/key.pem")
    }

    @Test(.timeLimit(.minutes(1)))
    func byHandConversionLoadsAsATLSIdentity() async throws {
        let temp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (cert, key) = try pems()
        let out = temp.appending(path: "certs/site.p12")

        let output = try await hook(["--cert", cert, "--key", key, "--out", out.path],
                                    environment: ["SWS_P12_PASSWORD": Self.password])
        #expect(output.status == 0, "\(output.stderr)")
        #expect(output.stderr.contains("installed \(out.path)"), "\(output.stderr)")
        _ = try TLSIdentity(pkcs12Path: out.path, password: Self.password)
        let attributes = try FileManager.default.attributesOfItem(atPath: out.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        // No temporary file is left beside it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.deletingLastPathComponent().path) == ["site.p12"])

        // A key that does not match: exit 6, and the good bundle is not replaced.
        let before = try Data(contentsOf: out)
        let (_, otherKey) = try pems("second")
        let mismatch = try await hook(["--cert", cert, "--key", otherKey, "--out", out.path],
                                      environment: ["SWS_P12_PASSWORD": Self.password])
        #expect(mismatch.status == 6, "\(mismatch.stderr)")
        #expect(try Data(contentsOf: out) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.deletingLastPathComponent().path) == ["site.p12"])

        // No password in the environment: exit 4. Missing input files: exit 3.
        let noPassword = try await hook(["--cert", cert, "--key", key, "--out", out.path], environment: [:])
        #expect(noPassword.status == 4, "\(noPassword.stderr)")
        let missing = try await hook(["--out", out.path],
                                     environment: ["SWS_P12_PASSWORD": Self.password,
                                                   "RENEWED_LINEAGE": temp.appending(path: "none").path])
        #expect(missing.status == 3, "\(missing.stderr)")
    }

    /// A P-256 private key (SEC1 DER, no public key) whose first byte is `first`.
    func ecKey(first: UInt8) -> Data {
        Data([0x30, 0x31, 0x02, 0x01, 0x01, 0x04, 0x20, first] + (1...31).map { UInt8($0) }
            + [0xA0, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
    }

    /// #0283: macOS's own openssl shortens a key that starts with a zero byte, and Security
    /// then finds no identity. The hook must refuse that bundle and keep the working one.
    @Test(.timeLimit(.minutes(1)))
    func keyShortenedByLibreSSLDoesNotReplaceAWorkingBundle() async throws {
        let temp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let libreSSL = "/usr/bin/openssl"
        let out = temp.appending(path: "site.p12")

        func install(first: UInt8, openssl: String) async throws -> ChildProcess.Output {
            let der = temp.appending(path: "key.der").path
            let key = temp.appending(path: "key.pem").path
            let cert = temp.appending(path: "cert.pem").path
            try ecKey(first: first).write(to: URL(fileURLWithPath: der))
            for arguments in [["ec", "-inform", "der", "-in", der, "-out", key],
                              ["req", "-x509", "-new", "-key", key, "-subj", "/CN=localhost", "-days", "2", "-out", cert]] {
                let made = try await ChildProcess.run(URL(fileURLWithPath: libreSSL), arguments, timeout: .seconds(20))
                try #require(made.status == 0, "\(made.stderr)")
            }
            return try await hook(["--cert", cert, "--key", key, "--out", out.path],
                                  environment: ["SWS_P12_PASSWORD": Self.password, "OPENSSL": openssl])
        }

        let good = try await install(first: 1, openssl: libreSSL)
        #expect(good.status == 0, "\(good.stderr)")
        _ = try TLSIdentity(pkcs12Path: out.path, password: Self.password)
        let before = try Data(contentsOf: out)

        let short = try await install(first: 0, openssl: libreSSL)
        if short.status == 0 {
            // A later macOS openssl may keep the zero byte: then the bundle has to load.
            _ = try TLSIdentity(pkcs12Path: out.path, password: Self.password)
        } else {
            #expect(short.status == 7, "\(short.stderr)")
            #expect(short.stderr.contains("shortened the private key"), "\(short.stderr)")
            #expect(try Data(contentsOf: out) == before)
        }

        // OpenSSL 3 exports the same key at full length.
        let homebrew = "/opt/homebrew/bin/openssl"
        if FileManager.default.isExecutableFile(atPath: homebrew) {
            let repaired = try await install(first: 0, openssl: homebrew)
            #expect(repaired.status == 0, "\(repaired.stderr)")
            _ = try TLSIdentity(pkcs12Path: out.path, password: Self.password)
        }
    }

    /// As a certbot deploy hook: `RENEWED_LINEAGE` names the PEMs, `--config` names the output
    /// (`tls.identity`), the password variable (`tls.passwordEnv`) and the server, which has the
    /// watcher off, so the hook runs `photon reload` and the server rereads the identity.
    @Test(.timeLimit(.minutes(1)))
    func certbotDeployHookInstallsAndReloadsTheServer() async throws {
        let temp = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        try FileManager.default.createDirectory(at: temp.appending(path: "Public"), withIntermediateDirectories: true)
        try Data("hi\n".utf8).write(to: temp.appending(path: "Public/a.txt"))
        let p12 = temp.appending(path: "certs/id.p12")
        try FileManager.default.createDirectory(at: p12.deletingLastPathComponent(), withIntermediateDirectories: true)
        // The running identity: the shared test identity, re-encrypted with this test's password.
        let (firstCert, firstKey) = try pems()
        let initial = try await hook(["--cert", firstCert, "--key", firstKey, "--out", p12.path, "--reload", "never"],
                                     environment: ["SWS_P12_PASSWORD": Self.password])
        #expect(initial.status == 0, "\(initial.stderr)")

        let config = temp.appending(path: "http-config.json")
        try Data(#"""
        {"root": "Public", "drainTimeout": 2, "reload": false,
         "tls": {"identity": "certs/id.p12", "passwordEnv": "HOOK_PW", "port": 0}}
        """#.utf8).write(to: config)
        let server = try ParityTests.launch(["--config", config.path, "--port", "0"],
                                            environment: ["HOOK_PW": Self.password])
        defer { server.kill() }
        _ = try await server.listeningPort()
        let statusFile = temp.appending(path: "run/status.json")
        let deadline = ContinuousClock.now + .seconds(10)
        // Both listeners are bound once the status file lists them.
        func listening() -> Int {
            guard let data = try? Data(contentsOf: statusFile),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return 0 }
            return (object["listening"] as? [String])?.count ?? 0
        }
        while listening() < 2 {
            guard ContinuousClock.now < deadline else {
                Issue.record("the status file never listed both listeners: \(server.stderr)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }

        // The renewal certbot hands over: the second identity's PEMs in a lineage folder.
        let lineage = temp.appending(path: "live/example.com")
        try FileManager.default.createDirectory(at: lineage, withIntermediateDirectories: true)
        let (secondCert, secondKey) = try pems("second")
        try FileManager.default.copyItem(atPath: secondCert, toPath: lineage.appending(path: "fullchain.pem").path)
        try FileManager.default.copyItem(atPath: secondKey, toPath: lineage.appending(path: "privkey.pem").path)

        let output = try await hook(["--config", config.path, "--photon", try ParityTests.binary().path],
                                    environment: ["HOOK_PW": Self.password, "RENEWED_LINEAGE": lineage.path])
        #expect(output.status == 0, "\(output.stderr)")
        #expect(output.stderr.contains("installed \(p12.path)"), "\(output.stderr)")
        #expect(output.stderr.contains("reloaded: reloaded the configuration"), "\(output.stderr)")
        #expect(server.stderr.contains("TLS identity \(p12.path) reloaded"), "\(server.stderr)")
        _ = try TLSIdentity(pkcs12Path: p12.path, password: Self.password)

        server.signal(SIGTERM)
        #expect(try await server.waitForExit(timeout: .seconds(10)) == 0, "\(server.stderr)")
    }
}
#endif
