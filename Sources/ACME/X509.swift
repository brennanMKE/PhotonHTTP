public import Foundation

/// A subject alternative name: a DNS name or an IP address (#0147).
public enum SubjectAlternativeName: Sendable, Hashable {
    case dns(String)
    /// 4 (IPv4) or 16 (IPv6) address bytes.
    case ip([UInt8])

    /// `.ip` for an IPv4/IPv6 literal, else `.dns`.
    public init(_ name: String) {
        var v4 = in_addr()
        var v6 = in6_addr()
        if inet_pton(AF_INET, name, &v4) == 1 {
            self = .ip(withUnsafeBytes(of: &v4) { Array($0) })
        } else if inet_pton(AF_INET6, name, &v6) == 1 {
            self = .ip(withUnsafeBytes(of: &v6) { Array($0) })
        } else {
            self = .dns(name)
        }
    }

    /// The `GeneralName` TLV: `[2] dNSName` or `[7] iPAddress`.
    var generalName: [UInt8] {
        switch self {
        case .dns(let name): DER.implicitPrimitive(2, Array(name.utf8))
        case .ip(let bytes): DER.implicitPrimitive(7, bytes)
        }
    }

    /// The `subjectAltName` extension value: `GeneralNames` (a SEQUENCE).
    static func extensionValue(_ names: [SubjectAlternativeName]) -> [UInt8] {
        DER.sequence(names.map(\.generalName))
    }
}

/// X.509 helpers shared by the CSR and certificate builders.
enum X509 {
    /// `Name` with a single `CN`, or the empty name.
    static func name(commonName: String?) -> [UInt8] {
        guard let commonName else { return DER.sequence([]) }
        return DER.sequence([DER.set([DER.sequence([DER.oid(OID.commonName), DER.utf8String(commonName)])])])
    }

    /// The CN for a list of names: the first DNS name if it fits the 64-character limit.
    static func commonName(for names: [SubjectAlternativeName]) -> String? {
        for case .dns(let name) in names where name.utf8.count <= 64 { return name }
        return nil
    }

    static func `extension`(_ oid: String, critical: Bool = false, _ value: [UInt8]) -> [UInt8] {
        DER.sequence([DER.oid(oid)] + (critical ? [DER.boolean(true)] : []) + [DER.octetString(value)])
    }

    static let ecdsaWithSHA256 = DER.algorithm(OID.ecdsaWithSHA256)
}

/// Builds and signs X.509 v3 certificates (#0147). Used by the spike's tests to make
/// certificates without a CA, and by #0151 for the self-signed placeholder served until the
/// first ACME certificate arrives. Signing goes through the crypto seam (#0164).
public enum CertificateBuilder {
    /// A server certificate for `names` whose public key is `subjectPublicKeyInfo` (DER),
    /// signed by `issuerKey` (the subject's own key when self-signed). `isCA` makes a CA
    /// certificate (basicConstraints CA:TRUE, keyCertSign).
    public static func make(
        subjectPublicKeyInfo: [UInt8],
        names: [SubjectAlternativeName],
        commonName: String? = nil,
        notBefore: Date,
        notAfter: Date,
        serial: [UInt8]? = nil,
        isCA: Bool = false,
        issuerName: String? = nil,
        issuerKey: any ACMESigningKey,
        authorityKeyIdentifier: [UInt8]? = nil
    ) throws -> [UInt8] {
        let signatureAlgorithm = issuerKey.algorithm.x509SignatureAlgorithm
        var serialBytes = serial ?? (0..<16).map { _ in UInt8.random(in: 0...255) }
        serialBytes[0] &= 0x7F   // positive, 16 bytes at most (RFC 5280 §4.1.2.2)
        if serialBytes.allSatisfy({ $0 == 0 }) { serialBytes[serialBytes.count - 1] = 1 }
        let subjectCN = commonName ?? X509.commonName(for: names)
        var extensions: [[UInt8]] = []
        if isCA {
            extensions.append(X509.extension(OID.basicConstraints, critical: true, DER.sequence([DER.boolean(true)])))
            // keyUsage keyCertSign (bit 5) + digitalSignature (bit 0): bits 1000 0100, 2 unused.
            extensions.append(X509.extension(OID.keyUsage, critical: true, DER.tlv(DER.bitStringTag, [0x02, 0x84])))
        } else {
            extensions.append(X509.extension(OID.basicConstraints, critical: true, DER.sequence([])))
            // keyUsage digitalSignature (bit 0): 1000 0000, 7 unused.
            extensions.append(X509.extension(OID.keyUsage, critical: true, DER.tlv(DER.bitStringTag, [0x07, 0x80])))
            extensions.append(X509.extension(OID.extendedKeyUsage, DER.sequence([DER.oid(OID.serverAuth)])))
        }
        if !names.isEmpty {
            extensions.append(X509.extension(OID.subjectAltName, SubjectAlternativeName.extensionValue(names)))
        }
        if let authorityKeyIdentifier {
            // AuthorityKeyIdentifier ::= SEQUENCE { keyIdentifier [0] IMPLICIT OCTET STRING, … }
            extensions.append(X509.extension(OID.authorityKeyIdentifier,
                                             DER.sequence([DER.implicitPrimitive(0, authorityKeyIdentifier)])))
        }
        let tbs = DER.sequence([
            DER.explicit(0, DER.integer(2)),   // v3
            DER.unsignedInteger(serialBytes),
            signatureAlgorithm,
            X509.name(commonName: issuerName ?? subjectCN),
            DER.sequence([DER.time(notBefore), DER.time(notAfter)]),
            X509.name(commonName: subjectCN),
            subjectPublicKeyInfo,
            DER.explicit(3, DER.sequence(extensions)),
        ])
        let signature = try issuerKey.x509Signature(for: tbs)
        return DER.sequence([tbs, signatureAlgorithm, DER.bitString(signature)])
    }
}

