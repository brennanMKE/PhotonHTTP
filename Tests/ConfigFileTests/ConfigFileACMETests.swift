import ACME
import Foundation
import HTTPCore
import Testing
@testable import ConfigFile

/// `tls.acme` (#0152): decoding, defaults, every validation error, the reload and restart
/// rules, and the status file's certificate record.
@Suite struct ConfigFileACMETests {
    func parse(_ json: String, defaults: ServerSettings = ServerSettings()) throws(ConfigFileError) -> ConfigFile {
        try ConfigFile.parse(Data(json.utf8), source: "test.json", defaults: defaults)
    }

    func error(_ json: String) -> ConfigFileError? {
        do {
            _ = try parse(json)
            return nil
        } catch {
            return error
        }
    }

    /// `"tls": {"acme": {…}}` with `body` inside the acme object.
    func acmeJSON(_ body: String, tls: String = "", top: String = "") -> String {
        #"{\#(top)"tls": {\#(tls)"acme": {\#(body)}}}"#
    }

    @Test func fullBlockDecodes() throws {
        var defaults = ServerSettings()
        defaults.baseDirectory = "/srv/site"
        let file = try parse(acmeJSON(#"""
            "email": "ops@example.com", "domains": ["Example.com", "www.example.com"],
            "directory": "letsencrypt-staging", "agreeToTerms": true, "stateDirectory": "state/acme",
            "profile": "shortlived", "redirectHTTP": true, "startup": "wait",
            "externalAccountBinding": {"keyID": "kid-1", "hmacKeyEnv": "EAB_KEY"}, "caCertificates": "ca.pem"
            """#, tls: #""port": 443, "#), defaults: defaults)
        #expect(file.warnings.isEmpty, "\(file.warnings)")
        let tls = try #require(file.settings.tls)
        #expect(tls.port == 443)
        let acme = try #require(tls.acme)
        #expect(acme.contact == ["mailto:ops@example.com"])
        #expect(acme.domains == ["Example.com", "www.example.com"])
        #expect(acme.directoryURL == .letsEncryptStaging)
        #expect(acme.agreeToTerms)
        #expect(acme.stateDirectory == "/srv/site/state/acme")
        #expect(acme.profile == "shortlived")
        #expect(acme.redirectHTTP == 443)
        #expect(acme.startup == .wait)
        #expect(acme.externalAccountBinding == .init(keyID: "kid-1", hmacKey: .environment("EAB_KEY")))
        #expect(acme.caCertificates == "/srv/site/ca.pem")
        #expect(file.settings.acmeNames == ["example.com", "www.example.com"])
        // No identity file to watch or load.
        #expect(file.settings.resolvedIdentityPath == nil)
        #expect(try file.settings.tlsPassword(environment: [:]) == nil)
        #expect(file.settings.reloadInputs.isEmpty)

        var settings = file.settings
        #expect(throws: ConfigFileError.self) { try settings.acmeConfiguration(environment: [:]) }
        let configuration = try #require(try settings.acmeConfiguration(environment: ["EAB_KEY": "c2VjcmV0LWtleQ"]))
        #expect(configuration.names == ["example.com", "www.example.com"])
        #expect(configuration.directory == .letsEncryptStaging)
        #expect(configuration.stateDirectory == "/srv/site/state/acme")
        #expect(configuration.termsOfServiceAgreed)
        #expect(configuration.contact == ["mailto:ops@example.com"])
        #expect(configuration.profile == "shortlived")
        #expect(configuration.startup == .wait)
        #expect(configuration.externalAccountBinding?.keyID == "kid-1")
        // --root moves baseDirectory; the state directory stays next to the config.
        settings.baseDirectory = "/elsewhere"
        #expect(try settings.acmeConfiguration(environment: ["EAB_KEY": "c2VjcmV0LWtleQ"])?.stateDirectory == "/srv/site/state/acme")
    }

    @Test func defaults() throws {
        let file = try parse(#"{"hosts": [{"names": ["a.example", "B.example"], "root": "a"}, {"names": ["c.example"], "root": "c"}], "tls": {"acme": {"agreeToTerms": true}}}"#)
        let acme = try #require(file.settings.tls?.acme)
        #expect(file.settings.tls?.port == 8443)
        #expect(acme.directory == "letsencrypt")
        #expect(acme.directoryURL == .letsEncrypt)
        #expect(acme.contact.isEmpty)
        #expect(acme.domains == nil)
        #expect(acme.stateDirectory == "acme")
        #expect(acme.redirectHTTP == nil)
        #expect(acme.startup == .placeholder)
        #expect(acme.profile == nil)
        #expect(acme.externalAccountBinding == nil)
        // Names from hosts, lowercased.
        #expect(file.settings.acmeNames == ["a.example", "b.example", "c.example"])
        #expect(try parse(acmeJSON(#""agreeToTerms": true, "domains": ["x.example"], "redirectHTTP": 8443"#)).settings.tls?.acme?.redirectHTTP == 8443)
        #expect(try parse(acmeJSON(#""agreeToTerms": true, "domains": ["x.example"], "redirectHTTP": false"#)).settings.tls?.acme?.redirectHTTP == nil)
        #expect(try parse(acmeJSON(#""agreeToTerms": true, "domains": ["192.0.2.1", "2001:db8::1"], "directory": "https://ca.internal:14000/dir""#))
            .settings.acmeNames == ["192.0.2.1", "2001:db8::1"])
        #expect(try parse(acmeJSON(#""agreeToTerms": true, "domains": ["x.example"], "email": ["a@x.example", "b@x.example"], "contact": ["mailto:c@x.example"]"#))
            .settings.tls?.acme?.contact == ["mailto:c@x.example", "mailto:a@x.example", "mailto:b@x.example"])
        let warned = try parse(acmeJSON(#""agreeToTerms": true, "domains": ["x.example"], "colour": 1"#))
        #expect(warned.warnings.contains { $0.contains("\"tls.acme.colour\"") })
    }

    /// Every error names its key, and `photon check` prints the description as is.
    @Test(arguments: [
        (#"{"tls": {"identity": "a.p12", "password": "x", "acme": {"agreeToTerms": true}}}"#, "tls", "has both \"acme\" and \"identity\""),
        (#"{"tls": {"passwordEnv": "P", "acme": {"agreeToTerms": true}}}"#, "tls", "not both"),
        (#"{"tls": {"acme": true}}"#, "tls.acme", "must be an object"),
        (#"{"tls": {"acme": {"agreeToTerms": true}}}"#, "tls.acme.domains", "\"hosts\" names no site"),
        (#"{"tls": {"acme": {"domains": ["a.example"]}}}"#, "tls.acme.agreeToTerms", "must be true"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": false}}}"#, "tls.acme.agreeToTerms", "terms of service"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": "yes"}}}"#, "tls.acme.agreeToTerms", "true or false"),
        (#"{"tls": {"acme": {"domains": [], "agreeToTerms": true}}}"#, "tls.acme.domains", "at least one"),
        (#"{"tls": {"acme": {"domains": "a.example", "agreeToTerms": true}}}"#, "tls.acme.domains", "array of strings"),
        (#"{"tls": {"acme": {"domains": ["*.example.com"], "agreeToTerms": true}}}"#, "tls.acme.domains", "wildcard"),
        (#"{"hosts": [{"names": ["*.example.com"], "root": "a"}], "tls": {"acme": {"agreeToTerms": true}}}"#, "hosts", "set \"tls.acme.domains\""),
        (#"{"tls": {"acme": {"domains": ["https://a.example"], "agreeToTerms": true}}}"#, "tls.acme.domains", "not a host name"),
        (#"{"tls": {"acme": {"domains": ["a.example:443"], "agreeToTerms": true}}}"#, "tls.acme.domains", "not a host name"),
        (#"{"tls": {"acme": {"domains": ["a..example"], "agreeToTerms": true}}}"#, "tls.acme.domains", "not a host name"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "directory": "production"}}}"#, "tls.acme.directory", "letsencrypt-staging"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "directory": "http://ca.example/dir"}}}"#, "tls.acme.directory", "https://"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "email": "nobody"}}}"#, "tls.acme.email", "email address"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "email": "mailto:a@b.example"}}}"#, "tls.acme.email", "email address"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "contact": ["a@b.example"]}}}"#, "tls.acme.contact", "mailto:"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "stateDirectory": ""}}}"#, "tls.acme.stateDirectory", "not be empty"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "profile": ""}}}"#, "tls.acme.profile", "profile name"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "redirectHTTP": 0}}}"#, "tls.acme.redirectHTTP", "HTTPS port"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "redirectHTTP": "443"}}}"#, "tls.acme.redirectHTTP", "HTTPS port"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "startup": "later"}}}"#, "tls.acme.startup", "\"wait\""),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "externalAccountBinding": {"hmacKey": "c2VjcmV0"}}}}"#, "tls.acme.externalAccountBinding.keyID", "key ID"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "externalAccountBinding": {"keyID": "k"}}}}"#, "tls.acme.externalAccountBinding.hmacKey", "hmacKeyEnv"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "externalAccountBinding": {"keyID": "k", "hmacKey": "!!"}}}}"#, "tls.acme.externalAccountBinding.hmacKey", "base64url"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "externalAccountBinding": {"keyID": "k", "hmacKey": "c2VjcmV0", "hmacKeyEnv": "K"}}}}"#, "tls.acme.externalAccountBinding", "not both"),
        (#"{"tls": {"acme": {"domains": ["a.example"], "agreeToTerms": true, "caCertificates": ""}}}"#, "tls.acme.caCertificates", "not be empty"),
    ] as [(String, String, String)])
    func errorsNameTheKeyAndExplain(json: String, key: String, explanation: String) {
        let failure = error(json)
        #expect(failure?.key == key, "\(json): \(failure?.description ?? "no error")")
        #expect(failure?.description.contains("\"\(key)\"") == true, "\(failure?.description ?? "")")
        #expect(failure?.description.contains(explanation) == true, "\(explanation) in \(failure?.description ?? "")")
    }

    /// `Root/http-config.acme.json`, the documented example: staging, names from `hosts`,
    /// redirect to 443. Parsed only; nothing contacts a CA.
    @Test func exampleConfigIsValid() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = root.appending(path: "Root/http-config.acme.json").path
        let file = try ConfigFile.load(path: path)
        #expect(file.warnings.isEmpty, "\(file.warnings)")
        try file.settings.validate()
        let acme = try #require(file.settings.tls?.acme)
        #expect(acme.directoryURL == .letsEncryptStaging)
        #expect(acme.redirectHTTP == 443)
        #expect(file.settings.acmeNames == ["example.com", "www.example.com"])
        #expect(acme.stateDirectory == root.appending(path: "Root/acme").path)
        #expect(try file.settings.acmeConfiguration(environment: [:])?.contact == ["mailto:admin@example.com"])
    }

    @Test func validateCoversCommandLineChanges() throws {
        var settings = try parse(#"{"hosts": [{"names": ["a.example"], "root": "a"}], "tls": {"acme": {"agreeToTerms": true}}}"#).settings
        try settings.validate()
        settings.hosts = []
        #expect(throws: ConfigFileError.self) { try settings.validate() }
    }

    @Test func caCertificatesAreRead() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "sws-acme-config-\(UInt64.random(in: 0...UInt64.max))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let config = folder.appending(path: "http-config.json")
        try Data(acmeJSON(#""agreeToTerms": true, "domains": ["a.example"], "caCertificates": "ca.pem""#).utf8).write(to: config)
        var settings = try ConfigFile.load(path: config.path).settings
        #expect(settings.tls?.acme?.stateDirectory == folder.appending(path: "acme").path)
        #expect(throws: ConfigFileError.self) { try settings.acmeTrustAnchors() }
        try Data("not pem".utf8).write(to: folder.appending(path: "ca.pem"))
        #expect(throws: ConfigFileError.self) { try settings.acmeTrustAnchors() }
        let der: [UInt8] = [0x30, 0x03, 0x02, 0x01, 0x01]
        try Data(PEM.encode(label: "CERTIFICATE", der: der).utf8).write(to: folder.appending(path: "ca.pem"))
        #expect(try settings.acmeTrustAnchors() == [der])
        settings.tls?.acme?.caCertificates = nil
        #expect(try settings.acmeTrustAnchors().isEmpty)
    }

    /// Switching between `identity` and `acme` follows the `tls` restart rule; changes inside
    /// `tls.acme` reload.
    @Test func reloadAndRestartRules() throws {
        let identity = try parse(#"{"tls": {"identity": "a.p12", "password": "x"}}"#).settings
        let acme = try parse(acmeJSON(#""agreeToTerms": true, "domains": ["a.example"]"#)).settings
        #expect(acme.restartOnlyChanges(comparedTo: identity) == ["tls"])
        #expect(identity.restartOnlyChanges(comparedTo: acme) == ["tls"])
        var changes = ServerSettings.changes(from: identity.settingDigests, to: acme.settingDigests)
        #expect(changes.changed == ["tls"])
        #expect(changes.restartRequired == ["tls"])

        var more = acme
        more.tls?.acme?.domains = ["a.example", "b.example"]
        more.tls?.acme?.directory = "letsencrypt-staging"
        more.tls?.acme?.redirectHTTP = 443
        #expect(more.restartOnlyChanges(comparedTo: acme).isEmpty)
        changes = ServerSettings.changes(from: acme.settingDigests, to: more.settingDigests)
        #expect(changes.changed == ["tls.acme"])
        #expect(changes.restartRequired.isEmpty)
        more.tls?.port = 9443
        #expect(more.restartOnlyChanges(comparedTo: acme) == ["tls.port"])
    }

    @Test func frontAnswersChallengesAndRedirectsOnlyWhenAsked() async throws {
        let store = HTTP01ChallengeStore()
        try store.add(token: "tok_1", keyAuthorization: "tok_1.thumb")
        let plain = try parse(acmeJSON(#""agreeToTerms": true, "domains": ["a.example"]"#)).settings
        #expect(plain.acmeFront(challenges: store).inner.wrapped == nil)
        let redirecting = try parse(acmeJSON(#""agreeToTerms": true, "domains": ["a.example"], "redirectHTTP": 8443"#)).settings
        #expect(redirecting.acmeFront(challenges: store).inner.wrapped?.port == 8443)
        #expect(ServerSettings().acmeFront(challenges: store).inner.wrapped == nil)
    }

    /// #0262: the redirect with a certificate from anywhere.
    @Test func redirectWithoutACME() throws {
        func tls(_ extra: String) throws -> ServerSettings {
            try parse(#"{"tls": {"identity": "a.p12", "password": "x"\#(extra)}}"#).settings
        }
        let plain = try tls("")
        #expect(plain.httpsRedirect.wrapped == nil)
        #expect(try tls(#", "redirectHTTP": false"#).httpsRedirect.wrapped == nil)
        #expect(try tls(#", "redirectHTTP": true"#).httpsRedirect.wrapped?.port == 443)
        let custom = try tls(#", "redirectHTTP": 8443"#)
        #expect(custom.httpsRedirect.wrapped?.port == 8443)
        #expect(try parse(#"{"tls": {"identity": "c.pem", "key": "k.pem", "redirectHTTP": true}}"#).settings.httpsRedirect.wrapped?.port == 443)
        for bad in ["0", "70000", "\"443\""] {
            #expect(throws: ConfigFileError.self) { try tls(", \"redirectHTTP\": \(bad)") }
        }
        // It reloads without a restart.
        #expect(custom.restartOnlyChanges(comparedTo: plain).isEmpty)
        let changes = ServerSettings.changes(from: plain.settingDigests, to: custom.settingDigests)
        #expect(changes.changed == ["tls.redirectHTTP"])
        #expect(changes.restartRequired.isEmpty)
        // Next to `acme`, either place works.
        let acme = try parse(#"{"tls": {"redirectHTTP": 8443, "acme": {"agreeToTerms": true, "domains": ["a.example"]}}}"#).settings
        #expect(acme.acmeFront(challenges: HTTP01ChallengeStore()).inner.wrapped?.port == 8443)
    }

    @Test func statusFileRecordsTheCertificate() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var status = ServerStatus(pid: 1, started: now, config: "/c.json", configSHA256: nil, arguments: [], settings: [:])
        let data = try JSONEncoder().encode(status)
        // Files from before #0152 decode (no certificate keys).
        #expect(try JSONDecoder().decode(ServerStatus.self, from: data).certificate == nil)
        let certificate = ServerStatus.Certificate(from: [
            "names": ["a.example"], "directory": "https://ca/dir", "stateDirectory": "/s", "isPlaceholder": false,
            "certificateNames": ["a.example"], "issuer": "R11, Let's Encrypt", "serial": "0a0b",
            "notAfter": "2027-01-15T08:00:00Z", "nextRenewal": "2026-12-26T08:00:00Z",
            "renewalBasis": "one third of the lifetime remaining", "consecutiveFailures": 0,
        ])
        status.certificate = certificate
        status.certificateRequests = 1
        status.lastCertificateRequest = .init(time: now, force: true, result: .renewed, message: "renewed")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(ServerStatus.self, from: encoder.encode(status)) == status)
        #expect(certificate.summary == "a.example from R11, Let's Encrypt, expires 2027-01-15T08:00:00Z, next renewal 2026-12-26T08:00:00Z")
        #expect(certificate.lines.contains("issuer: R11, Let's Encrypt"))
        #expect(certificate.lines.contains("next renewal: 2026-12-26T08:00:00Z (one third of the lifetime remaining)"))
        #expect(certificate.lines.contains("last error: none"))
    }
}

extension ServerStatus.Certificate {
    /// From status-file JSON, the way `photon cert status` reads it.
    init(from object: [String: Any]) {
        let data = try! JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self = try! decoder.decode(ServerStatus.Certificate.self, from: data)
    }
}
