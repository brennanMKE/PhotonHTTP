#if !canImport(COpenSSL) && !(canImport(CryptoKit) && canImport(Security) && canImport(CommonCrypto))
public import NetworkTransport

// Linux without the OpenSSL package trait (static musl builds, #0165): no crypto library, so no
// ACME. The target still compiles (a target dependency takes only one condition, so the
// executable links it everywhere); `photon` refuses `tls.acme` at startup through
// ``ACMECrypto/unavailableReason``, before anything reaches this backend.

/// The platform backend where there is none.
public typealias PlatformACMECrypto = UnavailableACMECrypto

extension ACMECrypto {
    public static let unavailableReason: String? = UnavailableACMECrypto.reason
}

/// Fails every operation: this build has no crypto library.
public struct UnavailableACMECrypto: ACMECryptoBackend {
    static let reason = "this build has no ACME crypto backend (Linux needs the OpenSSL package trait and libssl-dev)"

    public init() {}

    public func generateKey(_ algorithm: ACMEKeyAlgorithm) throws -> any ACMESigningKey {
        throw ACMECryptoError.failed(Self.reason)
    }

    public func importKey(der: [UInt8]) throws -> any ACMESigningKey {
        throw ACMECryptoError.failed(Self.reason)
    }

    public func sha256(_ bytes: [UInt8]) -> [UInt8] {
        preconditionFailure(Self.reason)
    }

    public func hmacSHA256(key: [UInt8], message: [UInt8]) -> [UInt8] {
        preconditionFailure(Self.reason)
    }

    public func makeTLSIdentity(key: any ACMESigningKey, chain: [[UInt8]]) throws -> TLSIdentity {
        throw ACMECryptoError.identity(Self.reason)
    }
}
#endif
