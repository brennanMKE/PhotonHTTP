import Auth

/// Who signed in: the provider and its id for the person. The two belong together: another
/// provider may use the same subject for someone else. An email address is no substitute, because
/// it can pass to another person.
public struct Identity: Sendable, Hashable {
    public let issuer: String
    public let subject: String

    public init(issuer: String, subject: String) {
        self.issuer = issuer
        self.subject = subject
    }
}

/// An ID token that passed every check of ``IDTokenValidator``.
public struct IDToken: Sendable, Equatable {
    public let identity: Identity
    /// `iat` and `exp`, seconds since 1970.
    public let issuedAt: Int64
    public let expiresAt: Int64
    /// `auth_time`: when the person last signed in at the provider, if it says so.
    public let authenticatedAt: Int64?
    /// For display. Never decide who someone is by it.
    public let email: String?
    /// True only when the provider says it checked that the address is the person's.
    public let isEmailVerified: Bool
    /// For display.
    public let name: String?
}

/// Why an ID token was refused.
public enum IDTokenError: Error, Sendable, Equatable {
    /// Not three base64url parts of JSON objects, a repeated member, a claim that is missing or
    /// of the wrong type, or longer than ``IDTokenValidator/maximumTokenLength``.
    case malformed
    /// `alg` is neither ES256 nor RS256, or the header has `crit`.
    case unsupportedAlgorithm
    /// No key of the provider fits. It may have changed its keys since they were fetched.
    case unknownKey
    case badSignature
    case issuerMismatch
    /// The token was made for another client.
    case audienceMismatch
    case expired
    /// `iat` or `nbf` is in the future.
    case notYetValid
    /// The token belongs to another sign-in.
    case nonceMismatch
    /// The person did not sign in recently enough, or the provider doesn't say when.
    case notFresh
}

/// Checks ID tokens of one provider, made for one client (OpenID Connect Core §3.1.3.7).
public struct IDTokenValidator: Sendable {
    /// Longest token accepted, bytes.
    public static let maximumTokenLength = 16 * 1024
    /// Longest `sub` (OpenID Connect Core §2).
    static let maximumSubjectLength = 255

    /// Compared exactly with `iss`.
    public let issuer: String
    public let clientID: String
    /// Clock difference allowed, seconds.
    public let leeway: Int64

    public init(issuer: String, clientID: String, leeway: Int64 = 60) {
        self.issuer = issuer
        self.clientID = clientID
        self.leeway = leeway
    }

    /// The checked token.
    ///
    /// - Parameters:
    ///   - nonce: the value sent with this sign-in.
    ///   - maximumAge: for a fresh sign-in: the most seconds since the person signed in at the
    ///     provider. `nil` accepts any time, or none.
    ///   - now: seconds since 1970.
    public func validate(_ token: String, keys: ProviderKeySet, nonce: String, maximumAge: Int64? = nil,
                         now: Int64) throws(IDTokenError) -> IDToken {
        guard token.utf8.count <= Self.maximumTokenLength else { throw .malformed }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let header = Base64.decode(String(parts[0]), alphabet: .url),
              let payload = Base64.decode(String(parts[1]), alphabet: .url),
              let signature = Base64.decode(String(parts[2]), alphabet: .url) else { throw .malformed }

        // The signature first: nothing the token says is used before it is known to be genuine.
        let headerMembers = try JSONMembers(header, names: ["alg", "kid", "crit"])
        guard headerMembers["crit"] == nil else { throw .unsupportedAlgorithm }
        guard let algorithm = SigningAlgorithm(rawValue: try headerMembers.requiredString("alg")) else { throw .unsupportedAlgorithm }
        guard let key = keys.key(id: try headerMembers.string("kid"), algorithm: algorithm) else { throw .unknownKey }
        guard key.isValidSignature(signature, for: Array("\(parts[0]).\(parts[1])".utf8)) else { throw .badSignature }

        let claims = try JSONMembers(payload, names: [
            "iss", "sub", "aud", "azp", "exp", "iat", "nbf", "nonce", "auth_time", "email", "email_verified", "name",
        ])
        guard try claims.requiredString("iss") == issuer else { throw .issuerMismatch }
        try checkAudience(claims)

        let expiresAt = try claims.requiredSeconds("exp"), issuedAt = try claims.requiredSeconds("iat")
        guard now < Self.sum(expiresAt, leeway) else { throw .expired }
        guard issuedAt <= Self.sum(now, leeway) else { throw .notYetValid }
        if let notBefore = try claims.seconds("nbf") {
            guard notBefore <= Self.sum(now, leeway) else { throw .notYetValid }
        }
        guard let tokenNonce = try claims.string("nonce"), ConstantTime.equals(Array(tokenNonce.utf8), Array(nonce.utf8)) else {
            throw .nonceMismatch
        }
        let authenticatedAt = try claims.seconds("auth_time")
        if let maximumAge {
            guard let authenticatedAt, authenticatedAt <= Self.sum(now, leeway),
                  now <= Self.sum(authenticatedAt, Self.sum(maximumAge, leeway)) else { throw .notFresh }
        }

        let subject = try claims.requiredString("sub")
        guard !subject.isEmpty, subject.utf8.count <= Self.maximumSubjectLength,
              subject.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { throw .malformed }
        return IDToken(identity: Identity(issuer: issuer, subject: subject), issuedAt: issuedAt, expiresAt: expiresAt,
                       authenticatedAt: authenticatedAt, email: claims.displayString("email"),
                       isEmailVerified: claims.isTrue("email_verified"), name: claims.displayString("name"))
    }

