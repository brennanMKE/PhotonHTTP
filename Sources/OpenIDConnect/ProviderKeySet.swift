import Auth

/// How an identity provider signs ID tokens. Nothing else is accepted: not `none`, and not the
/// HMAC algorithms, whose key would be the public key in an algorithm-confusion attack.
public enum SigningAlgorithm: String, Sendable, Hashable {
    /// ECDSA on P-256 with SHA-256 (RFC 7518 §3.4).
    case es256 = "ES256"
    /// RSA PKCS#1 v1.5 with SHA-256 (RFC 7518 §3.3).
    case rs256 = "RS256"
}

/// Why a provider's key set was refused.
public enum ProviderKeyError: Error, Sendable, Equatable, CustomStringConvertible {
    /// Not a JSON key set, or a key with missing, repeated or badly encoded members.
    case malformed
    /// More than ``ProviderKeySet/maximumLength`` bytes or ``ProviderKeySet/maximumKeys`` keys.
    case tooLarge
    /// Two usable keys have the same `kid` and algorithm.
    case duplicateKeyID
    /// This build has no library to check signatures with (Linux without the OpenSSL trait).
    case unavailable

    public var description: String {
        switch self {
        case .malformed: "the provider's key set is not valid"
        case .tooLarge: "the provider's key set is too large"
        case .duplicateKeyID: "the provider's key set uses a key id twice"
        case .unavailable: "this build cannot check signatures: it was built without OpenSSL"
        }
    }
}

/// One public key of a provider. The key decides the algorithm, so a token can't choose it.
public struct ProviderKey: Sendable {
    /// `kid`, when the provider names its keys.
    public let id: String?
    public let algorithm: SigningAlgorithm
    let publicKey: PlatformPublicKey

    /// True when `signature` (as in a JWS: raw `r || s` for ES256) is this key's signature over
    /// `message`.
    public func isValidSignature(_ signature: [UInt8], for message: [UInt8]) -> Bool {
        publicKey.isValidSignature(signature, for: message)
    }
}

/// The public keys an identity provider signs ID tokens with: a JSON Web Key Set (RFC 7517 §5).
/// Immutable, so it can be read from any task without a lock.
public struct ProviderKeySet: Sendable {
    /// Largest key set accepted, bytes.
    public static let maximumLength = 256 * 1024
    /// Most keys accepted, counting those of kinds that are skipped.
    public static let maximumKeys = 64

    /// The usable keys: P-256, and RSA of 2048 to 4096 bits. Other kinds are skipped, as
    /// RFC 7517 §5 asks, and so are keys meant for encryption.
    public let keys: [ProviderKey]

    public init(json: [UInt8]) throws(ProviderKeyError) {
        guard json.count <= Self.maximumLength else { throw .tooLarge }
        let result: Result<[ProviderKey], ProviderKeyError> = json.withUnsafeBufferPointer { bytes in
            do throws(ProviderKeyError) { return .success(try Self.read(bytes)) } catch { return .failure(error) }
        }
        keys = try result.get()
    }

    /// The key that must have signed a token whose header has this `kid` and `alg`. Without a
    /// `kid`, only when exactly one key fits.
    public func key(id: String?, algorithm: SigningAlgorithm) -> ProviderKey? {
        let fitting = keys.filter { $0.algorithm == algorithm && (id == nil || $0.id == id) }
        return fitting.count == 1 ? fitting[0] : nil
    }

    private static func read(_ bytes: UnsafeBufferPointer<UInt8>) throws(ProviderKeyError) -> [ProviderKey] {
        var scanner = JSONScanner(bytes)
        var list: JSONScanner.Value?
        let wellFormed = scanner.forEachMember { name, value in
            guard JSONScanner.string(name, in: bytes, equals: "keys") else { return true }
            guard list == nil, value.kind == .array else { return false }
            list = value
            return true
        }
        guard wellFormed, let list else { throw .malformed }

        var members: [JSONScanner.Value] = []
        var tooMany = false
        let listed = JSONScanner.forEachElement(of: list, in: bytes) { element in
            guard element.kind == .object else { return false }
            guard members.count < maximumKeys else { tooMany = true; return false }
            members.append(element)
            return true
        }
        guard !tooMany else { throw .tooLarge }
        guard listed else { throw .malformed }

        var keys: [ProviderKey] = []
        for member in members {
            guard let key = try readKey(member, in: bytes) else { continue }
            guard !keys.contains(where: { $0.id == key.id && $0.algorithm == key.algorithm }) else { throw .duplicateKeyID }
            keys.append(key)
        }
        return keys
    }

    /// The key in the object `value`, or `nil` when it is of a kind or for a use we skip.
    private static func readKey(_ value: JSONScanner.Value,
                                in bytes: UnsafeBufferPointer<UInt8>) throws(ProviderKeyError) -> ProviderKey? {
        var fields: [String: String] = [:]
        var scanner = JSONScanner(bytes, from: value.start, to: value.end)
        let wellFormed = scanner.forEachMember { name, value in
            guard let name = JSONScanner.decodedString(name, in: bytes) else { return false }
            guard ["kty", "kid", "use", "alg", "crv", "x", "y", "n", "e"].contains(name) else { return true }
            guard fields[name] == nil, let text = JSONScanner.decodedString(value, in: bytes), value.kind == .string else { return false }
            fields[name] = text
            return true
        }
        guard wellFormed, let type = fields["kty"] else { throw .malformed }
        if let use = fields["use"], use != "sig" { return nil }

        let algorithm: SigningAlgorithm
        switch type {
        case "EC" where fields["crv"] == "P-256": algorithm = .es256
        case "RSA": algorithm = .rs256
        default: return nil
        }
        // A key set aside for another algorithm (RS512, PS256) is not used for ours.
        if let named = fields["alg"], named != algorithm.rawValue { return nil }

        let publicKey: PlatformPublicKey
        switch algorithm {
        case .es256:
            guard let x = decode(fields["x"]), let y = decode(fields["y"]), x.count == 32, y.count == 32 else { throw .malformed }
            publicKey = try PlatformPublicKey(p256X: x, y: y)
        case .rs256:
            guard let n = decode(fields["n"]).map(magnitude), let e = decode(fields["e"]).map(magnitude),
                  let first = n.first, let nLast = n.last, let eLast = e.last, nLast & 1 == 1 else { throw .malformed }
            let bits = n.count * 8 - first.leadingZeroBitCount
            guard bits >= 2048, bits <= 4096 else { return nil }
            // Odd, at least 3, and at most 32 bits (65537 in practice): a huge one is slow to use.
            guard e.count <= 4, eLast & 1 == 1, e != [1] else { throw .malformed }
            publicKey = try PlatformPublicKey(rsaModulus: n, exponent: e)
        }
        return ProviderKey(id: fields["kid"], algorithm: algorithm, publicKey: publicKey)
    }

    private static func decode(_ text: String?) -> [UInt8]? {
        text.flatMap { Base64.decode($0, alphabet: .url) }
    }

    /// Without leading zero bytes, which some providers send.
    private static func magnitude(_ bytes: [UInt8]) -> [UInt8] {
        Array(bytes.drop { $0 == 0 })
    }
}
