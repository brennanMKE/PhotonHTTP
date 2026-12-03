public import Foundation

/// A minimal ASN.1 DER encoder (#0147): just enough for PKCS#10 CSRs, X.509 certificates,
/// SEC1/PKCS#8 keys and PKCS#12. Each function returns one complete TLV; compose them by
/// nesting. Not on the request path, so plain `[UInt8]` values are fine.
public enum DER {
    // Universal tags.
    public static let booleanTag: UInt8 = 0x01
    public static let integerTag: UInt8 = 0x02
    public static let bitStringTag: UInt8 = 0x03
    public static let octetStringTag: UInt8 = 0x04
    public static let nullTag: UInt8 = 0x05
    public static let oidTag: UInt8 = 0x06
    public static let utf8StringTag: UInt8 = 0x0C
    public static let printableStringTag: UInt8 = 0x13
    public static let ia5StringTag: UInt8 = 0x16
    public static let utcTimeTag: UInt8 = 0x17
    public static let generalizedTimeTag: UInt8 = 0x18
    public static let bmpStringTag: UInt8 = 0x1E
    public static let sequenceTag: UInt8 = 0x30
    public static let setTag: UInt8 = 0x31

    /// One TLV with a definite length.
    public static func tlv(_ tag: UInt8, _ content: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [tag]
        out.reserveCapacity(content.count + 6)
        appendLength(content.count, to: &out)
        out += content
        return out
    }

    static func appendLength(_ length: Int, to out: inout [UInt8]) {
        if length < 0x80 {
            out.append(UInt8(length))
            return
        }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xFF), at: 0)
            value >>= 8
        }
        out.append(0x80 | UInt8(bytes.count))
        out += bytes
    }

    public static func sequence(_ elements: [[UInt8]]) -> [UInt8] { tlv(sequenceTag, elements.flatMap { $0 }) }

    /// A SET OF, with its elements sorted as DER requires.
    public static func set(_ elements: [[UInt8]]) -> [UInt8] {
        tlv(setTag, elements.sorted { $0.lexicographicallyPrecedes($1) }.flatMap { $0 })
    }

    public static func boolean(_ value: Bool) -> [UInt8] { tlv(booleanTag, [value ? 0xFF : 0x00]) }
    public static let null: [UInt8] = [nullTag, 0x00]

    public static func integer(_ value: Int) -> [UInt8] {
        precondition(value >= 0, "negative INTEGER not needed")
        var bytes: [UInt8] = []
        var v = value
        repeat {
            bytes.insert(UInt8(v & 0xFF), at: 0)
            v >>= 8
        } while v > 0
        return unsignedInteger(bytes)
    }

    /// An INTEGER from big-endian unsigned magnitude bytes (leading zeros stripped, a 0x00
    /// prepended when the top bit is set).
    public static func unsignedInteger(_ magnitude: [UInt8]) -> [UInt8] {
        var bytes = Array(magnitude.drop { $0 == 0 })
        if bytes.isEmpty { bytes = [0] }
        if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
        return tlv(integerTag, bytes)
    }

    public static func octetString(_ bytes: [UInt8]) -> [UInt8] { tlv(octetStringTag, bytes) }

    /// A BIT STRING with no unused bits.
    public static func bitString(_ bytes: [UInt8]) -> [UInt8] { tlv(bitStringTag, [0] + bytes) }

    public static func utf8String(_ string: String) -> [UInt8] { tlv(utf8StringTag, Array(string.utf8)) }
    public static func ia5String(_ string: String) -> [UInt8] { tlv(ia5StringTag, Array(string.utf8)) }
    public static func bmpString(_ string: String) -> [UInt8] { tlv(bmpStringTag, bmpBytes(string)) }

    /// UTF-16 big-endian code units, no terminator (BMPString content).
    public static func bmpBytes(_ string: String) -> [UInt8] {
        string.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }

    /// An OBJECT IDENTIFIER from dotted form, for example `"1.2.840.10045.2.1"`.
    public static func oid(_ dotted: String) -> [UInt8] { tlv(oidTag, oidContent(dotted)) }

    static func oidContent(_ dotted: String) -> [UInt8] {
        let arcs = dotted.split(separator: ".").map { UInt64($0)! }
        precondition(arcs.count >= 2)
        var out: [UInt8] = []
        func base128(_ value: UInt64) {
            var chunk: [UInt8] = [UInt8(value & 0x7F)]
            var v = value >> 7
            while v > 0 {
                chunk.insert(UInt8(v & 0x7F) | 0x80, at: 0)
                v >>= 7
            }
            out += chunk
        }
        base128(arcs[0] * 40 + arcs[1])
        for arc in arcs.dropFirst(2) { base128(arc) }
        return out
    }

    /// `[n] EXPLICIT`: a constructed context-specific wrapper around complete TLVs.
    public static func explicit(_ number: UInt8, _ content: [UInt8]) -> [UInt8] { tlv(0xA0 | number, content) }

    /// `[n] IMPLICIT` for a primitive type: the content octets with a context-specific tag.
    public static func implicitPrimitive(_ number: UInt8, _ content: [UInt8]) -> [UInt8] { tlv(0x80 | number, content) }

    /// `[n] IMPLICIT` for a constructed type (SET/SEQUENCE): the content of the elements.
    public static func implicitConstructed(_ number: UInt8, _ elements: [[UInt8]]) -> [UInt8] {
        tlv(0xA0 | number, elements.flatMap { $0 })
    }

    /// X.509 Time: UTCTime through 2049, GeneralizedTime from 2050 (RFC 5280 §4.1.2.5).
    public static func time(_ date: Date) -> [UInt8] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = c.year!
        func two(_ v: Int) -> String { v < 10 ? "0\(v)" : "\(v)" }
        let rest = two(c.month!) + two(c.day!) + two(c.hour!) + two(c.minute!) + two(c.second!) + "Z"
        if year < 2050 {
            return tlv(utcTimeTag, Array((two(year % 100) + rest).utf8))
        }
        return tlv(generalizedTimeTag, Array((String(year) + rest).utf8))
    }

    /// `AlgorithmIdentifier` with absent parameters, or with the given parameters TLV.
    public static func algorithm(_ oid: String, parameters: [UInt8]? = nil) -> [UInt8] {
        sequence([DER.oid(oid)] + (parameters.map { [$0] } ?? []))
    }
}

