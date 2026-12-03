/// DER encodings of P-256 keys (#0147), written with ``DER`` so the PKCS#12 and CSR code does
/// not depend on a crypto library's encoders. Tests check them byte for byte against CryptoKit's
/// `derRepresentation` and against openssl. The CryptoKit overloads are in
/// CryptoKitConveniences.swift (#0164).
public enum ECKeyEncoding {
    /// `SubjectPublicKeyInfo` (RFC 5480): `id-ecPublicKey`, `prime256v1`, uncompressed point
    /// (`04 || X || Y`, ANSI X9.63).
    public static func subjectPublicKeyInfo(x963PublicKey point: [UInt8]) -> [UInt8] {
        DER.sequence([
            DER.algorithm(OID.ecPublicKey, parameters: DER.oid(OID.prime256v1)),
            DER.bitString(point),
        ])
    }

    /// SEC1 `ECPrivateKey` (RFC 5915) from the 32-byte private scalar and the uncompressed
    /// public point. `includeParameters` adds the `[0]` curve OID, which a standalone
    /// `EC PRIVATE KEY` carries and PKCS#8 omits (the algorithm identifier has it).
    public static func sec1(rawPrivateKey: [UInt8], x963PublicKey point: [UInt8], includeParameters: Bool = true) -> [UInt8] {
        var elements: [[UInt8]] = [
            DER.integer(1),
            DER.octetString(rawPrivateKey),
        ]
        if includeParameters { elements.append(DER.explicit(0, DER.oid(OID.prime256v1))) }
        elements.append(DER.explicit(1, DER.bitString(point)))
        return DER.sequence(elements)
    }

    /// PKCS#8 `PrivateKeyInfo` (RFC 5208) wrapping the SEC1 key, as PKCS#12 key bags hold it.
    public static func pkcs8(rawPrivateKey: [UInt8], x963PublicKey point: [UInt8]) -> [UInt8] {
        DER.sequence([
            DER.integer(0),
            DER.algorithm(OID.ecPublicKey, parameters: DER.oid(OID.prime256v1)),
            DER.octetString(sec1(rawPrivateKey: rawPrivateKey, x963PublicKey: point, includeParameters: false)),
        ])
    }

    /// The JWK of a P-256 public key given as its uncompressed point.
    public static func jwk(x963PublicKey point: [UInt8]) -> JWK {
        precondition(point.count == 65 && point[0] == 0x04, "not an uncompressed P-256 point")
        return .ec(crv: "P-256", x: Base64URL.encode(point[1...32]), y: Base64URL.encode(point[33...64]))
    }
}
