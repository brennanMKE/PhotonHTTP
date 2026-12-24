#if canImport(CryptoKit) && canImport(Security)
import CryptoKit
import Foundation
import Security

/// A public key in memory, checked by CryptoKit (P-256) or Security (RSA). Never touches a
/// keychain: `SecKeyCreateWithData` makes a key object that is stored nowhere.
struct PlatformPublicKey: @unchecked Sendable {
    // @unchecked: a SecKey is an immutable object and safe to share between threads.
    private enum Storage {
        case p256(P256.Signing.PublicKey)
        case rsa(SecKey, signatureLength: Int)
    }

    private let storage: Storage

    /// Refuses a point that is not on the curve.
    init(p256X x: [UInt8], y: [UInt8]) throws(ProviderKeyError) {
        guard let key = try? P256.Signing.PublicKey(x963Representation: [0x04] + x + y) else { throw .malformed }
        storage = .p256(key)
    }

    init(rsaModulus modulus: [UInt8], exponent: [UInt8]) throws(ProviderKeyError) {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        let der = PublicKeyDER.rsaPublicKey(modulus: modulus, exponent: exponent)
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes, nil) else { throw .malformed }
        storage = .rsa(key, signatureLength: modulus.count)
    }

    func isValidSignature(_ signature: [UInt8], for message: [UInt8]) -> Bool {
        switch storage {
        case .p256(let key):
            guard signature.count == 64, let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
            return key.isValidSignature(parsed, for: message)
        case .rsa(let key, let length):
            guard signature.count == length else { return false }
            return SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(message) as CFData, Data(signature) as CFData, nil)
        }
    }
}
#elseif canImport(COpenSSL)
import COpenSSL

/// A public key in memory, checked by the system's OpenSSL 3.
final class PlatformPublicKey: @unchecked Sendable {
    // @unchecked: the EVP_PKEY is never changed after creation, and OpenSSL 3 allows
    // concurrent use of one key (each check has its own EVP_MD_CTX).
    private let key: OpaquePointer
    private let signatureLength: Int
    private let isP256: Bool

    /// Refuses a point that is not on the curve (OpenSSL checks it while decoding).
    init(p256X x: [UInt8], y: [UInt8]) throws(ProviderKeyError) {
        key = try Self.decode(PublicKeyDER.p256SubjectPublicKeyInfo(x: x, y: y))
        signatureLength = 64
        isP256 = true
    }

    init(rsaModulus modulus: [UInt8], exponent: [UInt8]) throws(ProviderKeyError) {
        key = try Self.decode(PublicKeyDER.rsaSubjectPublicKeyInfo(modulus: modulus, exponent: exponent))
        signatureLength = modulus.count
        isP256 = false
    }

    deinit { EVP_PKEY_free(key) }

    private static func decode(_ der: [UInt8]) throws(ProviderKeyError) -> OpaquePointer {
        let key = der.withUnsafeBufferPointer { buffer -> OpaquePointer? in
            var cursor = buffer.baseAddress
            return d2i_PUBKEY(nil, &cursor, buffer.count)
        }
        ERR_clear_error()
        guard let key else { throw .malformed }
        return key
    }

    func isValidSignature(_ signature: [UInt8], for message: [UInt8]) -> Bool {
        guard signature.count == signatureLength, let context = EVP_MD_CTX_new() else { return false }
        defer {
            EVP_MD_CTX_free(context)
            ERR_clear_error()
        }
        let encoded = isP256 ? PublicKeyDER.ecdsaSignature(raw: signature) : signature
        // PKCS#1 v1.5 is the default padding for an RSA key.
        guard EVP_DigestVerifyInit(context, nil, EVP_sha256(), nil, key) == 1 else { return false }
        return EVP_DigestVerify(context, encoded, encoded.count, message, message.count) == 1
    }
}
#else
/// No library to check signatures with: every key is refused, so nobody can sign in.
struct PlatformPublicKey: Sendable {
    init(p256X x: [UInt8], y: [UInt8]) throws(ProviderKeyError) { throw .unavailable }
    init(rsaModulus modulus: [UInt8], exponent: [UInt8]) throws(ProviderKeyError) { throw .unavailable }
    func isValidSignature(_ signature: [UInt8], for message: [UInt8]) -> Bool { false }
}
#endif