/// Object identifiers used by the ACME target.
public enum OID {
    public static let ecPublicKey = "1.2.840.10045.2.1"
    public static let prime256v1 = "1.2.840.10045.3.1.7"
    public static let rsaEncryption = "1.2.840.113549.1.1.1"
    public static let ecdsaWithSHA256 = "1.2.840.10045.4.3.2"
    public static let sha256WithRSAEncryption = "1.2.840.113549.1.1.11"
    public static let commonName = "2.5.4.3"
    public static let organizationName = "2.5.4.10"
    public static let authorityKeyIdentifier = "2.5.29.35"
    public static let subjectAltName = "2.5.29.17"
    public static let basicConstraints = "2.5.29.19"
    public static let keyUsage = "2.5.29.15"
    public static let extendedKeyUsage = "2.5.29.37"
    public static let serverAuth = "1.3.6.1.5.5.7.3.1"
    public static let extensionRequest = "1.2.840.113549.1.9.14"
    // PKCS#7 / PKCS#12
    public static let data = "1.2.840.113549.1.7.1"
    public static let encryptedData = "1.2.840.113549.1.7.6"
    public static let keyBag = "1.2.840.113549.1.12.10.1.1"
    public static let pkcs8ShroudedKeyBag = "1.2.840.113549.1.12.10.1.2"
    public static let certBag = "1.2.840.113549.1.12.10.1.3"
    public static let x509Certificate = "1.2.840.113549.1.9.22.1"
    public static let friendlyName = "1.2.840.113549.1.9.20"
    public static let localKeyID = "1.2.840.113549.1.9.21"
    public static let pbeWithSHAAnd3KeyTripleDESCBC = "1.2.840.113549.1.12.1.3"
    public static let pbes2 = "1.2.840.113549.1.5.13"
    public static let pbkdf2 = "1.2.840.113549.1.5.12"
    public static let hmacWithSHA256 = "1.2.840.113549.2.9"
    public static let aes256CBC = "2.16.840.1.101.3.4.1.42"
    public static let sha1 = "1.3.14.3.2.26"
    public static let sha256 = "2.16.840.1.101.3.4.2.1"
}

