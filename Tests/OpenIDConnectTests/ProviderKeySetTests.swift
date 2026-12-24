import Auth
import Testing
@testable import OpenIDConnect

/// #0284: a provider's public keys and the signatures made with them. The keys and signatures
/// are the published examples of RFC 7515 A.2 (RS256) and A.3 (ES256).
@Suite struct ProviderKeySetTests {
    static let payload = "eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ"
    static let x = "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU"
    static let y = "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0"
    static let ecMessage = Array("eyJhbGciOiJFUzI1NiJ9.\(payload)".utf8)
    static let ecSignature = Base64.decode("DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSApmWQxfKTUJqPP3-Kg6NU1Q", alphabet: .url)!
    static let n = "ofgWCuLjybRlzo0tZWJjNiuSfb4p4fAkd_wWJcyQoTbji9k0l8W26mPddxHmfHQp-Vaw-4qPCJrcS2mJPMEzP1Pt0Bm4d4QlL-yRT-SFd2lZS-pCgNMsD1W_YpRPEwOWvG6b32690r2jZ47soMZo9wGzjb_7OMg0LOL-bSf63kpaSHSXndS5z5rexMdbBYUsLA9e-KXBdQOS-UTo7WTBEMa2R2CapHg665xsmtdVMTBQY4uDZlxvb3qCo5ZwKh9kG4LT6_I5IhlJH7aGhyxXFvUK-DWNmoudF8NAco9_h9iaGNj8q2ethFkMLs91kzk2PAcDTW9gb54h4FRWyuXpoQ"
    static let rsaMessage = Array("eyJhbGciOiJSUzI1NiJ9.\(payload)".utf8)
    static let rsaSignature = Base64.decode("cC4hiUPoj9Eetdgtv3hF80EGrhuB__dzERat0XF9g2VtQgr9PJbu3XOiZj5RZmh7AAuHIm4Bh-0Qc_lF5YKt_O8W2Fp5jujGbds9uJdbF9CUAr7t1dnZcAcQjbKBYNX4BAynRFdiuB--f_nZLgrnbyTyWzO75vRK5h6xBArLIARNPvkSjtQBMHlb1L07Qe7K0GarZRmB_eSN9383LcOLn6_dO--xi12jzDwusC-eOkHWEsqtFZESc6BfI7noOPqvhJ1phCnvWh6IeYI2w9QOYEUipUTI8np6LbgGY9Fs98rqVt5AXLIhWkWywlVmtVrBp0igcN_IoypGlUPQGe77Rw", alphabet: .url)!

