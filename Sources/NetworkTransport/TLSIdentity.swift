#if canImport(Network) // Network.framework transports: Apple platforms only (Linux uses BSDSocket*, #0154)
import Dispatch
import Foundation
public import Security
import Synchronization

/// A TLS server identity (certificate and private key) loaded from PKCS#12 **in memory only**
/// (#0072; reused by the TLS listener in #0087 and by ``QUICListener``).
///
/// `SecPKCS12Import` is always called with `kSecImportToMemoryOnly: true`. Without it, macOS
/// adds the key to the login keychain, and the first TLS signature then blocks on a
/// SecurityAgent prompt, so the handshake silently hangs (docs/spikes/quic-spike.md, gotcha 1;
/// AGENTS.md). Nothing here reads, adds or changes keychain items or trust settings.
public struct TLSIdentity: @unchecked Sendable {
    // @unchecked: SecIdentity and sec_identity_t are immutable objects and safe to share.
    public let secIdentity: SecIdentity
    /// The identity as Network.framework's `sec_identity_t`, created once at import (#0141).
    let networkIdentity: sec_identity_t
    /// The leaf certificate in DER form.
    public let certificateDER: [UInt8]
    /// The PKCS#12 bytes and password this identity was imported from, for the ngtcp2 QUIC
    /// listener, which loads them into OpenSSL (#0186). Nil for identities built in memory.
    var pkcs12Source: PKCS12Source?
    /// The key the ngtcp2 QUIC engines encrypt TLS session tickets with (#0223): random, made
    /// once per identity (at startup, and by each reload or renewal that loads a new one), and
    /// copied into every engine's TLS context, so a ticket resumes on any engine.
    let sessionTicketKey: [UInt8] = TLSIdentity.newSessionTicketKey()

    /// 80 random bytes (key name, HMAC key, AES key) from the system's secure generator.
    static func newSessionTicketKey() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<80).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    struct PKCS12Source: Sendable {
        let bytes: [UInt8]
        let password: String
    }

    /// Imports the first identity in a PKCS#12 bundle and checks that TLS can use it: a
    /// private key comes with the certificate, and the key is RSA or EC (#0141).
    public init(pkcs12 bytes: [UInt8], password: String) throws(TLSIdentityError) {
        var items: CFArray?
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: password,
            kSecImportToMemoryOnly as String: true,
        ]
        let status = SecPKCS12Import(Data(bytes) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else { throw .importFailed(status: status) }
        guard let array = items as? [[String: Any]],
              let value = array.first?[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID()
        else { throw .noIdentity }
        let identity = value as! SecIdentity   // checked by the type ID above
        // Send the bundle's intermediates after the leaf (#0147): `sec_identity_create` alone
        // presents only the leaf, which clients without the intermediate cannot verify (a
        // Let's Encrypt fullchain exported to PKCS#12, for example). The leaf and self-signed
        // roots are left out of the list; clients have the roots they trust.
        var intermediates: [[UInt8]] = []
        var leaf: SecCertificate?
        if SecIdentityCopyCertificate(identity, &leaf) == errSecSuccess, let leaf,
           let chain = array.first?[kSecImportItemCertChain as String] as? [SecCertificate] {
            let leafDER = SecCertificateCopyData(leaf) as Data
            for certificate in chain where !Self.isSelfIssued(certificate) {
                let der = SecCertificateCopyData(certificate) as Data
                if der != leafDER { intermediates.append([UInt8](der)) }
            }
        }
        try self.init(secIdentity: identity, intermediates: intermediates)
        pkcs12Source = PKCS12Source(bytes: bytes, password: password)
    }

    private static func isSelfIssued(_ certificate: SecCertificate) -> Bool {
        guard let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate),
              let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) else { return false }
        return (issuer as Data) == (subject as Data)
    }

    /// Wraps an identity built in memory (for example by the ACME target, #0147) after the
    /// same checks as ``init(pkcs12:password:)``. `intermediates` (DER, issuer order) are sent
    /// after the leaf in the handshake; empty sends the leaf alone.
    public init(secIdentity identity: SecIdentity, intermediates: [[UInt8]] = []) throws(TLSIdentityError) {
        var certificate: SecCertificate?
        let copyStatus = SecIdentityCopyCertificate(identity, &certificate)
        guard copyStatus == errSecSuccess, let certificate else { throw .importFailed(status: copyStatus) }
        // The key type is read from the certificate's public key: no private-key operation and
        // no keychain lookup.
        guard let publicKey = SecCertificateCopyKey(certificate) else { throw .unsupportedKeyType("unknown") }
        let attributes = SecKeyCopyAttributes(publicKey) as? [String: Any]
        let keyType = attributes?[kSecAttrKeyType as String] as? String
        guard keyType == (kSecAttrKeyTypeRSA as String) || keyType == (kSecAttrKeyTypeECSECPrimeRandom as String) else {
            throw .unsupportedKeyType(keyType ?? "unknown")
        }
        let networkIdentity: sec_identity_t?
        if intermediates.isEmpty {
            networkIdentity = sec_identity_create(identity)
        } else {
            var chain: [SecCertificate] = []
            for der in intermediates {
                guard let intermediate = SecCertificateCreateWithData(nil, Data(der) as CFData) else { throw .notUsableForTLS }
                chain.append(intermediate)
            }
            networkIdentity = sec_identity_create_with_certificates(identity, chain as CFArray)
        }
        guard let networkIdentity else { throw .notUsableForTLS }
        self.secIdentity = identity
        self.networkIdentity = networkIdentity
        self.certificateDER = [UInt8](SecCertificateCopyData(certificate) as Data)
    }

    /// Reads and imports a PKCS#12 file.
    public init(pkcs12Path path: String, password: String) throws(TLSIdentityError) {
        guard let data = FileManager.default.contents(atPath: path) else { throw .fileUnreadable(path: path) }
        try self.init(pkcs12: [UInt8](data), password: password)
    }
}

