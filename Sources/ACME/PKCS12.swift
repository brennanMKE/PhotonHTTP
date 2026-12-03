#if canImport(CommonCrypto) && canImport(CryptoKit)
import CommonCrypto
public import CryptoKit

// Part of the macOS crypto backend (#0164): only `SecPKCS12Import` needs PKCS#12.

/// Writes PKCS#12 (RFC 7292) bundles in memory (#0147), so a key generated in process and a
/// chain from an ACME CA become a `SecIdentity` through `SecPKCS12Import` with
/// `kSecImportToMemoryOnly`, without openssl and without the keychain.
///
/// The bundle never needs to leave the process: it exists only to cross the
/// `SecPKCS12Import` API, so its password can be random and its encryption strength is not
/// what protects the key (the state directory's file permissions do, #0151).
public enum PKCS12 {
    /// How bags are protected. docs/spikes/acme-spike.md records which layouts
    /// `SecPKCS12Import` accepts.
    public enum Encryption: Sendable, Hashable, CaseIterable {
        /// No encryption: a plain `keyBag` and plain cert bags.
        case none
        /// `pbeWithSHAAnd3-KeyTripleDES-CBC` with the RFC 7292 App. B KDF (what
        /// `openssl pkcs12 -legacy` writes).
        case pbeSHA1TripleDES
        /// PBES2: PBKDF2-HMAC-SHA256 and AES-256-CBC (what OpenSSL 3 writes by default).
        case pbes2AES256
    }

    /// The integrity MAC over the authenticated safe.
    public enum MAC: Sendable, Hashable, CaseIterable {
        case none
        case hmacSHA1
        case hmacSHA256
    }

    /// A complete layout: key bag protection, cert bag protection, MAC.
    public struct Layout: Sendable, Hashable, CustomStringConvertible {
        public var keyEncryption: Encryption
        public var certificateEncryption: Encryption
        public var mac: MAC
        public var iterations: Int

        public init(keyEncryption: Encryption, certificateEncryption: Encryption, mac: MAC, iterations: Int = 2048) {
            self.keyEncryption = keyEncryption
            self.certificateEncryption = certificateEncryption
            self.mac = mac
            self.iterations = iterations
        }

        /// The layout `openssl pkcs12 -export -legacy` writes, and the one the project's
        /// scripts already use with `SecPKCS12Import`.
        public static let legacy = Layout(keyEncryption: .pbeSHA1TripleDES, certificateEncryption: .pbeSHA1TripleDES, mac: .hmacSHA1)
        /// The OpenSSL 3 default layout.
        public static let modern = Layout(keyEncryption: .pbes2AES256, certificateEncryption: .pbes2AES256, mac: .hmacSHA256)
        /// The default for in-memory identities (docs/spikes/acme-spike.md).
        public static let `default` = legacy

        public var description: String { "key=\(keyEncryption) certs=\(certificateEncryption) mac=\(mac) iter=\(iterations)" }
    }

    /// A PKCS#12 bundle with the private key (PKCS#8 DER) and `certificates` (DER, leaf
    /// first). The key and the leaf share a `localKeyID` (SHA-1 of the leaf) so importers pair
    /// them into an identity; the remaining certificates become the identity's chain.
    public static func make(
        privateKeyPKCS8: [UInt8],
        certificates: [[UInt8]],
        password: String,
        friendlyName: String? = nil,
        layout: Layout = .default
    ) throws(PKCS12Error) -> [UInt8] {
        guard let leaf = certificates.first else { throw .noCertificate }
        let localKeyID = Array(Insecure.SHA1.hash(data: leaf))
        var leafAttributes = [attribute(OID.localKeyID, DER.octetString(localKeyID))]
        if let friendlyName { leafAttributes.append(attribute(OID.friendlyName, DER.bmpString(friendlyName))) }

        // Certificates: one SafeContents with a cert bag each.
        let certBags = certificates.enumerated().map { index, der in
            safeBag(OID.certBag,
                    DER.sequence([DER.oid(OID.x509Certificate), DER.explicit(0, DER.octetString(der))]),
                    attributes: index == 0 ? leafAttributes : [])
        }
        let certContents = DER.sequence(certBags)

        // Key: a plain keyBag or a shrouded one, in an unencrypted SafeContents.
        let keyBag: [UInt8]
        switch layout.keyEncryption {
        case .none:
            keyBag = safeBag(OID.keyBag, privateKeyPKCS8, attributes: leafAttributes)
        case .pbeSHA1TripleDES, .pbes2AES256:
            let (algorithm, encrypted) = try encrypt(privateKeyPKCS8, password: password, with: layout.keyEncryption, iterations: layout.iterations)
            keyBag = safeBag(OID.pkcs8ShroudedKeyBag, DER.sequence([algorithm, DER.octetString(encrypted)]), attributes: leafAttributes)
        }
        let keyContents = DER.sequence([keyBag])

        let certInfo: [UInt8]
        switch layout.certificateEncryption {
        case .none:
            certInfo = dataContentInfo(certContents)
        case .pbeSHA1TripleDES, .pbes2AES256:
            let (algorithm, encrypted) = try encrypt(certContents, password: password, with: layout.certificateEncryption, iterations: layout.iterations)
            let encryptedData = DER.sequence([
                DER.integer(0),
                DER.sequence([DER.oid(OID.data), algorithm, DER.implicitPrimitive(0, encrypted)]),
            ])
            certInfo = DER.sequence([DER.oid(OID.encryptedData), DER.explicit(0, encryptedData)])
        }
        let authenticatedSafe = DER.sequence([certInfo, dataContentInfo(keyContents)])

        var pfx: [[UInt8]] = [DER.integer(3), dataContentInfo(authenticatedSafe)]
        if layout.mac != .none {
            pfx.append(macData(over: authenticatedSafe, password: password, mac: layout.mac, iterations: layout.iterations))
        }
        return DER.sequence(pfx)
    }