    static func ec(_ extra: String = "", x: String = x, y: String = y) -> String {
        #"{"kty":"EC","crv":"P-256","x":"\#(x)","y":"\#(y)"\#(extra)}"#
    }
    static func rsa(_ extra: String = "", n: String = n, e: String = "AQAB") -> String {
        #"{"kty":"RSA","n":"\#(n)","e":"\#(e)"\#(extra)}"#
    }
    static func keySet(_ keys: String...) throws(ProviderKeyError) -> ProviderKeySet {
        try ProviderKeySet(json: Array(#"{"keys":[\#(keys.joined(separator: ","))]}"#.utf8))
    }

    @Test func publishedExamplesVerify() throws {
        let set = try Self.keySet(Self.ec(#","kid":"a","use":"sig","alg":"ES256""#), Self.rsa(#","kid":"b""#))
        let ec = try #require(set.key(id: "a", algorithm: .es256))
        let rsa = try #require(set.key(id: "b", algorithm: .rs256))
        #expect(ec.isValidSignature(Self.ecSignature, for: Self.ecMessage))
        #expect(rsa.isValidSignature(Self.rsaSignature, for: Self.rsaMessage))
    }

    @Test func changedInputIsRefused() throws {
        let set = try Self.keySet(Self.ec(), Self.rsa())
        for (key, signature, message) in [(set.keys[0], Self.ecSignature, Self.ecMessage), (set.keys[1], Self.rsaSignature, Self.rsaMessage)] {
            for index in [0, signature.count / 2, signature.count - 1] {
                var changed = signature
                changed[index] ^= 1
                #expect(!key.isValidSignature(changed, for: message))
            }
            var changed = message
            changed[5] ^= 1
            #expect(!key.isValidSignature(signature, for: changed))
            #expect(!key.isValidSignature([], for: message))
            #expect(!key.isValidSignature(Array(signature.dropLast()), for: message))
            #expect(!key.isValidSignature([0] + signature, for: message))
            #expect(!key.isValidSignature([UInt8](repeating: 0, count: signature.count), for: message))
        }
        // ES256 in a token is raw r || s; the same signature as DER is not accepted.
        #expect(!set.keys[0].isValidSignature(PublicKeyDER.ecdsaSignature(raw: Self.ecSignature), for: Self.ecMessage))
        // Each key only checks its own algorithm.
        #expect(!set.keys[0].isValidSignature(Self.rsaSignature, for: Self.rsaMessage))
        #expect(!set.keys[1].isValidSignature(Self.ecSignature, for: Self.ecMessage))
    }

    @Test func keyIsChosenByIDAndAlgorithm() throws {
        let set = try Self.keySet(Self.ec(#","kid":"a""#), Self.rsa(#","kid":"a""#), Self.rsa(#","kid":"b""#))
        #expect(set.key(id: "a", algorithm: .es256)?.algorithm == .es256)
        #expect(set.key(id: "a", algorithm: .rs256)?.algorithm == .rs256)
        #expect(set.key(id: "b", algorithm: .es256) == nil)
        #expect(set.key(id: "c", algorithm: .rs256) == nil)
        // No kid: only when one key fits.
        #expect(set.key(id: nil, algorithm: .es256) != nil)
        #expect(set.key(id: nil, algorithm: .rs256) == nil)
    }

    @Test func otherKindsOfKeysAreSkipped() throws {
        let set = try Self.keySet(
            #"{"kty":"OKP","crv":"Ed25519","x":"11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"}"#,
            #"{"kty":"oct","k":"AAAA"}"#,
            #"{"kty":"EC","crv":"P-384","x":"AAAA","y":"AAAA"}"#,
            Self.ec(#","use":"enc""#), Self.rsa(#","alg":"RS512""#), Self.rsa(#","alg":"HS256""#),
            Self.rsa(n: String(repeating: "_", count: 172)),    // 1032 bits: too weak
            Self.rsa(n: String(repeating: "_", count: 1024)))   // 6144 bits: too slow
        #expect(set.keys.isEmpty)
    }

    @Test(arguments: [
        "", "[]", "{}", #"{"keys":{}}"#, #"{"keys":[1]}"#, #"{"keys":[],"keys":[]}"#, #"{"keys":[{}]}"#, #"{"keys":[]} x"#,
        #"{"keys":[{"kty":"RSA","n":"AQAB"}]}"#, #"{"keys":[{"kty":1}]}"#,
        #"{"keys":[\#(ec(#","x":"AAAA""#))]}"#,          // x twice
        #"{"keys":[\#(ec(y: x))]}"#,                     // not on the curve
        #"{"keys":[\#(ec(x: "AAAA"))]}"#,                // too short
        #"{"keys":[\#(ec(x: x + "="))]}"#,               // padded
        #"{"keys":[\#(rsa(e: "AQ"))]}"#,                 // exponent 1
        #"{"keys":[\#(rsa(e: "AQAA"))]}"#,               // even exponent
        #"{"keys":[\#(rsa(e: "AQAAAAAB"))]}"#,           // huge exponent
    ])
    func badKeySetsAreRefused(json: String) {
        #expect(throws: ProviderKeyError.malformed) { try ProviderKeySet(json: Array(json.utf8)) }
    }

    @Test func limitsAndRepeatedIDs() {
        #expect(throws: ProviderKeyError.tooLarge) {
            try ProviderKeySet(json: [UInt8](repeating: 0x20, count: ProviderKeySet.maximumLength + 1))
        }
        let many = [String](repeating: #"{"kty":"oct"}"#, count: ProviderKeySet.maximumKeys + 1).joined(separator: ",")
        #expect(throws: ProviderKeyError.tooLarge) { try ProviderKeySet(json: Array(#"{"keys":[\#(many)]}"#.utf8)) }
        #expect(throws: ProviderKeyError.duplicateKeyID) { try Self.keySet(Self.ec(#","kid":"a""#), Self.ec(#","kid":"a""#)) }
    }
}
