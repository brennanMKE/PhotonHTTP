import Auth
import Synchronization

/// A setting that can't work, found when the server starts.
public struct SignInConfigurationError: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}

/// An identity provider and this app's registration there.
public struct ProviderConfiguration: Sendable {
    /// Names the provider in this site's addresses (`/sign-in/NAME`): lowercase letters, digits
    /// and `-`.
    public let name: String
    /// What people see when there are several providers.
    public let displayName: String
    /// The provider's issuer address, exactly as it writes it.
    public let issuer: String
    public let clientID: String
    /// `nil` for a public client, which has PKCE alone.
    let clientSecret: String?
    /// `openid` is always asked for.
    public let scopes: [String]
    let allowsInsecureLoopback: Bool

    /// - Parameter allowsInsecureLoopback: accept `http` for `127.0.0.1`, `[::1]` and
    ///   `localhost`, for a provider on this machine during development.
    public init(name: String, displayName: String? = nil, issuer: String, clientID: String, clientSecret: String? = nil,
                scopes: [String] = [], allowsInsecureLoopback: Bool = false) throws(SignInConfigurationError) {
        guard !name.isEmpty, name.utf8.count <= 64,
              name.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }) else {
            throw SignInConfigurationError("provider name \"\(name)\" must be lowercase letters, digits and \"-\"")
        }
        guard EndpointURL.isAllowed(issuer, insecureLoopback: allowsInsecureLoopback), !issuer.contains("?") else {
            throw SignInConfigurationError("provider \"\(name)\": the issuer must be an https address without a query")
        }
        guard !clientID.isEmpty, clientSecret != "" else {
            throw SignInConfigurationError("provider \"\(name)\": the client ID and secret can't be empty")
        }
        guard scopes.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x5C } }) else {
            throw SignInConfigurationError("provider \"\(name)\": a scope is empty or has a character that isn't allowed")
        }
        self.name = name
        self.displayName = displayName ?? name
        self.issuer = issuer
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.scopes = ["openid"] + scopes.filter { $0 != "openid" }
        self.allowsInsecureLoopback = allowsInsecureLoopback
    }
}

/// Why the provider's side of a sign-in failed.
public enum ProviderError: Error, Sendable, Equatable {
    /// No answer, or one that isn't usable: what was asked for and what went wrong.
    case unreachable(String)
    /// The settings document names another issuer.
    case issuerMismatch
    /// The settings document is malformed, or has an address that isn't allowed.
    case badSettings
    case badKeys(ProviderKeyError)
    /// The provider refused the code, with its OAuth error code when it gave a well-formed one.
    case codeRefused(String?)
    case badTokenResponse
    case badToken(IDTokenError)
}

/// The parts of `/.well-known/openid-configuration` a sign-in needs (OpenID Connect Discovery §3).
struct ProviderSettings: Sendable, Equatable {
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var keysAddress: String
    /// How the client proves itself at the token endpoint; the default is HTTP Basic.
    var acceptsBasic: Bool
    var acceptsPost: Bool
    /// The provider adds `iss` to its answers (RFC 9207), so an answer without it is refused.
    var sendsIssuer: Bool

    init(json: [UInt8], issuer: String, insecureLoopback: Bool) throws(ProviderError) {
        let named: String
        do throws(IDTokenError) {
            let members = try JSONMembers(json, names: [
                "issuer", "authorization_endpoint", "token_endpoint", "jwks_uri",
                "token_endpoint_auth_methods_supported", "authorization_response_iss_parameter_supported",
            ])
            named = try members.requiredString("issuer")
            authorizationEndpoint = try members.requiredString("authorization_endpoint")
            tokenEndpoint = try members.requiredString("token_endpoint")
            keysAddress = try members.requiredString("jwks_uri")
            let methods = members["token_endpoint_auth_methods_supported"] == nil
                ? ["client_secret_basic"] : try members.strings("token_endpoint_auth_methods_supported")
            acceptsBasic = methods.contains("client_secret_basic")
            acceptsPost = methods.contains("client_secret_post")
            sendsIssuer = members.isTrue("authorization_response_iss_parameter_supported")
        } catch {
            throw .badSettings
        }
        // Otherwise one provider could answer in another's name (Discovery §4.3).
        guard named == issuer else { throw .issuerMismatch }
        for address in [authorizationEndpoint, tokenEndpoint, keysAddress] {
            guard EndpointURL.isAllowed(address, insecureLoopback: insecureLoopback) else { throw .badSettings }
        }
    }
}

