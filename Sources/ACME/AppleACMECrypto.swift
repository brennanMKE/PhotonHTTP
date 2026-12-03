#if canImport(CryptoKit) && canImport(Security) && canImport(CommonCrypto)
import CryptoKit
import Foundation
public import NetworkTransport
import Security

/// The platform backend on Apple systems.
public typealias PlatformACMECrypto = AppleACMECrypto

extension ACMECrypto {
    /// `nil`: this platform has an ACME crypto backend.
    public static let unavailableReason: String? = nil
}

/// The macOS crypto backend (#0164): CryptoKit for P-256, SHA-256 and HMAC; Security for
/// RSA-2048; ``PKCS12`` (CommonCrypto) + `SecPKCS12Import` (`kSecImportToMemoryOnly`) through
/// ``InMemoryIdentity`` for TLS identities. Nothing is added to, read from or searched in a
/// keychain: RSA keys are created with `kSecAttrIsPermanent: false` or `SecKeyCreateWithData`.
public struct AppleACMECrypto: ACMECryptoBackend {
    public init() {}

    public func generateKey(_ algorithm: ACMEKeyAlgorithm) throws -> any ACMESigningKey {
        switch algorithm {
        case .p256: CryptoKitP256SigningKey(P256.Signing.PrivateKey())
        case .rsa2048: try SecKeyRSASigningKey.generate()
        }
    }

    public func importKey(der: [UInt8]) throws -> any ACMESigningKey {
        switch try ACMEKeyDER.classify(der) {
        case .p256PKCS8, .p256SEC1:
            // CryptoKit reads both PKCS#8 and SEC1 DER, as `pemRepresentation` did before #0164.
            return CryptoKitP256SigningKey(try P256.Signing.PrivateKey(derRepresentation: der))
        case .rsaPKCS8(let pkcs1):
            return try SecKeyRSASigningKey(pkcs1: pkcs1)
        case .rsaPKCS1:
            return try SecKeyRSASigningKey(pkcs1: der)
        }
    }

    public func sha256(_ bytes: [UInt8]) -> [UInt8] {
        Array(SHA256.hash(data: bytes))
    }

    public func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        Array(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    /// ``InMemoryIdentity/viaPKCS12(privateKeyPKCS8:chain:layout:)``: the legacy PKCS#12
    /// layout with a random in-memory password, imported memory-only. Errors are
    /// ``InMemoryIdentity/Failure``.
    public func makeTLSIdentity(key: any ACMESigningKey, chain: [[UInt8]]) throws -> TLSIdentity {
        try InMemoryIdentity.viaPKCS12(privateKeyPKCS8: key.pkcs8, chain: chain)
    }
}

/// An RSA-2048 key as an in-memory `SecKey` (never stored in a keychain): RS256 and
/// sha256WithRSAEncryption, both PKCS#1 v1.5.
public struct SecKeyRSASigningKey: ACMESigningKey, @unchecked Sendable {
    // @unchecked: a SecKey is an immutable object and safe to share between threads.
    let secKey: SecKey
    /// The private key as DER PKCS#1 `RSAPrivateKey`.
    public let pkcs1: [UInt8]
    let modulus: [UInt8]
    let exponent: [UInt8]

    /// Imports a PKCS#1 `RSAPrivateKey` with `SecKeyCreateWithData`. Only 2048-bit keys.
    public init(pkcs1: [UInt8]) throws {
        let (modulus, exponent) = try ACMEKeyDER.rsaPublicNumbers(pkcs1: pkcs1)
        guard modulus.count == 256, modulus[0] & 0x80 != 0 else {
            throw ACMECryptoError.unsupportedKey("RSA key of \(modulus.count * 8) bits, not 2048")
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048,
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(pkcs1) as CFData, attributes as CFDictionary, &error) else {
            throw ACMECryptoError.failed("SecKeyCreateWithData: \(error.map { "\($0.takeRetainedValue())" } ?? "unknown")")
        }
        secKey = key
        self.pkcs1 = pkcs1
        self.modulus = modulus
        self.exponent = exponent
    }

    /// A new random key, in memory only (`kSecAttrIsPermanent: false`).
    public static func generate() throws -> SecKeyRSASigningKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: false],
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw ACMECryptoError.failed("SecKeyCreateRandomKey: \(error.map { "\($0.takeRetainedValue())" } ?? "unknown")")
        }
        guard let data = SecKeyCopyExternalRepresentation(key, &error) else {
            throw ACMECryptoError.failed("SecKeyCopyExternalRepresentation: \(error.map { "\($0.takeRetainedValue())" } ?? "unknown")")
        }
        return try SecKeyRSASigningKey(pkcs1: [UInt8](data as Data))
    }

    public var algorithm: ACMEKeyAlgorithm { .rsa2048 }

    public var jwk: JWK { ACMEKeyDER.rsaJWK(modulus: modulus, exponent: exponent) }

    public var subjectPublicKeyInfo: [UInt8] { ACMEKeyDER.rsaSubjectPublicKeyInfo(modulus: modulus, exponent: exponent) }

    public var pkcs8: [UInt8] { ACMEKeyDER.rsaPKCS8(pkcs1: pkcs1) }

    public func jwsSignature(for signingInput: [UInt8]) throws -> [UInt8] {
        try sign(signingInput)
    }

    public func x509Signature(for message: [UInt8]) throws -> [UInt8] {
        try sign(message)
    }

    func sign(_ message: [UInt8]) throws -> [UInt8] {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(secKey, .rsaSignatureMessagePKCS1v15SHA256, Data(message) as CFData, &error) else {
            throw ACMECryptoError.failed("SecKeyCreateSignature: \(error.map { "\($0.takeRetainedValue())" } ?? "unknown")")
        }
        return [UInt8](signature as Data)
    }
}
#endif
