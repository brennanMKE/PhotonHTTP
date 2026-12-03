#if canImport(COpenSSL) && !(canImport(CryptoKit) && canImport(Security) && canImport(CommonCrypto))
import COpenSSL
public import NetworkTransport

/// The platform backend on Linux.
public typealias PlatformACMECrypto = OpenSSLACMECrypto

extension ACMECrypto {
    /// `nil`: this platform has an ACME crypto backend.
    public static let unavailableReason: String? = nil
}

/// The Linux crypto backend (#0165) over the system OpenSSL 3, EVP APIs only: P-256 and
/// RSA-2048 keys, ES256/RS256 and the X.509 signatures, SHA-256, HMAC-SHA256, and TLS
/// identities through NetworkTransport's OpenSSL ``TLSIdentity``. Keys live in memory only;
/// every OpenSSL object is freed by its owner. No global state.
public struct OpenSSLACMECrypto: ACMECryptoBackend {
    public init() {}

    public func generateKey(_ algorithm: ACMEKeyAlgorithm) throws -> any ACMESigningKey {
        ERR_clear_error()
        let name = algorithm == .p256 ? "EC" : "RSA"
        guard let ctx = EVP_PKEY_CTX_new_from_name(nil, name, nil) else { throw Self.failure("EVP_PKEY_CTX_new_from_name") }
        defer { EVP_PKEY_CTX_free(ctx) }
        guard EVP_PKEY_keygen_init(ctx) == 1 else { throw Self.failure("EVP_PKEY_keygen_init") }
        switch algorithm {
        case .p256:
            guard EVP_PKEY_CTX_set_group_name(ctx, "P-256") == 1 else { throw Self.failure("EVP_PKEY_CTX_set_group_name") }
        case .rsa2048:
            guard EVP_PKEY_CTX_set_rsa_keygen_bits(ctx, 2048) == 1 else { throw Self.failure("EVP_PKEY_CTX_set_rsa_keygen_bits") }
        }
        var key: OpaquePointer?
        guard EVP_PKEY_generate(ctx, &key) == 1, let key else { throw Self.failure("EVP_PKEY_generate") }
        return try OpenSSLSigningKey(adopting: key)
    }

    /// PKCS#8 (P-256 or RSA), SEC1 `ECPrivateKey` or PKCS#1 `RSAPrivateKey`
    /// (`d2i_AutoPrivateKey`); other curves and RSA sizes are ``ACMECryptoError/unsupportedKey(_:)``.
    public func importKey(der: [UInt8]) throws -> any ACMESigningKey {
        _ = try ACMEKeyDER.classify(der)   // the same structural checks (and errors) as on macOS
        ERR_clear_error()
        let key: OpaquePointer? = der.withUnsafeBufferPointer { buffer in
            var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
            return d2i_AutoPrivateKey(nil, &cursor, buffer.count)
        }
        guard let key else { throw ACMECryptoError.unsupportedKey(Self.lastError("OpenSSL cannot read the key")) }
        return try OpenSSLSigningKey(adopting: key)
    }

    public func sha256(_ bytes: [UInt8]) -> [UInt8] {
        var digest = [UInt8](repeating: 0, count: 32)
        var length: UInt32 = 0
        let ok = bytes.withUnsafeBufferPointer { input in
            digest.withUnsafeMutableBufferPointer { output in
                EVP_Digest(input.baseAddress, input.count, output.baseAddress, &length, EVP_sha256(), nil)
            }
        }
        precondition(ok == 1 && length == 32, "EVP_Digest(SHA-256) failed")
        return digest
    }