/// A DER parse failure.
public struct DERError: Error, Sendable, Hashable, CustomStringConvertible {
    public var description: String
    init(_ description: String) { self.description = description }
}

/// One parsed TLV. `content` indexes into the bytes it was read from.
public struct DERNode: Sendable {
    public var tag: UInt8
    public var content: ArraySlice<UInt8>
    /// The whole TLV (tag, length and content), for example to hash or re-sign a `tbsCertificate`.
    public var encoded: ArraySlice<UInt8>

    public var isConstructed: Bool { tag & 0x20 != 0 }

    /// The children of a constructed node.
    public func children() throws(DERError) -> [DERNode] {
        guard isConstructed else { throw DERError("tag 0x\(String(tag, radix: 16)) is not constructed") }
        var reader = DERReader(content)
        var out: [DERNode] = []
        while !reader.isAtEnd { out.append(try reader.read()) }
        return out
    }

    /// The dotted form of an OBJECT IDENTIFIER.
    public func oid() throws(DERError) -> String {
        guard tag == DER.oidTag, !content.isEmpty else { throw DERError("not an OID") }
        var arcs: [UInt64] = []
        var value: UInt64 = 0
        for byte in content {
            value = value << 7 | UInt64(byte & 0x7F)
            if byte & 0x80 == 0 {
                arcs.append(value)
                value = 0
            }
        }
        guard !arcs.isEmpty else { throw DERError("empty OID") }
        let head = arcs[0]
        let firstArc: UInt64 = head < 40 ? 0 : (head < 80 ? 1 : 2)
        let parts = [firstArc, head - firstArc * 40] + arcs.dropFirst()
        return parts.map(String.init).joined(separator: ".")
    }

    /// A UTCTime or GeneralizedTime value (UTC, `Z` form as DER requires).
    public func time() throws(DERError) -> Date {
        guard let text = String(bytes: content, encoding: .ascii), text.hasSuffix("Z") else {
            throw DERError("not a DER time")
        }
        let digits = Array(text.dropLast())
        var year: Int
        var rest: ArraySlice<Character>
        switch tag {
        case DER.utcTimeTag where digits.count == 12:
            let yy = Int(String(digits[0..<2]))!
            year = yy < 50 ? 2000 + yy : 1900 + yy
            rest = digits[2...]
        case DER.generalizedTimeTag where digits.count == 14:
            year = Int(String(digits[0..<4]))!
            rest = digits[4...]
        default:
            throw DERError("unsupported time format \(text)")
        }
        func field(_ offset: Int) -> Int? { Int(String(rest[rest.startIndex + offset ..< rest.startIndex + offset + 2])) }
        guard let month = field(0), let day = field(2), let hour = field(4), let minute = field(6), let second = field(8) else {
            throw DERError("bad time \(text)")
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: components) else { throw DERError("bad time \(text)") }
        return date
    }
}

/// Reads consecutive DER TLVs from a byte slice. Definite lengths only (DER).
public struct DERReader {
    private let bytes: ArraySlice<UInt8>
    private var index: Int

    public init(_ bytes: ArraySlice<UInt8>) {
        self.bytes = bytes
        self.index = bytes.startIndex
    }

    public init(_ bytes: [UInt8]) { self.init(bytes[...]) }

    public var isAtEnd: Bool { index >= bytes.endIndex }

    public mutating func read() throws(DERError) -> DERNode {
        let start = index
        guard index < bytes.endIndex else { throw DERError("unexpected end of input") }
        let tag = bytes[index]
        guard tag & 0x1F != 0x1F else { throw DERError("multi-byte tags are not supported") }
        index += 1
        guard index < bytes.endIndex else { throw DERError("missing length") }
        let first = bytes[index]
        index += 1
        var length = 0
        if first < 0x80 {
            length = Int(first)
        } else {
            let count = Int(first & 0x7F)
            guard count > 0, count <= 4 else { throw DERError("indefinite or oversized length") }
            guard bytes.endIndex - index >= count else { throw DERError("truncated length") }
            for _ in 0..<count {
                length = length << 8 | Int(bytes[index])
                index += 1
            }
        }
        guard bytes.endIndex - index >= length else { throw DERError("content runs past the end") }
        let content = bytes[index ..< index + length]
        index += length
        return DERNode(tag: tag, content: content, encoded: bytes[start ..< index])
    }
}
