import Testing
@testable import Auth
#if canImport(CommonCrypto)
import CommonCrypto
#endif

/// ``PortableSHA256`` (#0154) against FIPS 180-4, RFC 4231 and RFC 7914/6070-style vectors, and,
/// where CommonCrypto exists, against CommonCrypto on varied inputs.
@Suite struct PortableSHA256Tests {
    static func hex(_ bytes: [UInt8]) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        for b in bytes { out.append(digits[Int(b >> 4)]); out.append(digits[Int(b & 15)]) }
        return String(decoding: out, as: UTF8.self)
    }

    static func sha256(_ data: [UInt8]) -> String {
        var out = [UInt8](repeating: 0, count: 32)
        data.withUnsafeBytes { d in out.withUnsafeMutableBytes { PortableSHA256.hash(d, into: $0) } }
        return hex(out)
    }

    static func hmac(key: [UInt8], data: [UInt8]) -> String {
        var out = [UInt8](repeating: 0, count: 32)
        key.withUnsafeBytes { k in data.withUnsafeBytes { d in out.withUnsafeMutableBytes { PortableSHA256.hmac(key: k, data: d, into: $0) } } }
        return hex(out)
    }

    static func pbkdf2(_ password: String, _ salt: String, _ iterations: Int, _ length: Int) -> String {
        var out = [UInt8](repeating: 0, count: length)
        Array(password.utf8).withUnsafeBytes { p in
            Array(salt.utf8).withUnsafeBytes { s in
                out.withUnsafeMutableBytes { PortableSHA256.pbkdf2(password: p, salt: s, iterations: iterations, into: $0) }
            }
        }
        return hex(out)
    }

    @Test func fipsVectors() {
        #expect(Self.sha256([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(Self.sha256(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(Self.sha256(Array("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))
                == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        #expect(Self.sha256([UInt8](repeating: UInt8(ascii: "a"), count: 1_000_000))
                == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    @Test func incrementalMatchesOneShot() {
        let data = (0..<1000).map { UInt8(truncatingIfNeeded: $0 &* 31) }
        for split in [0, 1, 55, 56, 63, 64, 65, 500, 999, 1000] {
            var hasher = PortableSHA256()
            data[..<split].withUnsafeBytes { hasher.update($0) }
            data[split...].withUnsafeBytes { hasher.update($0) }
            var out = [UInt8](repeating: 0, count: 32)
            out.withUnsafeMutableBytes { hasher.finalize(into: $0) }
            #expect(Self.hex(out) == Self.sha256(data), "split at \(split)")
        }
    }

    @Test func rfc4231Vectors() {
        #expect(Self.hmac(key: [UInt8](repeating: 0x0b, count: 20), data: Array("Hi There".utf8))
                == "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
        #expect(Self.hmac(key: Array("Jefe".utf8), data: Array("what do ya want for nothing?".utf8))
                == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        #expect(Self.hmac(key: [UInt8](repeating: 0xaa, count: 131), data: Array("Test Using Larger Than Block-Size Key - Hash Key First".utf8))
                == "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
    }

    @Test func pbkdf2Vectors() {
        #expect(Self.pbkdf2("password", "salt", 1, 32) == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
        #expect(Self.pbkdf2("password", "salt", 2, 32) == "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")
        #expect(Self.pbkdf2("password", "salt", 4096, 32) == "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
        // RFC 7914 §11: two output blocks.
        #expect(Self.pbkdf2("passwd", "salt", 1, 64)
                == "55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783")
    }

    #if canImport(CommonCrypto)
    @Test func matchesCommonCrypto() {
        for length in [0, 1, 31, 32, 63, 64, 65, 127, 128, 129, 1000] {
            let data = (0..<length).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }
            var cc = [UInt8](repeating: 0, count: 32)
            data.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG($0.count), &cc) }
            #expect(Self.hex(cc) == Self.sha256(data), "length \(length)")
            let key = Array(data.prefix(70))
            var ccMac = [UInt8](repeating: 0, count: 32)
            CCHmac(CCHmacAlgorithm(kCCHmacAlgSHA256), key, key.count, data, data.count, &ccMac)
            #expect(Self.hex(ccMac) == Self.hmac(key: key, data: data), "hmac length \(length)")
        }
    }
    #endif
}
