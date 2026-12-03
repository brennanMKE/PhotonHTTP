#if canImport(Security) && canImport(CryptoKit) && canImport(CommonCrypto)
public import CryptoKit
import Foundation
public import NetworkTransport
public import Security

// Part of the macOS crypto backend (#0164); ``AppleACMECrypto`` calls it.

/// Turns a P-256 key and a DER certificate chain into a ``TLSIdentity`` without openssl and
/// without the keychain (#0147).
///
/// Two paths, both measured in docs/spikes/acme-spike.md:
/// - ``viaPKCS12(privateKey:chain:layout:)`` writes a PKCS#12 bundle in memory with a random
///   password and imports it with `SecPKCS12Import` + `kSecImportToMemoryOnly`.
/// - ``direct(privateKey:chain:)`` creates the `SecKey` with `SecKeyCreateWithData` and the
///   identity with `SecIdentityCreate` (public in the macOS SDK headers since 10.12), with no
///   PKCS#12 at all.
public enum InMemoryIdentity {
    /// Why an identity could not be built.
    public enum Failure: Error, Sendable, CustomStringConvertible {
        case emptyChain
        case badCertificate
        case keyCreationFailed(String)
        case identityCreationFailed
        case pkcs12(PKCS12Error)
        case tls(TLSIdentityError)

        public var description: String {
            switch self {
            case .emptyChain: "the certificate chain is empty"
            case .badCertificate: "a certificate in the chain is not valid DER"
            case .keyCreationFailed(let reason): "SecKeyCreateWithData failed: \(reason)"
            case .identityCreationFailed: "SecIdentityCreate returned nil: the key does not match the certificate"
            case .pkcs12(let error): "PKCS#12 encoding failed: \(error)"
            case .tls(let error): error.description
            }
        }
    }

    /// Builds a PKCS#12 bundle and imports it in memory. The identity presents the
    /// intermediates in `chain` (leaf first) after the leaf.
    public static func viaPKCS12(
        privateKey: P256.Signing.PrivateKey,
        chain: [[UInt8]],
        layout: PKCS12.Layout = .default
    ) throws(Failure) -> TLSIdentity {
        try viaPKCS12(privateKeyPKCS8: ECKeyEncoding.pkcs8(privateKey), chain: chain, layout: layout)
    }

    /// ``viaPKCS12(privateKey:chain:layout:)`` for any key `SecPKCS12Import` takes (P-256 or
    /// RSA), given as DER PKCS#8. The macOS crypto backend builds every identity here (#0164).
    public static func viaPKCS12(
        privateKeyPKCS8: [UInt8],
        chain: [[UInt8]],
        layout: PKCS12.Layout = .default
    ) throws(Failure) -> TLSIdentity {
        guard !chain.isEmpty else { throw .emptyChain }
        let password = Base64URL.encode(PKCS12.randomBytes(18))
        let bundle: [UInt8]
        do { bundle = try PKCS12.make(privateKeyPKCS8: privateKeyPKCS8, certificates: chain, password: password, layout: layout) }
        catch { throw .pkcs12(error) }
        let imported: TLSIdentity
        do { imported = try TLSIdentity(pkcs12: bundle, password: password) }
        catch { throw .tls(error) }
        guard chain.count > 1 else { return imported }
        do { return try TLSIdentity(secIdentity: imported.secIdentity, intermediates: Array(chain.dropFirst())) }
        catch { throw .tls(error) }
    }

    /// Builds the identity directly from a `SecKey` and `SecCertificate`, no PKCS#12.
    public static func direct(privateKey: P256.Signing.PrivateKey, chain: [[UInt8]]) throws(Failure) -> TLSIdentity {
        let identity = try secIdentity(privateKey: privateKey, leaf: chain.first ?? [])
        do { return try TLSIdentity(secIdentity: identity, intermediates: Array(chain.dropFirst())) }
        catch { throw .tls(error) }
    }

    /// `SecKeyCreateWithData` (ANSI X9.63 `04 || X || Y || D`, never stored in a keychain) plus
    /// `SecIdentityCreate`.
    public static func secIdentity(privateKey: P256.Signing.PrivateKey, leaf: [UInt8]) throws(Failure) -> SecIdentity {
        guard !leaf.isEmpty else { throw .emptyChain }
        guard let certificate = SecCertificateCreateWithData(nil, Data(leaf) as CFData) else { throw .badCertificate }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 256,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(privateKey.x963Representation as CFData, attributes as CFDictionary, &error) else {
            throw .keyCreationFailed(error.map { "\($0.takeRetainedValue())" } ?? "unknown")
        }
        guard let identity = SecIdentityCreate(nil, certificate, key) else { throw .identityCreationFailed }
        return identity
    }
}
#endif
