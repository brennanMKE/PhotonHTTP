// The ngtcp2 engine's HKDF (#0220): Linux with OpenSSL, macOS with the NGTCP2 trait.
#if HTTP3 && ((os(Linux) && OpenSSL) || NGTCP2)
import CNGTCP2
import Testing

/// PhotonHTTP replaces ngtcp2's HKDF functions (EVP_KDF per call) with HMAC over a context
/// each thread keeps (#0220). Every QUIC key, IV, header-protection key and stateless reset
/// token comes from them, so they must give exactly what ngtcp2's own give.
@Suite struct NGTCP2HKDFTests {
    @Test func photonHKDFMatchesNGTCP2sOwn() {
        // Extract, expand and both, SHA-256 and SHA-384, output lengths 1 to 100, empty salts
        // and infos: 0 mismatches, and the fast path ran (not the fallback, which returns -1).
        #expect(photon_quic_hkdf_selftest() == 0)
    }

    @Test func photonHKDFMatchesRFC5869() {
        // RFC 5869 Appendix A.1 (SHA-256, test case 1), through ngtcp2's public HKDF.
        var md = ngtcp2_crypto_md()
        ngtcp2_crypto_md_init(&md, UnsafeMutableRawPointer(mutating: UnsafeRawPointer(EVP_sha256())))
        let ikm = [UInt8](repeating: 0x0b, count: 22)
        let salt: [UInt8] = Array(0x00...0x0c)
        let info: [UInt8] = Array(0xf0...0xf9)
        var okm = [UInt8](repeating: 0, count: 42)
        #expect(ngtcp2_crypto_hkdf(&okm, okm.count, &md, ikm, ikm.count, salt, salt.count, info, info.count) == 0)
        #expect(hex(okm) == "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
        var prk = [UInt8](repeating: 0, count: 32)
        #expect(ngtcp2_crypto_hkdf_extract(&prk, &md, ikm, ikm.count, salt, salt.count) == 0)
        #expect(hex(prk) == "077709362c2e32df0ddc3f0dc47bba6390b6c73bb50f9c3122ec844ad7c2b3e5")
        var expanded = [UInt8](repeating: 0, count: 42)
        #expect(ngtcp2_crypto_hkdf_expand(&expanded, expanded.count, &md, prk, prk.count, info, info.count) == 0)
        #expect(expanded == okm)
    }

    private func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String($0, radix: 16).count == 1 ? "0" + String($0, radix: 16) : String($0, radix: 16) }.joined()
    }
}
#endif
