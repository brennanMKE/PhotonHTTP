#if canImport(Darwin)
import Darwin
#endif
public import ACME
import Foundation
public import HTTPCore

// `tls.acme` (#0152): the server obtains and renews its certificate with the built-in ACME
// client (#0149–#0151) instead of reading `tls.identity`. Parsing and validation live here;
// the executable builds the certificate manager and the challenge middleware from them.

extension ServerSettings {
    /// `"tls": {"acme": {…}, "port": 8443}`: a certificate from Let's Encrypt (or another ACME
    /// CA), obtained over HTTP-01 on the cleartext port and renewed in the background.
    public struct ACMESettings: Sendable, Equatable {
        /// What HTTPS serves before the first certificate is issued.
        public enum Startup: String, Sendable, Equatable, CaseIterable {
            /// A self-signed placeholder for the names, replaced once the certificate arrives.
            case placeholder
            /// No HTTPS (or HTTP/3) listener until the certificate arrives; the cleartext port
            /// serves (and answers the challenges) meanwhile.
            case wait
        }

        /// Contact URLs for the account (`email` becomes `mailto:` URLs). Optional.
        public var contact: [String] = []
        /// Names on the certificate; `nil` takes every name in ``ServerSettings/hosts``.
        public var domains: [String]?
        /// `letsencrypt`, `letsencrypt-staging`, or the directory URL of another CA.
        public var directory: String = "letsencrypt"
        /// The CA's terms of service are accepted; must be true.
        public var agreeToTerms = false
        /// Keys, certificate chain and metadata (folder `0700`, files `0600`). Relative paths
        /// are resolved against the config file's folder when the file is read. Default `acme`.
        public var stateDirectory: String = "acme"
        /// An ACME profile, for example Let's Encrypt's `shortlived`.
        public var profile: String?
        /// Redirect cleartext requests (other than challenges) to HTTPS on this port; `nil`
        /// (the default) serves the site on the cleartext port too. `true` in the file is 443.
        public var redirectHTTP: UInt16?
        /// See ``Startup``. Default ``Startup/placeholder``.
        public var startup: Startup = .placeholder
        /// External account binding (ZeroSSL, Google Trust Services, …).
        public var externalAccountBinding: ExternalAccountBinding?
        /// PEM file of root certificates to trust for the CA's directory instead of the
        /// system's (a private CA or Pebble). Resolved like ``stateDirectory``.
        public var caCertificates: String?

        /// A CA-issued key ID and HMAC key (base64url).
        public struct ExternalAccountBinding: Sendable, Equatable {
            public var keyID: String
            /// The HMAC key, or the environment variable holding it (`hmacKeyEnv`).
            public var hmacKey: TLSSettings.Password

            public init(keyID: String, hmacKey: TLSSettings.Password) {
                self.keyID = keyID
                self.hmacKey = hmacKey
            }
        }

        public init() {}

        /// The directory URL ``directory`` names.
        public var directoryURL: ACMEDirectoryURL {
            switch directory {
            case "letsencrypt": .letsEncrypt
            case "letsencrypt-staging": .letsEncryptStaging
            default: ACMEDirectoryURL(directory)
            }
        }
    }

    /// The names the ACME certificate covers: `tls.acme.domains`, else every name in
    /// ``hosts`` (lowercased, without duplicates). Empty without `tls.acme`.
    public var acmeNames: [String] {
        guard let acme = tls?.acme else { return [] }
        var seen = Set<String>()
        return (acme.domains ?? hosts.flatMap(\.names)).map { $0.lowercased() }.filter { seen.insert($0).inserted }
    }

    /// Checks `tls.acme` as a whole (its names may come from `hosts`): at least one name,
    /// every name one HTTP-01 can validate, and the terms of service accepted.
    public func validateACME() throws(ConfigFileError) {
        guard let acme = tls?.acme else { return }
        if let reason = ACMECrypto.unavailableReason {   // Linux without OpenSSL (#0165)
            throw ConfigFileError(key: "tls.acme", "\"tls.acme\" is not available: \(reason)")
        }
        let fromHosts = acme.domains == nil
        let key = fromHosts ? "hosts" : "tls.acme.domains"
        let names = acmeNames
        if names.isEmpty {
            throw ConfigFileError(key: "tls.acme.domains", fromHosts
                ? "\"tls.acme.domains\" is not set and \"hosts\" names no site: list the names the certificate is for, for example \"domains\": [\"example.com\", \"www.example.com\"]"
                : "\"tls.acme.domains\" must list at least one name")
        }
        for name in names {
            if name.hasPrefix("*.") {
                throw ConfigFileError(key: key, "\"\(key)\": \(name) is a wildcard; HTTP-01 cannot validate wildcards (they need DNS-01)"
                    + (fromHosts ? ", so set \"tls.acme.domains\" to the names to cover" : "; list each name")
                    + ", or get the certificate with certbot and DNS-01 and use \"tls.identity\" (docs/guide/running-on-a-mac.md)")
            }
            guard Self.isCertificateName(name) else {
                throw ConfigFileError(key: key, "\"\(key)\": \(name) is not a host name or IP address (no scheme, port or path)")
            }
        }
        guard acme.agreeToTerms else {
            throw ConfigFileError(key: "tls.acme.agreeToTerms",
                                  "\"tls.acme.agreeToTerms\" must be true: read the CA's terms of service (Let's Encrypt: https://letsencrypt.org/repository/) and set it to accept them")
        }
    }

