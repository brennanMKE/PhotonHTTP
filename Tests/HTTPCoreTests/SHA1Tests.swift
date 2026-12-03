import Testing
@testable import HTTPCore

/// The portable SHA-1 behind `Sec-WebSocket-Accept` off Apple platforms (#0154).
@Suite struct SHA1Tests {
    static func hex(_ parts: [String]) -> String {
        let arrays = parts.map { Array($0.utf8) }
        func go(_ i: Int, _ acc: [UnsafeRawBufferPointer]) -> [UInt8] {
            if i == arrays.count { return SHA1.hash(acc) }
            return arrays[i].withUnsafeBytes { go(i + 1, acc + [$0]) }
        }
        return go(0, []).map { String($0, radix: 16).count == 1 ? "0" + String($0, radix: 16) : String($0, radix: 16) }.joined()
    }

    @Test func fipsVectors() {
        #expect(Self.hex([""]) == "da39a3ee5e6b4b0d3255bfef95601890afd80709")
        #expect(Self.hex(["abc"]) == "a9993e364706816aba3e25717850c26c9cd0d89d")
        #expect(Self.hex(["abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"]) == "84983e441c3bd26ebaae4aa1f95129e5e54670f1")
    }

    @Test func partsAreConcatenated() {
        #expect(Self.hex(["ab", "c"]) == Self.hex(["abc"]))
        // RFC 6455 §1.3: the sample key plus the GUID.
        #expect(Self.hex(["dGhlIHNhbXBsZSBub25jZQ==", "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"])
                == "b37a4f2cc0624f1690f64606cf385945b2bec4ea")
    }
}