    public func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        var mac = [UInt8](repeating: 0, count: 32)
        var length = 0
        // EVP_Q_mac reads `key` even when empty, so give it a valid pointer.
        let keyBytes = key.isEmpty ? [0] : key
        let result = keyBytes.withUnsafeBufferPointer { keyBuffer in
            message.withUnsafeBufferPointer { input in
                mac.withUnsafeMutableBufferPointer { output in
                    EVP_Q_mac(nil, "HMAC", nil, "SHA256", nil, keyBuffer.baseAddress, key.count,
                              input.baseAddress, input.count, output.baseAddress, output.count, &length)
                }
            }
        }
        precondition(result != nil && length == 32, "EVP_Q_mac(HMAC-SHA256) failed")
        return mac
    }

    /// ``TLSIdentity/init(privateKeyDER:chainDER:)``: the key's PKCS#8 and the DER chain, leaf
    /// first, in one `SSL_CTX` that presents the intermediates after the leaf.
    public func makeTLSIdentity(key: any ACMESigningKey, chain: [[UInt8]]) throws -> TLSIdentity {
        do {
            return try TLSIdentity(privateKeyDER: key.pkcs8, chainDER: chain)
        } catch {
            throw ACMECryptoError.identity("\(error)")
        }
    }

    static func failure(_ call: String) -> ACMECryptoError {
        .failed(lastError("\(call) failed"))
    }

    /// The oldest error on OpenSSL's queue (cleared), appended to `fallback`.
    static func lastError(_ fallback: String) -> String {
        let code = ERR_get_error()
        ERR_clear_error()
        guard code != 0 else { return fallback }
        var buffer = [CChar](repeating: 0, count: 256)
        ERR_error_string_n(code, &buffer, buffer.count)
        return "\(fallback) (\(String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)))"
    }
}

/// Owns one `EVP_PKEY`.
final class OpenSSLKeyHandle: @unchecked Sendable {
    // @unchecked: the key is never changed after creation; OpenSSL 3 allows concurrent
    // signing with one EVP_PKEY (each signature has its own EVP_MD_CTX).
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        EVP_PKEY_free(pointer)
    }
}

/// A P-256 or RSA-2048 key as an OpenSSL `EVP_PKEY`. The DER encodings are computed once with
/// the shared platform-neutral helpers, so the PEM in the state directory is byte for byte what
/// the macOS backend writes for the same key.
public struct OpenSSLSigningKey: ACMESigningKey {
    let key: OpenSSLKeyHandle
    public let algorithm: ACMEKeyAlgorithm
    public let jwk: JWK
    public let subjectPublicKeyInfo: [UInt8]
    public let pkcs8: [UInt8]

    /// Takes ownership of `pointer` (freed on every path).
    init(adopting pointer: OpaquePointer) throws {
        let handle = OpenSSLKeyHandle(pointer)
        key = handle
        if EVP_PKEY_is_a(pointer, "EC") == 1 {
            var group = [CChar](repeating: 0, count: 64)
            var groupLength = 0
            guard EVP_PKEY_get_utf8_string_param(pointer, "group", &group, group.count, &groupLength) == 1 else {
                throw ACMECryptoError.unsupportedKey("EC key without a named curve")
            }
            let curve = String(decoding: group.prefix(groupLength).map(UInt8.init(bitPattern:)), as: UTF8.self)
            guard curve == "prime256v1" || curve == "P-256" else {
                throw ACMECryptoError.unsupportedKey("EC key on \(curve), not P-256")
            }
            // The uncompressed point (04 || X || Y) and the 32-byte private scalar.
            var point = [UInt8](repeating: 0, count: 65)
            var pointLength = 0
            guard EVP_PKEY_get_octet_string_param(pointer, "encoded-pub-key", &point, point.count, &pointLength) == 1,
                  pointLength == 65, point[0] == 0x04 else {
                throw ACMECryptoError.failed(OpenSSLACMECrypto.lastError("cannot read the P-256 public key"))
            }
            var scalar: OpaquePointer?
            guard EVP_PKEY_get_bn_param(pointer, "priv", &scalar) == 1, let scalar else {
                throw ACMECryptoError.failed(OpenSSLACMECrypto.lastError("cannot read the P-256 private key"))
            }
            var raw = [UInt8](repeating: 0, count: 32)
            let written = BN_bn2binpad(scalar, &raw, 32)
            BN_clear_free(scalar)
            guard written == 32 else { throw ACMECryptoError.failed("P-256 private scalar longer than 32 bytes") }
            algorithm = .p256
            jwk = ECKeyEncoding.jwk(x963PublicKey: point)
            subjectPublicKeyInfo = ECKeyEncoding.subjectPublicKeyInfo(x963PublicKey: point)
            pkcs8 = ECKeyEncoding.pkcs8(rawPrivateKey: raw, x963PublicKey: point)
            for index in raw.indices { raw[index] = 0 }
        } else if EVP_PKEY_is_a(pointer, "RSA") == 1 {
            let bits = EVP_PKEY_get_bits(pointer)
            guard bits == 2048 else { throw ACMECryptoError.unsupportedKey("RSA key of \(bits) bits, not 2048") }
            // i2d_PrivateKey writes an RSA key as PKCS#1 RSAPrivateKey.
            let length = i2d_PrivateKey(pointer, nil)
            guard length > 0 else { throw ACMECryptoError.failed(OpenSSLACMECrypto.lastError("i2d_PrivateKey failed")) }
            var pkcs1 = [UInt8](repeating: 0, count: Int(length))
            let written = pkcs1.withUnsafeMutableBufferPointer { buffer -> Int32 in
                var cursor: UnsafeMutablePointer<UInt8>? = buffer.baseAddress
                return i2d_PrivateKey(pointer, &cursor)
            }
            guard written == length else { throw ACMECryptoError.failed("i2d_PrivateKey wrote \(written) of \(length) bytes") }
            let (modulus, exponent) = try ACMEKeyDER.rsaPublicNumbers(pkcs1: pkcs1)
            algorithm = .rsa2048
            jwk = ACMEKeyDER.rsaJWK(modulus: modulus, exponent: exponent)
            subjectPublicKeyInfo = ACMEKeyDER.rsaSubjectPublicKeyInfo(modulus: modulus, exponent: exponent)
            pkcs8 = ACMEKeyDER.rsaPKCS8(pkcs1: pkcs1)
        } else {
            throw ACMECryptoError.unsupportedKey("neither P-256 nor RSA")
        }
    }