    /// A bundle for a CryptoKit P-256 key.
    public static func make(
        privateKey: P256.Signing.PrivateKey,
        certificates: [[UInt8]],
        password: String,
        friendlyName: String? = nil,
        layout: Layout = .default
    ) throws(PKCS12Error) -> [UInt8] {
        try make(privateKeyPKCS8: ECKeyEncoding.pkcs8(privateKey), certificates: certificates, password: password,
                 friendlyName: friendlyName, layout: layout)
    }

    // MARK: - Structure

    static func attribute(_ oid: String, _ value: [UInt8]) -> [UInt8] {
        DER.sequence([DER.oid(oid), DER.set([value])])
    }

    static func safeBag(_ oid: String, _ value: [UInt8], attributes: [[UInt8]]) -> [UInt8] {
        DER.sequence([DER.oid(oid), DER.explicit(0, value)] + (attributes.isEmpty ? [] : [DER.set(attributes)]))
    }

    static func dataContentInfo(_ content: [UInt8]) -> [UInt8] {
        DER.sequence([DER.oid(OID.data), DER.explicit(0, DER.octetString(content))])
    }

    static func macData(over content: [UInt8], password: String, mac: MAC, iterations: Int) -> [UInt8] {
        let salt = randomBytes(8)
        let bmp = DER.bmpBytes(password) + [0, 0]
        let digest: [UInt8]
        let hashOID: String
        switch mac {
        case .none:
            preconditionFailure()
        case .hmacSHA1:
            let key = kdf(Insecure.SHA1.self, password: bmp, salt: salt, id: 3, iterations: iterations, length: 20)
            digest = Array(HMAC<Insecure.SHA1>.authenticationCode(for: content, using: SymmetricKey(data: key)))
            hashOID = OID.sha1
        case .hmacSHA256:
            let key = kdf(SHA256.self, password: bmp, salt: salt, id: 3, iterations: iterations, length: 32)
            digest = Array(HMAC<SHA256>.authenticationCode(for: content, using: SymmetricKey(data: key)))
            hashOID = OID.sha256
        }
        return DER.sequence([
            DER.sequence([DER.algorithm(hashOID, parameters: DER.null), DER.octetString(digest)]),
            DER.octetString(salt),
            DER.integer(iterations),
        ])
    }

    // MARK: - Encryption

