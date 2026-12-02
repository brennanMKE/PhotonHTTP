public import CryptoKit

/// DER encodings of P-256 keys (#0147), written with ``DER`` so the PKCS#12 and CSR code does
/// not depend on CryptoKit's encoders. Tests check them byte for byte against CryptoKit's
/// `derRepresentation` and against openssl.
public enum ECKeyEncoding {
    /// `SubjectPublicKeyInfo` (RFC 5480): `id-ecPublicKey`, `prime256v1`, uncompressed point.
    public static func subjectPublicKeyInfo(_ key: P256.Signing.PublicKey) -> [UInt8] {
        DER.sequence([
            DER.algorithm(OID.ecPublicKey, parameters: DER.oid(OID.prime256v1)),
            DER.bitString([UInt8](key.x963Representation)),
        ])
    }

    /// SEC1 `ECPrivateKey` (RFC 5915). `includeParameters` adds the `[0]` curve OID, which a
    /// standalone `EC PRIVATE KEY` carries and PKCS#8 omits (the algorithm identifier has it).
    public static func sec1(_ key: P256.Signing.PrivateKey, includeParameters: Bool = true) -> [UInt8] {
        var elements: [[UInt8]] = [
            DER.integer(1),
            DER.octetString([UInt8](key.rawRepresentation)),
        ]
        if includeParameters { elements.append(DER.explicit(0, DER.oid(OID.prime256v1))) }
        elements.append(DER.explicit(1, DER.bitString([UInt8](key.publicKey.x963Representation))))
        return DER.sequence(elements)
    }

    /// PKCS#8 `PrivateKeyInfo` (RFC 5208) wrapping the SEC1 key, as PKCS#12 key bags hold it.
    public static func pkcs8(_ key: P256.Signing.PrivateKey) -> [UInt8] {
        DER.sequence([
            DER.integer(0),
            DER.algorithm(OID.ecPublicKey, parameters: DER.oid(OID.prime256v1)),
            DER.octetString(sec1(key, includeParameters: false)),
        ])
    }

    /// An ECDSA signature as X.509/CSR `signatureValue` content: DER `Ecdsa-Sig-Value`.
    public static func sign(_ message: [UInt8], with key: P256.Signing.PrivateKey) throws -> [UInt8] {
        [UInt8](try key.signature(for: message).derRepresentation)
    }
}