    public func jwsSignature(for signingInput: [UInt8]) throws -> [UInt8] {
        let signature = try sign(signingInput)
        guard algorithm == .p256 else { return signature }
        return try Self.rawECDSA(signature)
    }

    public func x509Signature(for message: [UInt8]) throws -> [UInt8] {
        try sign(message)
    }

    /// SHA-256 and the key's scheme: DER `Ecdsa-Sig-Value` for EC, PKCS#1 v1.5 for RSA (the
    /// EVP defaults).
    func sign(_ message: [UInt8]) throws -> [UInt8] {
        ERR_clear_error()
        guard let ctx = EVP_MD_CTX_new() else { throw OpenSSLACMECrypto.failure("EVP_MD_CTX_new") }
        defer { EVP_MD_CTX_free(ctx) }
        guard EVP_DigestSignInit(ctx, nil, EVP_sha256(), nil, key.pointer) == 1 else {
            throw OpenSSLACMECrypto.failure("EVP_DigestSignInit")
        }
        var length = 0
        guard message.withUnsafeBufferPointer({ EVP_DigestSign(ctx, nil, &length, $0.baseAddress, $0.count) }) == 1 else {
            throw OpenSSLACMECrypto.failure("EVP_DigestSign")
        }
        var signature = [UInt8](repeating: 0, count: length)
        let ok = message.withUnsafeBufferPointer { input in
            signature.withUnsafeMutableBufferPointer { output in
                EVP_DigestSign(ctx, output.baseAddress, &length, input.baseAddress, input.count)
            }
        }
        guard ok == 1 else { throw OpenSSLACMECrypto.failure("EVP_DigestSign") }
        return Array(signature.prefix(length))
    }

    /// DER `Ecdsa-Sig-Value` (SEQUENCE { r INTEGER, s INTEGER }) → raw `r || s`, each half
    /// left-padded to 32 bytes (RFC 7518 §3.4).
    static func rawECDSA(_ der: [UInt8]) throws -> [UInt8] {
        var reader = DERReader(der)
        let values = try reader.read().children()
        guard values.count == 2, values.allSatisfy({ $0.tag == DER.integerTag }) else {
            throw ACMECryptoError.failed("bad ECDSA signature from OpenSSL")
        }
        var raw: [UInt8] = []
        for value in values {
            let magnitude = Array(value.content.drop { $0 == 0 })
            guard magnitude.count <= 32 else { throw ACMECryptoError.failed("ECDSA signature half longer than 32 bytes") }
            raw += [UInt8](repeating: 0, count: 32 - magnitude.count) + magnitude
        }
        return raw
    }
}
#endif