    /// Encrypts `plaintext`; returns the `AlgorithmIdentifier` and the ciphertext.
    static func encrypt(_ plaintext: [UInt8], password: String, with encryption: Encryption, iterations: Int) throws(PKCS12Error) -> ([UInt8], [UInt8]) {
        switch encryption {
        case .none:
            preconditionFailure()
        case .pbeSHA1TripleDES:
            let salt = randomBytes(8)
            let bmp = DER.bmpBytes(password) + [0, 0]
            let key = kdf(Insecure.SHA1.self, password: bmp, salt: salt, id: 1, iterations: iterations, length: 24)
            let iv = kdf(Insecure.SHA1.self, password: bmp, salt: salt, id: 2, iterations: iterations, length: 8)
            let ciphertext = try cbcEncrypt(plaintext, algorithm: CCAlgorithm(kCCAlgorithm3DES), key: key, iv: iv)
            let algorithm = DER.algorithm(OID.pbeWithSHAAnd3KeyTripleDESCBC,
                                          parameters: DER.sequence([DER.octetString(salt), DER.integer(iterations)]))
            return (algorithm, ciphertext)
        case .pbes2AES256:
            let salt = randomBytes(16)
            let iv = randomBytes(16)
            let key = try pbkdf2SHA256(password: Array(password.utf8), salt: salt, iterations: iterations, length: 32)
            let ciphertext = try cbcEncrypt(plaintext, algorithm: CCAlgorithm(kCCAlgorithmAES), key: key, iv: iv)
            let kdfParameters = DER.sequence([
                DER.octetString(salt),
                DER.integer(iterations),
                DER.algorithm(OID.hmacWithSHA256, parameters: DER.null),
            ])
            let algorithm = DER.algorithm(OID.pbes2, parameters: DER.sequence([
                DER.algorithm(OID.pbkdf2, parameters: kdfParameters),
                DER.algorithm(OID.aes256CBC, parameters: DER.octetString(iv)),
            ]))
            return (algorithm, ciphertext)
        }
    }

    static func cbcEncrypt(_ plaintext: [UInt8], algorithm: CCAlgorithm, key: [UInt8], iv: [UInt8]) throws(PKCS12Error) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: plaintext.count + 32)
        var moved = 0
        let outCount = out.count
        let status = CCCrypt(CCOperation(kCCEncrypt), algorithm, CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, plaintext, plaintext.count, &out, outCount, &moved)
        guard status == kCCSuccess else { throw .cryptoFailed(status: status) }
        out.removeSubrange(moved...)
        return out
    }

    static func pbkdf2SHA256(password: [UInt8], salt: [UInt8], iterations: Int, length: Int) throws(PKCS12Error) -> [UInt8] {
        var key = [UInt8](repeating: 0, count: length)
        let status = password.withUnsafeBufferPointer { pw in
            pw.withMemoryRebound(to: CChar.self) { pwChars in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pwChars.baseAddress, pw.count, salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), UInt32(iterations), &key, length)
            }
        }
        guard status == kCCSuccess else { throw .cryptoFailed(status: status) }
        return key
    }

    /// The PKCS#12 key derivation function (RFC 7292 Appendix B.2). `password` is the BMPString
    /// form with its two-byte terminator; `id` is 1 (key), 2 (IV) or 3 (MAC key).
    public static func kdf<H: HashFunction>(_ hash: H.Type, password: [UInt8], salt: [UInt8], id: UInt8, iterations: Int, length: Int) -> [UInt8] {
        let u = H.Digest.byteCount
        let v = H.blockByteCount
        func stretch(_ bytes: [UInt8]) -> [UInt8] {
            guard !bytes.isEmpty else { return [] }
            let total = v * ((bytes.count + v - 1) / v)
            return (0..<total).map { bytes[$0 % bytes.count] }
        }
        let d = [UInt8](repeating: id, count: v)
        var i = stretch(salt) + stretch(password)
        var out: [UInt8] = []
        let blocks = (length + u - 1) / u
        for block in 0..<blocks {
            var h = H()
            h.update(data: d)
            h.update(data: i)
            var a = Array(h.finalize())
            for _ in 1..<max(iterations, 1) { a = Array(H.hash(data: a)) }
            out += a
            if block == blocks - 1 { break }
            let b = (0..<v).map { a[$0 % u] }
            // I_j = (I_j + B + 1) mod 2^(8v), for each v-byte block of I.
            for start in stride(from: 0, to: i.count, by: v) {
                var carry: UInt16 = 1
                for k in stride(from: v - 1, through: 0, by: -1) {
                    let sum = UInt16(i[start + k]) + UInt16(b[k]) + carry
                    i[start + k] = UInt8(sum & 0xFF)
                    carry = sum >> 8
                }
            }
        }
        return Array(out.prefix(length))
    }

    static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }
}

/// Why a PKCS#12 bundle could not be written.
public enum PKCS12Error: Error, Sendable, Hashable {
    case noCertificate
    /// CommonCrypto returned this `CCCryptorStatus`.
    case cryptoFailed(status: Int32)
}
#endif