/// Talks to one provider: its settings, its keys, and codes for tokens.
///
/// Settings and keys are cached behind a lock that only someone in the middle of signing in
/// takes, never an ordinary request, and never across an `await`.
final class ProviderClient: Sendable {
    /// How long settings and keys are used before they are fetched again.
    static let cacheLifetime: Int64 = 3600
    /// Least time between two fetches of the keys for an unknown key id, and after a failure.
    static let keysInterval: Int64 = 60
    static let failurePause: Int64 = 5

    private struct Cached<Value: Sendable>: Sendable {
        var value: Value
        var fetchedAt: Int64
    }

    private struct State {
        var settings: Cached<ProviderSettings>?
        var keys: Cached<ProviderKeySet>?
        /// The last failure. A provider that is down isn't asked again for every visitor.
        var failure: Cached<ProviderError>?
    }

    let configuration: ProviderConfiguration
    let transport: any ProviderTransport
    let clock: AuthClock
    private let state = Mutex(State())

    init(_ configuration: ProviderConfiguration, transport: any ProviderTransport, clock: AuthClock) {
        self.configuration = configuration
        self.transport = transport
        self.clock = clock
    }

    func settings() async throws(ProviderError) -> ProviderSettings {
        let now = clock.now()
        let (cached, failure) = state.withLock { state in (state.settings, state.failure) }
        if let cached, Self.isFresh(cached.fetchedAt, now, Self.cacheLifetime) { return cached.value }
        if let failure, Self.isFresh(failure.fetchedAt, now, Self.failurePause) { throw failure.value }
        do throws(ProviderError) {
            let issuer = configuration.issuer
            let base = issuer.hasSuffix("/") ? String(issuer.dropLast()) : issuer
            let json = try await fetch(base + "/.well-known/openid-configuration", what: "settings")
            let settings = try ProviderSettings(json: json, issuer: issuer, insecureLoopback: configuration.allowsInsecureLoopback)
            state.withLock { state in
                state.settings = Cached(value: settings, fetchedAt: now)
                state.failure = nil
            }
            return settings
        } catch {
            state.withLock { $0.failure = Cached(value: error, fetchedAt: now) }
            throw error
        }
    }

    /// The keys, fetched when there are none younger than `maximumAge`.
    func keys(maximumAge: Int64 = cacheLifetime) async throws(ProviderError) -> ProviderKeySet {
        let now = clock.now()
        if let cached = state.withLock({ $0.keys }), Self.isFresh(cached.fetchedAt, now, maximumAge) { return cached.value }
        let json = try await fetch(try await settings().keysAddress, what: "keys")
        let keys: ProviderKeySet
        do { keys = try ProviderKeySet(json: json) } catch { throw .badKeys(error) }
        state.withLock { $0.keys = Cached(value: keys, fetchedAt: now) }
        return keys
    }

    /// Trades the code from the provider's answer for a checked ID token.
    func redeem(code: String, verifier: String, redirectURI: String, nonce: String,
                maximumAge: Int64?) async throws(ProviderError) -> IDToken {
        let settings = try await settings()
        var form = [("grant_type", "authorization_code"), ("code", code), ("redirect_uri", redirectURI), ("code_verifier", verifier)]
        var authorization: String?
        if let secret = configuration.clientSecret, settings.acceptsBasic {
            // RFC 6749 §2.3.1: both parts are form-encoded before they are joined.
            let pair = FormEncoding.encode(configuration.clientID) + ":" + FormEncoding.encode(secret)
            authorization = "Basic " + Base64.encode(Array(pair.utf8), alphabet: .standard, padded: true)
        } else if let secret = configuration.clientSecret {
            guard settings.acceptsPost else { throw .badSettings }
            form += [("client_id", configuration.clientID), ("client_secret", secret)]
        } else {
            form.append(("client_id", configuration.clientID))
        }
        let response = try await send(ProviderRequest(url: settings.tokenEndpoint, form: FormEncoding.encode(form),
                                                      authorization: authorization), what: "token")
        guard response.status == 200 else {
            let error = try? JSONMembers(response.body, names: ["error"]).string("error")
            throw .codeRefused(error.flatMap { Self.isPlainCode($0) ? $0 : nil })
        }
        guard let token = try? JSONMembers(response.body, names: ["id_token"]).requiredString("id_token") else { throw .badTokenResponse }

        let validator = IDTokenValidator(issuer: configuration.issuer, clientID: configuration.clientID)
        func check(_ keys: ProviderKeySet) throws(IDTokenError) -> IDToken {
            try validator.validate(token, keys: keys, nonce: nonce, maximumAge: maximumAge, now: clock.now())
        }
        let known = try await keys()
        do throws(IDTokenError) {
            return try check(known)
        } catch {
            guard error == .unknownKey else { throw .badToken(error) }
        }
        // The provider may have changed its keys.
        let fetched = try await keys(maximumAge: Self.keysInterval)
        do throws(IDTokenError) { return try check(fetched) } catch { throw .badToken(error) }
    }