    /// A DNS name (letters, digits, hyphens, dots; labels 1–63 bytes) or an IP literal.
    static func isCertificateName(_ name: String) -> Bool {
        if name.contains(":") {   // IPv6
            var address = in6_addr()
            return inet_pton(AF_INET6, name, &address) == 1
        }
        guard !name.isEmpty, name.utf8.count <= 253 else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
                && label.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x2D || $0 == 0x5F }
        }
    }

    /// The certificate manager's configuration for `tls.acme`, reading `hmacKeyEnv` from
    /// `environment`. `nil` without `tls.acme`.
    public func acmeConfiguration(environment: [String: String]) throws(ConfigFileError) -> ACMECertificateManager.Configuration? {
        guard let acme = tls?.acme else { return nil }
        try validateACME()
        var configuration = ACMECertificateManager.Configuration(
            names: acmeNames, directory: acme.directoryURL,
            stateDirectory: Self.resolve(acme.stateDirectory, against: baseDirectory))
        configuration.termsOfServiceAgreed = acme.agreeToTerms
        configuration.contact = acme.contact
        configuration.profile = acme.profile
        configuration.startup = acme.startup == .wait ? .wait : .placeholder
        if let binding = acme.externalAccountBinding {
            let key: String
            switch binding.hmacKey {
            case .literal(let text):
                key = text
            case .environment(let name):
                guard let text = environment[name] else {
                    throw ConfigFileError(key: "tls.acme.externalAccountBinding.hmacKeyEnv",
                                          "\"tls.acme.externalAccountBinding.hmacKeyEnv\": environment variable \(name) is not set")
                }
                key = text
            }
            guard let eab = ACMEExternalAccountBinding(keyID: binding.keyID, base64URLMacKey: key) else {
                throw ConfigFileError(key: "tls.acme.externalAccountBinding.hmacKey",
                                      "\"tls.acme.externalAccountBinding.hmacKey\" is not a base64url key (copy it as the CA shows it)")
            }
            configuration.externalAccountBinding = eab
        }
        return configuration
    }

    /// The roots of `tls.acme.caCertificates` (DER), or `[]` for the system's trust.
    public func acmeTrustAnchors() throws(ConfigFileError) -> [[UInt8]] {
        guard let file = tls?.acme?.caCertificates else { return [] }
        let path = Self.resolve(file, against: baseDirectory)
        guard let data = FileManager.default.contents(atPath: path) else {
            throw ConfigFileError(key: "tls.acme.caCertificates", "\"tls.acme.caCertificates\": cannot read \(path)")
        }
        let roots: [[UInt8]]
        do {
            roots = try PEM.certificates(in: String(decoding: data, as: UTF8.self))
        } catch {
            throw ConfigFileError(key: "tls.acme.caCertificates", "\"tls.acme.caCertificates\": \(path) is not a PEM certificate file: \(error)")
        }
        guard !roots.isEmpty else {
            throw ConfigFileError(key: "tls.acme.caCertificates", "\"tls.acme.caCertificates\": \(path) holds no certificate")
        }
        return roots
    }

    /// The ACME front of the chain (#0150): challenge answers first, then (with
    /// `tls.acme.redirectHTTP`) the redirect of every other cleartext request to HTTPS. Pass it
    /// to ``makeHandler(environment:front:)``; `challenges` is the store the certificate
    /// manager presents tokens to. Without `redirectHTTP` the redirect step passes through.
    public func acmeFront(challenges: HTTP01ChallengeStore) -> ComposedMiddleware<ACMEChallengeMiddleware, OptionalMiddleware<HTTPSRedirect>> {
        ComposedMiddleware(outer: ACMEChallengeMiddleware(store: challenges),
                           inner: httpsRedirect)
    }

    /// The redirect of cleartext requests to HTTPS (`tls.redirectHTTP`, #0262, or
    /// `tls.acme.redirectHTTP`); passes everything through when neither is set. ACME HTTP-01
    /// challenge paths are never redirected.
    public var httpsRedirect: OptionalMiddleware<HTTPSRedirect> {
        OptionalMiddleware((tls?.redirectHTTP ?? tls?.acme?.redirectHTTP).map { HTTPSRedirect(port: $0) })
    }
}

extension Parser {
    /// `tls.redirectHTTP` and `tls.acme.redirectHTTP`: `true` is port 443, `false` no redirect.
    mutating func redirectHTTP(_ element: Any, _ path: String) throws(ConfigFileError) -> UInt16? {
        if Parser.isBool(element) { return try bool(element, path) ? 443 : nil }
        let expectation = "must be true (redirect to port 443), false, or the HTTPS port to redirect to (1 to 65535)"
        guard !(element is String) else { throw fail(path, expectation) }
        let port = try number(element, path, expectation: expectation)
        guard let value = Int(exactly: port), (1...65535).contains(value) else { throw fail(path, expectation) }
        return UInt16(value)
    }

