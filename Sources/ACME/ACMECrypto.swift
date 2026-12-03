public import NetworkTransport

// The ACME crypto seam (#0164). Everything in this target that needs a platform crypto
// library goes through the two protocols below; the rest (DER, PEM, CSR and certificate
// structure, X.509 parsing, JWS assembly, base64url, the order flow, the manager's storage and
// renewal timing) is plain Swift and imports none of CryptoKit, CommonCrypto or Security.
//
// macOS: ``AppleACMECrypto`` (CryptoKit, CommonCrypto, Security). Another platform adds one
// file that implements ``ACMECryptoBackend`` and ``ACMESigningKey`` and declares
// `typealias PlatformACMECrypto = <its backend>`; see "Porting to Linux" in
// docs/spikes/acme-spike.md.

/// The key types the ACME client uses: account keys (JWS) and certificate keys (CSR, TLS).
public enum ACMEKeyAlgorithm: String, Sendable, Hashable, CaseIterable, CustomStringConvertible {
    /// ECDSA P-256 with SHA-256: JWS `ES256`, X.509 `ecdsa-with-SHA256`.
    case p256 = "P-256"
    /// RSA-2048, PKCS#1 v1.5 with SHA-256: JWS `RS256`, X.509 `sha256WithRSAEncryption`.
    case rsa2048 = "RSA-2048"

    /// The JWS `alg` header value (RFC 7518 §3.1).
    public var jwsAlgorithm: String {
        switch self {
        case .p256: "ES256"
        case .rsa2048: "RS256"
        }
    }

    /// The X.509 / PKCS#10 `signatureAlgorithm` AlgorithmIdentifier (DER).
    public var x509SignatureAlgorithm: [UInt8] {
        switch self {
        case .p256: DER.algorithm(OID.ecdsaWithSHA256)                                   // RFC 5758: no parameters
        case .rsa2048: DER.algorithm(OID.sha256WithRSAEncryption, parameters: DER.null)  // RFC 4055: NULL
        }
    }

    public var description: String { rawValue }
}

/// A private key held by a backend. Keys live in memory only; persistence is the caller's
/// (``pemRepresentation`` into the state directory).
public protocol ACMESigningKey: Sendable {
    var algorithm: ACMEKeyAlgorithm { get }
    /// The public key as a JWK, for `jwk`-signed requests and the RFC 7638 thumbprint.
    var jwk: JWK { get }
    /// The public key as DER `SubjectPublicKeyInfo` (CSR, certificates, matching a leaf).
    var subjectPublicKeyInfo: [UInt8] { get }
    /// The private key as DER PKCS#8 `PrivateKeyInfo` (RFC 5208), unencrypted.
    var pkcs8: [UInt8] { get }
    /// The private key as PEM (`PRIVATE KEY`, PKCS#8), as written to the state directory.
    var pemRepresentation: String { get }
    /// A JWS signature over `signingInput`: ES256 as raw `r || s` (64 bytes, RFC 7518 §3.4),
    /// RS256 as the PKCS#1 v1.5 signature.
    func jwsSignature(for signingInput: [UInt8]) throws -> [UInt8]
    /// An X.509 / CSR `signatureValue` over `message`: ECDSA as DER `Ecdsa-Sig-Value`, RSA as
    /// the PKCS#1 v1.5 signature.
    func x509Signature(for message: [UInt8]) throws -> [UInt8]
}

extension ACMESigningKey {
    public var pemRepresentation: String {
        PEM.encode(label: "PRIVATE KEY", der: pkcs8)
    }
}

/// What the ACME target needs from a platform crypto library. All methods may be called from
/// any task; none touches persistent key storage (no keychain).
public protocol ACMECryptoBackend: Sendable {
    /// A new random key.
    func generateKey(_ algorithm: ACMEKeyAlgorithm) throws -> any ACMESigningKey
    /// A key from DER: PKCS#8 `PrivateKeyInfo` (P-256 or RSA), SEC1 `ECPrivateKey` or PKCS#1
    /// `RSAPrivateKey`. ``ACMEKeyDER/classify(_:)`` tells which.
    func importKey(der: [UInt8]) throws -> any ACMESigningKey
    /// SHA-256 (JWK thumbprints, certificate hashes).
    func sha256(_ bytes: [UInt8]) -> [UInt8]
    /// HMAC-SHA256 (external account binding, HS256).
    func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8]
    /// A TLS identity for `key` and `chain` (DER, leaf first; intermediates are presented
    /// after the leaf). The manager hands it to `TLSIdentityStore.replace(with:)`.
    func makeTLSIdentity(key: any ACMESigningKey, chain: [[UInt8]]) throws -> TLSIdentity
}

extension ACMECryptoBackend {
    /// A key from PEM: the first `PRIVATE KEY`, `EC PRIVATE KEY` or `RSA PRIVATE KEY` block.
    public func importKey(pem: String) throws -> any ACMESigningKey {
        let blocks = try PEM.decodeAll(pem)
        guard let block = blocks.first(where: { ["PRIVATE KEY", "EC PRIVATE KEY", "RSA PRIVATE KEY"].contains($0.label) }) else {
            throw ACMECryptoError.unsupportedKey("no PRIVATE KEY, EC PRIVATE KEY or RSA PRIVATE KEY block")
        }
        return try importKey(der: block.der)
    }
}

/// The platform's backend, for code that has no backend instance at hand (``JWK/thumbprint``,
/// ``ACMEExternalAccountBinding``) and as the default of ``ACMECertificateManager``.
public enum ACMECrypto {
    public static let platform = PlatformACMECrypto()
}