    private static func isFresh(_ time: Int64, _ now: Int64, _ lifetime: Int64) -> Bool {
        now >= time && now - time < lifetime
    }

    /// An OAuth error code that is safe to log: short, plain characters.
    static func isPlainCode(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.count <= 64 && text.utf8.allSatisfy {
            (0x61...0x7A).contains($0) || (0x41...0x5A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x5F || $0 == 0x2D
        }
    }

    private func fetch(_ url: String, what: String) async throws(ProviderError) -> [UInt8] {
        let response = try await send(ProviderRequest(url: url), what: what)
        guard response.status == 200 else { throw .unreachable("\(what): status \(response.status)") }
        return response.body
    }

    private func send(_ request: ProviderRequest, what: String) async throws(ProviderError) -> ProviderResponse {
        do {
            return try await transport.send(request)
        } catch {
            throw .unreachable("\(what): \(error)")
        }
    }
}

/// Which addresses a provider may use.
enum EndpointURL {
    /// An absolute `https` address of printable ASCII without user info or fragment; with
    /// `insecureLoopback`, also `http` to this machine.
    static func isAllowed(_ address: String, insecureLoopback: Bool) -> Bool {
        guard address.utf8.count <= 2048,
              address.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && !#""<>\^`{|}#"#.utf8.contains($0) }) else { return false }
        let secure = address.hasPrefix("https://")
        guard secure || (insecureLoopback && address.hasPrefix("http://")) else { return false }
        let authority = address.dropFirst(secure ? 8 : 7).prefix { $0 != "/" && $0 != "?" }
        guard !authority.isEmpty, !authority.contains("@") else { return false }
        if secure { return !authority.hasPrefix(":") }
        return ["127.0.0.1", "[::1]", "localhost"].contains { authority == $0 || authority.hasPrefix($0 + ":") }
    }
}

/// `application/x-www-form-urlencoded`, also used for query strings.
enum FormEncoding {
    static func encode(_ text: String) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var output: [UInt8] = []
        for byte in text.utf8 {
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: output.append(byte)
            default: output += [0x25, digits[Int(byte >> 4)], digits[Int(byte & 15)]]
            }
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func encode(_ fields: [(String, String)]) -> String {
        fields.map { encode($0.0) + "=" + encode($0.1) }.joined(separator: "&")
    }

    /// The fields of a query, or `nil` when an escape is malformed or a name appears twice.
    static func decode(_ query: String) -> [String: String]? {
        var fields: [String: String] = [:]
        for pair in query.utf8.split(separator: UInt8(ascii: "&")) {
            let parts = pair.split(separator: UInt8(ascii: "="), maxSplits: 1, omittingEmptySubsequences: false)
            guard let name = unescape(parts[0]), let value = parts.count == 2 ? unescape(parts[1]) : "",
                  fields.updateValue(value, forKey: name) == nil else { return nil }
        }
        return fields
    }

    private static func unescape(_ text: Substring.UTF8View) -> String? {
        var output: [UInt8] = []
        var rest = text[...]
        while let byte = rest.popFirst() {
            switch byte {
            case UInt8(ascii: "+"): output.append(0x20)
            case UInt8(ascii: "%"):
                guard let high = rest.popFirst().flatMap(hex), let low = rest.popFirst().flatMap(hex) else { return nil }
                output.append(high << 4 | low)
            default: output.append(byte)
            }
        }
        return String(validating: output, as: UTF8.self)
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x37
        case 0x61...0x66: byte - 0x57
        default: nil
        }
    }
}
