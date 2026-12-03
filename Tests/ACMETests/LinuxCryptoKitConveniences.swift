#if !canImport(CryptoKit) && canImport(COpenSSL)
@testable import ACME
import Foundation

// Linux (#0165): Sources/ACME/CryptoKitConveniences.swift for the CryptoKit stand-in in
// LinuxTestSupport.swift, so the tests' `P256.Signing.PrivateKey` calls compile unchanged.

struct CryptoKitP256SigningKey: ACMESigningKey {
    let key: P256.Signing.PrivateKey

    init(_ key: P256.Signing.PrivateKey) {
        self.key = key
    }

    var algorithm: ACMEKeyAlgorithm { .p256 }
    var jwk: JWK { key.base.jwk }
    var subjectPublicKeyInfo: [UInt8] { key.base.subjectPublicKeyInfo }
    var pkcs8: [UInt8] { key.base.pkcs8 }
    func jwsSignature(for signingInput: [UInt8]) throws -> [UInt8] { try key.base.jwsSignature(for: signingInput) }
    func x509Signature(for message: [UInt8]) throws -> [UInt8] { try key.base.x509Signature(for: message) }
}

extension JWK {
    init(_ key: P256.Signing.PublicKey) {
        self = ECKeyEncoding.jwk(x963PublicKey: [UInt8](key.x963Representation))   // 0x04 || X || Y
    }
}

extension JWS {
    /// ``sign(payload:url:nonce:keyIdentifier:key:)`` with a CryptoKit P-256 key (ES256).
    static func sign(
        payload: [UInt8]?,
        url: String,
        nonce: String?,
        keyIdentifier: KeyIdentifier,
        key: P256.Signing.PrivateKey
    ) throws -> [UInt8] {
        try sign(payload: payload, url: url, nonce: nonce, keyIdentifier: keyIdentifier, key: CryptoKitP256SigningKey(key))
    }

    /// An ES256 signature over `signingInput` as 64 raw bytes `r || s`.
    static func signES256(_ signingInput: [UInt8], key: P256.Signing.PrivateKey) throws -> [UInt8] {
        try CryptoKitP256SigningKey(key).jwsSignature(for: signingInput)
    }

    /// Verifies a raw `r || s` ES256 signature.
    static func verifyES256(_ signature: [UInt8], signingInput: [UInt8], key: P256.Signing.PublicKey) -> Bool {
        guard let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return key.isValidSignature(parsed, for: signingInput)
    }

    /// The RFC 8555 §8.1 key authorization: `token "." thumbprint`.
    static func keyAuthorization(token: String, accountKey: P256.Signing.PublicKey) -> String {
        keyAuthorization(token: token, accountKey: JWK(accountKey))
    }
}

extension ECKeyEncoding {
    /// `SubjectPublicKeyInfo` (RFC 5480): `id-ecPublicKey`, `prime256v1`, uncompressed point.
    static func subjectPublicKeyInfo(_ key: P256.Signing.PublicKey) -> [UInt8] {
        subjectPublicKeyInfo(x963PublicKey: [UInt8](key.x963Representation))
    }

    /// SEC1 `ECPrivateKey` (RFC 5915); see ``sec1(rawPrivateKey:x963PublicKey:includeParameters:)``.
    static func sec1(_ key: P256.Signing.PrivateKey, includeParameters: Bool = true) -> [UInt8] {
        sec1(rawPrivateKey: [UInt8](key.rawRepresentation), x963PublicKey: [UInt8](key.publicKey.x963Representation),
             includeParameters: includeParameters)
    }

    /// PKCS#8 `PrivateKeyInfo` (RFC 5208) wrapping the SEC1 key, as PKCS#12 key bags hold it.
    static func pkcs8(_ key: P256.Signing.PrivateKey) -> [UInt8] {
        pkcs8(rawPrivateKey: [UInt8](key.rawRepresentation), x963PublicKey: [UInt8](key.publicKey.x963Representation))
    }

    /// An ECDSA signature as X.509/CSR `signatureValue` content: DER `Ecdsa-Sig-Value`.
    static func sign(_ message: [UInt8], with key: P256.Signing.PrivateKey) throws -> [UInt8] {
        try CryptoKitP256SigningKey(key).x509Signature(for: message)
    }
}

extension CSR {
    /// ``make(key:names:)`` with a CryptoKit P-256 key.
    static func make(key: P256.Signing.PrivateKey, names: [SubjectAlternativeName]) throws -> [UInt8] {
        try make(key: CryptoKitP256SigningKey(key), names: names)
    }
}

extension CertificateBuilder {
    /// ``make(subjectPublicKeyInfo:names:commonName:notBefore:notAfter:serial:isCA:issuerName:issuerKey:authorityKeyIdentifier:)``
    /// with CryptoKit P-256 keys.
    static func make(
        subjectKey: P256.Signing.PublicKey,
        names: [SubjectAlternativeName],
        commonName: String? = nil,
        notBefore: Date,
        notAfter: Date,
        serial: [UInt8]? = nil,
        isCA: Bool = false,
        issuerName: String? = nil,
        issuerKey: P256.Signing.PrivateKey,
        authorityKeyIdentifier: [UInt8]? = nil
    ) throws -> [UInt8] {
        try make(subjectPublicKeyInfo: ECKeyEncoding.subjectPublicKeyInfo(subjectKey), names: names, commonName: commonName,
                 notBefore: notBefore, notAfter: notAfter, serial: serial, isCA: isCA, issuerName: issuerName,
                 issuerKey: CryptoKitP256SigningKey(issuerKey), authorityKeyIdentifier: authorityKeyIdentifier)
    }
}

extension ACMEClient {
    /// An ACME client whose account key is a CryptoKit P-256 key.
    convenience init(directory: ACMEDirectoryURL, accountKey: P256.Signing.PrivateKey, accountURL: String? = nil,
                            transport: any ACMETransport = URLSessionACMETransport(), options: Options = Options()) {
        self.init(directory: directory, accountKey: CryptoKitP256SigningKey(accountKey), accountURL: accountURL,
                  transport: transport, options: options)
    }

    /// ``issue(names:certificateKey:responder:profile:replaces:)`` with a CryptoKit P-256
    /// certificate key.
    func issue(names: [String], certificateKey: P256.Signing.PrivateKey,
                      responder: any ACMEChallengeResponder, profile: String? = nil,
                      replaces: String? = nil) async throws -> ACMECertificateChain {
        try await issue(names: names, certificateKey: CryptoKitP256SigningKey(certificateKey), responder: responder,
                        profile: profile, replaces: replaces)
    }
}

extension ACMEStateDirectory {
    /// A P-256 private key in PEM (`PRIVATE KEY` or `EC PRIVATE KEY`).
    func readKey(_ file: String) throws(ACMEStateError) -> P256.Signing.PrivateKey? {
        guard let bytes = try read(file) else { return nil }
        do {
            return try P256.Signing.PrivateKey(pemRepresentation: String(decoding: bytes, as: UTF8.self))
        } catch {
            throw ACMEStateError(path: url(file).path, reason: "not a P-256 private key in PEM: \(error)")
        }
    }

    func writeKey(_ file: String, _ key: P256.Signing.PrivateKey) throws(ACMEStateError) {
        try writeKey(file, CryptoKitP256SigningKey(key))
    }
}
#endif