    /// `aud` must name our client. With other audiences beside it, or whenever `azp` is there,
    /// `azp` must be our client too: the token was made for us, not only to be shown to us.
    private func checkAudience(_ claims: JSONMembers) throws(IDTokenError) {
        let audiences = try claims.strings("aud")
        guard audiences.contains(clientID) else { throw .audienceMismatch }
        let party = try claims.string("azp")
        guard party == clientID || (party == nil && audiences.count == 1) else { throw .audienceMismatch }
    }

    private static func sum(_ a: Int64, _ b: Int64) -> Int64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? (b < 0 ? .min : .max) : sum
    }
}

/// Chosen members of one JSON object. A chosen name that appears twice makes it malformed:
/// readers that disagree about which one counts are a way around the checks.
struct JSONMembers {
    private let bytes: [UInt8]
    private var values: [String: JSONScanner.Value] = [:]

    init(_ bytes: [UInt8], names: Set<String>) throws(IDTokenError) {
        self.bytes = bytes
        var values: [String: JSONScanner.Value] = [:]
        let wellFormed = bytes.withUnsafeBufferPointer { buffer in
            var scanner = JSONScanner(buffer)
            return scanner.forEachMember { name, value in
                guard let name = JSONScanner.decodedString(name, in: buffer) else { return false }
                guard names.contains(name) else { return true }
                return values.updateValue(value, forKey: name) == nil
            }
        }
        guard wellFormed else { throw .malformed }
        self.values = values
    }

    subscript(name: String) -> JSONScanner.Value? { values[name] }

    /// The string `name`, `nil` when absent.
    func string(_ name: String) throws(IDTokenError) -> String? {
        guard let value = values[name] else { return nil }
        guard value.kind == .string, let text = decoded(value) else { throw .malformed }
        return text
    }

    func requiredString(_ name: String) throws(IDTokenError) -> String {
        guard let text = try string(name) else { throw .malformed }
        return text
    }

    /// A string, or an array of strings.
    func strings(_ name: String) throws(IDTokenError) -> [String] {
        guard let value = values[name] else { throw .malformed }
        guard value.kind == .array else { return [try requiredString(name)] }
        var list: [String] = []
        let ok = bytes.withUnsafeBufferPointer { buffer in
            JSONScanner.forEachElement(of: value, in: buffer) { element in
                guard element.kind == .string, let text = JSONScanner.decodedString(element, in: buffer) else { return false }
                list.append(text)
                return true
            }
        }
        guard ok else { throw .malformed }
        return list
    }

    func seconds(_ name: String) throws(IDTokenError) -> Int64? {
        guard let value = values[name] else { return nil }
        guard let seconds = bytes.withUnsafeBufferPointer({ JSONScanner.seconds(value, in: $0) }), seconds >= 0 else { throw .malformed }
        return seconds
    }

    func requiredSeconds(_ name: String) throws(IDTokenError) -> Int64 {
        guard let seconds = try seconds(name) else { throw .malformed }
        return seconds
    }

    /// A string only shown to people: `nil` when it is of another type.
    func displayString(_ name: String) -> String? {
        values[name].flatMap { $0.kind == .string ? decoded($0) : nil }
    }

    /// `true`, or `"true"`, which Apple and some others send.
    func isTrue(_ name: String) -> Bool {
        guard let value = values[name] else { return false }
        if value.kind == .boolean { return bytes[value.start] == UInt8(ascii: "t") }
        return value.kind == .string && decoded(value) == "true"
    }

    private func decoded(_ value: JSONScanner.Value) -> String? {
        bytes.withUnsafeBufferPointer { JSONScanner.decodedString(value, in: $0) }
    }
}