/// The fields of a DER certificate that certificate management needs (#0147): validity and
/// names. Parsing only; no signature or trust evaluation.
public struct CertificateInfo: Sendable, Hashable {
    public var serial: [UInt8]
    public var notBefore: Date
    public var notAfter: Date
    /// DNS names and IP addresses from the subjectAltName extension.
    public var subjectAlternativeNames: [SubjectAlternativeName]
    /// The DER `SubjectPublicKeyInfo`, to match a certificate to its key.
    public var subjectPublicKeyInfo: [UInt8]
    /// The `keyIdentifier` of the authorityKeyIdentifier extension, when present: the first
    /// half of an RFC 9773 certificate ID (#0151).
    public var authorityKeyIdentifier: [UInt8]?
    /// The issuer's common name and organization, for display (`R11, Let's Encrypt`).
    public var issuer: String

    public init(der: [UInt8]) throws(DERError) {
        var top = DERReader(der)
        let certificate = try top.read()
        guard certificate.tag == DER.sequenceTag else { throw DERError("certificate is not a SEQUENCE") }
        let parts = try certificate.children()
        guard parts.count == 3 else { throw DERError("certificate has \(parts.count) parts") }
        var fields = try parts[0].children()
        if fields.first?.tag == 0xA0 { fields.removeFirst() }   // [0] version
        guard fields.count >= 6 else { throw DERError("tbsCertificate is too short") }
        serial = Array(fields[0].content)
        let validity = try fields[3].children()
        guard validity.count == 2 else { throw DERError("bad validity") }
        notBefore = try validity[0].time()
        notAfter = try validity[1].time()
        subjectPublicKeyInfo = Array(fields[5].encoded)
        issuer = try Self.displayName(fields[2])
        var authorityKeyIdentifier: [UInt8]?
        var names: [SubjectAlternativeName] = []
        if let extensionsWrapper = fields.dropFirst(6).first(where: { $0.tag == 0xA3 }),
           let extensions = try extensionsWrapper.children().first?.children() {
            for ext in extensions {
                let items = try ext.children()
                guard let id = items.first, let value = items.last, value.tag == DER.octetStringTag else { continue }
                let oid = try id.oid()
                if oid == OID.authorityKeyIdentifier {
                    var reader = DERReader(value.content)
                    if let keyID = try reader.read().children().first(where: { $0.tag == 0x80 }) {
                        authorityKeyIdentifier = Array(keyID.content)
                    }
                    continue
                }
                guard oid == OID.subjectAltName else { continue }
                var reader = DERReader(value.content)
                for name in try reader.read().children() {
                    switch name.tag {
                    case 0x82: names.append(.dns(String(decoding: name.content, as: UTF8.self)))
                    case 0x87: names.append(.ip(Array(name.content)))
                    default: continue
                    }
                }
            }
        }
        subjectAlternativeNames = names
        self.authorityKeyIdentifier = authorityKeyIdentifier
    }

    /// `CN, O` of a `Name` (either may be missing); empty when it has neither.
    static func displayName(_ name: DERNode) throws(DERError) -> String {
        var commonName: String?
        var organization: String?
        guard name.isConstructed else { return "" }
        for set in try name.children() where set.isConstructed {
            for attribute in try set.children() where attribute.isConstructed {
                let parts = try attribute.children()
                guard parts.count == 2 else { continue }
                let value = String(decoding: parts[1].content, as: UTF8.self)
                switch try parts[0].oid() {
                case OID.commonName: commonName = value
                case OID.organizationName: organization = value
                default: continue
                }
            }
        }
        return [commonName, organization].compactMap { $0 }.joined(separator: ", ")
    }

    /// The subjectAltName entries as text: DNS names as is, IP addresses in their usual
    /// notation (the form the configuration uses).
    public var names: [String] {
        subjectAlternativeNames.map { name in
            switch name {
            case .dns(let dns):
                return dns
            case .ip(let bytes):
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                let family = bytes.count == 4 ? AF_INET : AF_INET6
                let ok = bytes.withUnsafeBytes { inet_ntop(family, $0.baseAddress, &buffer, socklen_t(buffer.count)) } != nil
                return ok ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
            }
        }
    }
}