/// A crypto backend failure.
public enum ACMECryptoError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The key is not one of ``ACMEKeyAlgorithm`` or its encoding is not understood.
    case unsupportedKey(String)
    /// The platform library failed (key generation, import or signing).
    case failed(String)
    /// The TLS identity could not be built from the key and chain.
    case identity(String)

    public var description: String {
        switch self {
        case .unsupportedKey(let reason): "unsupported private key: \(reason)"
        case .failed(let reason): "crypto failure: \(reason)"
        case .identity(let reason): "cannot build the TLS identity: \(reason)"
        }
    }
}

/// Platform-neutral DER for the key encodings backends share: which key a DER blob holds,
/// PKCS#8 wrapping, and RSA public key structures (RFC 8017 A.1).
public enum ACMEKeyDER {
    public enum Kind: Sendable, Hashable {
        /// PKCS#8 with `id-ecPublicKey`/`prime256v1`; `privateKey` is the SEC1 `ECPrivateKey`.
        case p256PKCS8(sec1: [UInt8])
        /// A bare SEC1 `ECPrivateKey` (`EC PRIVATE KEY`).
        case p256SEC1
        /// PKCS#8 with `rsaEncryption`; `pkcs1` is the `RSAPrivateKey`.
        case rsaPKCS8(pkcs1: [UInt8])
        /// A bare PKCS#1 `RSAPrivateKey` (`RSA PRIVATE KEY`).
        case rsaPKCS1
    }

    /// Tells PKCS#8 (EC or RSA), SEC1 and PKCS#1 private keys apart.
    public static func classify(_ der: [UInt8]) throws -> Kind {
        var reader = DERReader(der)
        let top = try reader.read()
        guard top.tag == DER.sequenceTag else { throw ACMECryptoError.unsupportedKey("not a DER SEQUENCE") }
        let fields = try top.children()
        guard fields.count >= 2, fields[0].tag == DER.integerTag else { throw ACMECryptoError.unsupportedKey("not a private key") }
        switch fields[1].tag {
        case DER.sequenceTag:   // PKCS#8: version, AlgorithmIdentifier, OCTET STRING privateKey
            guard fields.count >= 3, fields[2].tag == DER.octetStringTag else { throw ACMECryptoError.unsupportedKey("bad PKCS#8") }
            let algorithm = try fields[1].children()
            guard let oid = try algorithm.first?.oid() else { throw ACMECryptoError.unsupportedKey("bad PKCS#8 algorithm") }
            switch oid {
            case OID.ecPublicKey:
                guard algorithm.count == 2, try algorithm[1].oid() == OID.prime256v1 else {
                    throw ACMECryptoError.unsupportedKey("EC key on a curve other than P-256")
                }
                return .p256PKCS8(sec1: Array(fields[2].content))
            case OID.rsaEncryption:
                return .rsaPKCS8(pkcs1: Array(fields[2].content))
            default:
                throw ACMECryptoError.unsupportedKey("PKCS#8 algorithm \(oid)")
            }
        case DER.octetStringTag:   // SEC1: version 1, OCTET STRING d, [0] parameters, [1] publicKey
            return .p256SEC1
        case DER.integerTag:       // PKCS#1: version 0, n, e, d, p, q, …
            return .rsaPKCS1
        default:
            throw ACMECryptoError.unsupportedKey("unknown private key structure")
        }
    }

    /// PKCS#8 `PrivateKeyInfo` around a PKCS#1 `RSAPrivateKey`.
    public static func rsaPKCS8(pkcs1: [UInt8]) -> [UInt8] {
        DER.sequence([DER.integer(0), rsaAlgorithm, DER.octetString(pkcs1)])
    }

    /// `rsaEncryption` with NULL parameters.
    public static let rsaAlgorithm = DER.algorithm(OID.rsaEncryption, parameters: DER.null)

    /// The modulus and public exponent (big-endian magnitudes, no leading zero) of a PKCS#1
    /// `RSAPrivateKey` or `RSAPublicKey`; both start with them (after the private key's version).
    public static func rsaPublicNumbers(pkcs1: [UInt8]) throws -> (modulus: [UInt8], exponent: [UInt8]) {
        var reader = DERReader(pkcs1)
        var fields = try reader.read().children()
        if fields.count > 2 { fields.removeFirst() }   // RSAPrivateKey's version
        guard fields.count >= 2, fields[0].tag == DER.integerTag, fields[1].tag == DER.integerTag else {
            throw ACMECryptoError.unsupportedKey("bad PKCS#1 RSA key")
        }
        func magnitude(_ node: DERNode) -> [UInt8] { Array(node.content.drop { $0 == 0 }) }
        return (magnitude(fields[0]), magnitude(fields[1]))
    }

    /// `SubjectPublicKeyInfo` for an RSA public key.
    public static func rsaSubjectPublicKeyInfo(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        let publicKey = DER.sequence([DER.unsignedInteger(modulus), DER.unsignedInteger(exponent)])
        return DER.sequence([rsaAlgorithm, DER.bitString(publicKey)])
    }

    /// The RSA JWK (RFC 7518 §6.3.1): `n` and `e` base64url without leading zeros.
    public static func rsaJWK(modulus: [UInt8], exponent: [UInt8]) -> JWK {
        .rsa(n: Base64URL.encode(modulus), e: Base64URL.encode(exponent))
    }
}
