/// The few DER structures the platform libraries read public keys and signatures from.
enum PublicKeyDER {
    static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var length: [UInt8] = []
        if content.count < 0x80 {
            length = [UInt8(content.count)]
        } else {
            var rest = content.count
            while rest > 0 { length.insert(UInt8(rest & 0xFF), at: 0); rest >>= 8 }
            length.insert(0x80 | UInt8(length.count), at: 0)
        }
        return [tag] + length + content
    }

    static func sequence(_ elements: [UInt8]...) -> [UInt8] { tlv(0x30, elements.flatMap { $0 }) }

    /// A non-negative INTEGER from its big-endian bytes.
    static func integer(_ bytes: some Collection<UInt8>) -> [UInt8] {
        var magnitude = Array(bytes.drop { $0 == 0 })
        if magnitude.first.map({ $0 & 0x80 != 0 }) ?? true { magnitude.insert(0, at: 0) }
        return tlv(0x02, magnitude)
    }

    static func bitString(_ bytes: [UInt8]) -> [UInt8] { tlv(0x03, [0] + bytes) }

    /// PKCS#1 `RSAPublicKey` (RFC 8017 A.1.1).
    static func rsaPublicKey(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        sequence(integer(modulus), integer(exponent))
    }

    /// `SubjectPublicKeyInfo` with `rsaEncryption` and NULL parameters.
    static func rsaSubjectPublicKeyInfo(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        let algorithm: [UInt8] = [0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00]
        return sequence(sequence(algorithm), bitString(rsaPublicKey(modulus: modulus, exponent: exponent)))
    }

    /// `SubjectPublicKeyInfo` with `id-ecPublicKey`, `prime256v1` and the uncompressed point.
    static func p256SubjectPublicKeyInfo(x: [UInt8], y: [UInt8]) -> [UInt8] {
        let algorithm: [UInt8] = [0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
                                  0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
        return sequence(sequence(algorithm), bitString([0x04] + x + y))
    }

    /// `Ecdsa-Sig-Value` from a JWS's raw `r || s`.
    static func ecdsaSignature(raw: [UInt8]) -> [UInt8] {
        sequence(integer(raw.prefix(32)), integer(raw.suffix(32)))
    }
}