    /// `"acme": {"email": "…", "domains": […], "directory": "letsencrypt", "agreeToTerms": true,
    /// "stateDirectory": "acme", "profile": "…", "redirectHTTP": true, "startup": "placeholder",
    /// "externalAccountBinding": {"keyID": "…", "hmacKey": "…" | "hmacKeyEnv": "VAR"},
    /// "caCertificates": "root.pem"}`.
    mutating func acme(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.ACMESettings {
        let object = try dictionary(value, key, expectation: "must be an object such as {\"email\": \"you@example.com\", \"agreeToTerms\": true}")
        var acme = ServerSettings.ACMESettings()
        var contact: [String] = []
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            switch name {
            case "email":
                let emails = element is String ? [try string(element, path)] : try strings(element, path)
                for email in emails {
                    let parts = email.split(separator: "@", omittingEmptySubsequences: false)
                    guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                          !email.contains(where: { $0.isWhitespace || $0 == "," || $0 == ":" }) else {
                        throw fail(path, "must be an email address such as \"you@example.com\" (not \"\(email)\")")
                    }
                    contact.append("mailto:\(email)")
                }
            case "contact":
                for url in try strings(element, path) {
                    guard url.hasPrefix("mailto:"), url.count > 7 else {
                        throw fail(path, "must list mailto: URLs (not \"\(url)\"); or use \"email\"")
                    }
                    contact.append(url)
                }
            case "domains":
                let names = try strings(element, path)
                guard !names.isEmpty else { throw fail(path, "must list at least one name (leave it out to use the names in \"hosts\")") }
                acme.domains = names
            case "directory":
                let text = try string(element, path)
                let presets = "\"letsencrypt\", \"letsencrypt-staging\" or an https:// directory URL"
                if text != "letsencrypt" && text != "letsencrypt-staging" {
                    guard let url = URL(string: text), url.scheme == "https", url.host?.isEmpty == false else {
                        throw fail(path, "must be \(presets) (not \"\(text)\")")
                    }
                }
                acme.directory = text
            case "agreeToTerms":
                acme.agreeToTerms = try bool(element, path)
            case "stateDirectory":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must not be empty") }
                acme.stateDirectory = text
            case "profile":
                if element is NSNull { acme.profile = nil; continue }
                let text = try string(element, path)
                guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { throw fail(path, "must be a profile name such as \"shortlived\"") }
                acme.profile = text
            case "redirectHTTP":
                acme.redirectHTTP = try redirectHTTP(element, path)
            case "startup":
                let text = try string(element, path)
                guard let startup = ServerSettings.ACMESettings.Startup(rawValue: text) else {
                    throw fail(path, "must be \"placeholder\" (serve a self-signed certificate until the real one arrives) or \"wait\" (start HTTPS only once it has arrived)")
                }
                acme.startup = startup
            case "externalAccountBinding":
                acme.externalAccountBinding = try externalAccountBinding(element, path)
            case "caCertificates":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must not be empty") }
                acme.caCertificates = ServerSettings.resolve(text, against: settings.baseDirectory)
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        acme.contact = contact
        // Relative to the config file's folder, even when --root later moves baseDirectory.
        acme.stateDirectory = ServerSettings.resolve(acme.stateDirectory, against: settings.baseDirectory)
        return acme
    }

    mutating func externalAccountBinding(_ value: Any, _ key: String) throws(ConfigFileError) -> ServerSettings.ACMESettings.ExternalAccountBinding {
        let object = try dictionary(value, key, expectation: "must be an object {\"keyID\": \"…\", \"hmacKey\": \"…\"} (or \"hmacKeyEnv\")")
        var keyID: String?
        var hmacKey: ServerSettings.TLSSettings.Password?
        for name in object.keys.sorted() {
            let path = "\(key).\(name)"
            let element = object[name]!
            switch name {
            case "keyID":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must not be empty") }
                keyID = text
            case "hmacKey":
                if object["hmacKeyEnv"] != nil { throw fail(key, "must have \"hmacKey\" or \"hmacKeyEnv\", not both") }
                let text = try string(element, path)
                guard ACMEExternalAccountBinding(keyID: "k", base64URLMacKey: text) != nil else {
                    throw fail(path, "must be the base64url HMAC key the CA shows")
                }
                hmacKey = .literal(text)
            case "hmacKeyEnv":
                let text = try string(element, path)
                guard !text.isEmpty else { throw fail(path, "must name an environment variable") }
                hmacKey = .environment(text)
            default:
                warn("unknown key \"\(path)\" ignored")
            }
        }
        guard let keyID else { throw fail("\(key).keyID", "must be set to the key ID from the CA") }
        guard let hmacKey else { throw fail("\(key).hmacKey", "or \"\(key).hmacKeyEnv\" must be set") }
        return .init(keyID: keyID, hmacKey: hmacKey)
    }
}
