public import CryptoKit

/// PKCS#10 certificate signing requests (RFC 2986) for ACME `finalize` (#0147).
public enum CSR {
    /// A DER CSR for `names` (subjectAltName in an extensionRequest attribute), signed with
    /// ECDSA P-256/SHA-256. The subject is `CN=<first DNS name>` when it fits in 64 characters,
    /// else empty; Let's Encrypt reads only the SAN. ACME sends it base64url-encoded
    /// (RFC 8555 §7.4).
    public static func make(key: P256.Signing.PrivateKey, names: [SubjectAlternativeName]) throws -> [UInt8] {
        precondition(!names.isEmpty, "a CSR needs at least one name")
        let extensions = DER.sequence([
            X509.extension(OID.subjectAltName, SubjectAlternativeName.extensionValue(names)),
        ])
        let attribute = DER.sequence([DER.oid(OID.extensionRequest), DER.set([extensions])])
        let info = DER.sequence([
            DER.integer(0),
            X509.name(commonName: X509.commonName(for: names)),
            ECKeyEncoding.subjectPublicKeyInfo(key.publicKey),
            DER.implicitConstructed(0, [attribute]),   // attributes [0] IMPLICIT SET OF
        ])
        let signature = try ECKeyEncoding.sign(info, with: key)
        return DER.sequence([info, X509.ecdsaWithSHA256, DER.bitString(signature)])
    }
}