/// The identity a TLS or QUIC listener presents, replaceable while the listener runs (#0140).
///
/// Network.framework fixes a listener's TLS options when the listener is created, so a
/// `sec_protocol_options_set_local_identity` identity can never change. Instead the listener
/// installs a challenge block (``install(on:)``) that Network.framework calls during each
/// handshake; it hands over the identity current at that moment. ``replace(with:)`` therefore
/// affects new handshakes only: established connections keep the certificate they negotiated,
/// and nothing is closed or rebound. Share one store between the TCP (TLS) and QUIC listeners
/// to swap both at once.
public final class TLSIdentityStore: Sendable {
    /// Read on every handshake without a lock; replaced only by a reload or a renewal (#0208).
    /// Every identity published stays alive with the store (see ``PublishedValue``).
    private let current: PublishedValue<TLSIdentity>

    public init(_ identity: TLSIdentity) {
        current = PublishedValue(identity)
    }

    /// The identity new handshakes use. Lock-free.
    public var identity: TLSIdentity {
        current.value
    }

    /// Makes `identity` the one new handshakes present. The replaced identity is kept until
    /// the store is freed, so handshakes never lock (#0208).
    public func replace(with identity: TLSIdentity) {
        current.replace(with: identity)
    }

    /// Makes `options` ask this store for the identity on every handshake.
    func install(on options: sec_protocol_options_t) {
        sec_protocol_options_set_challenge_block(options, { [self] _, complete in
            complete(identity.networkIdentity)
        }, DispatchQueue.global())
    }
}

/// Why a ``TLSIdentity`` could not be loaded. The ``description`` says what failed and what to
/// check (#0141).
public enum TLSIdentityError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The file could not be read.
    case fileUnreadable(path: String)
    /// `SecPKCS12Import` (or reading the certificate) failed with this `OSStatus`, for example
    /// `errSecAuthFailed` (-25293) for a wrong password.
    case importFailed(status: Int32)
    /// The bundle contained no identity: no certificate with its private key.
    case noIdentity
    /// The certificate's key is not RSA or EC. The value is the Security framework key type,
    /// or `unknown` when Security.framework cannot read the key (for example Ed25519 or DSA).
    case unsupportedKeyType(String)
    /// Network.framework could not make a TLS identity of it (`sec_identity_create` failed).
    case notUsableForTLS

    public var description: String {
        switch self {
        case .fileUnreadable(let path):
            return "the file \(path) cannot be read; check the path (relative paths resolve against the config file's directory) and its permissions"
        case .importFailed(let status):
            switch status {
            case errSecAuthFailed, errSecPkcs12VerifyFailure:
                return "wrong password (OSStatus \(status)); check tls.password or tls.passwordEnv"
            case errSecPassphraseRequired:
                return "the file needs a password (OSStatus \(status)); set tls.password or tls.passwordEnv"
            case errSecDecode, errSecUnknownFormat:
                return "not a PKCS#12 file Security.framework can read (OSStatus \(status)); export it with openssl pkcs12 -export (OpenSSL 3: add -legacy, or -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES -macalg sha1)"
            default:
                return "PKCS#12 import failed (OSStatus \(status)); check the file and its password"
            }
        case .noIdentity:
            return "the file holds no certificate with its private key; export both with openssl pkcs12 -export -inkey KEY.pem -in CERT.pem, using OpenSSL 3 (macOS's /usr/bin/openssl writes some EC keys in a form macOS cannot load)"
        case .unsupportedKeyType(let type):
            return "the certificate's key type (\(type)) is not supported; use an RSA or EC (P-256, P-384) key"
        case .notUsableForTLS:
            return "Network.framework cannot use the certificate and key as a TLS identity; check that the private key belongs to the certificate"
        }
    }
}
#endif
