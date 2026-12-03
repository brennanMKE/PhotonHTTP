@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing

/// JWS ES256 and JWK thumbprints against the RFC test vectors (#0147).
@Suite struct JWSTests {
    /// RFC 7515 Appendix A.3: the published ES256 signature verifies with the published key,
    /// so raw `r || s` handling and base64url decoding are right.
    @Test func rfc7515AppendixA3SignatureVerifies() throws {
        let x = try #require(Base64URL.decode("f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU"))
        let y = try #require(Base64URL.decode("x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0"))
        let d = try #require(Base64URL.decode("jpsQnnGQmL-YBIffH1136cspYG6-0iY7X1fCE9-E9LI"))
        let publicKey = try P256.Signing.PublicKey(x963Representation: [0x04] + x + y)
        let privateKey = try P256.Signing.PrivateKey(rawRepresentation: d)
        #expect(privateKey.publicKey.x963Representation == publicKey.x963Representation)
        #expect(JWK(publicKey) == .ec(crv: "P-256", x: "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU", y: "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0"))

        let signingInput = Array("eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJqb2UiLA0KICJleHAiOjEzMDA4MTkzODAsDQogImh0dHA6Ly9leGFtcGxlLmNvbS9pc19yb290Ijp0cnVlfQ".utf8)
        let signature = try #require(Base64URL.decode("DtEhU3ljbEg8L38VWAfUAqOyKAM6-Xx-F4GawxaepmXFCgfTjDxw5djxLa8ISlSApmWQxfKTUJqPP3-Kg6NU1Q"))
        #expect(signature.count == 64)
        #expect(Array(signature.prefix(4)) == [14, 209, 33, 83])   // R from the RFC table
        #expect(JWS.verifyES256(signature, signingInput: signingInput, key: publicKey))
        var tampered = signingInput
        tampered[0] ^= 1
        #expect(!JWS.verifyES256(signature, signingInput: tampered, key: publicKey))

        // Our signatures (randomized ECDSA) verify the same way.
        let ours = try JWS.signES256(signingInput, key: privateKey)
        #expect(ours.count == 64)
        #expect(JWS.verifyES256(ours, signingInput: signingInput, key: publicKey))
    }

    /// RFC 7638 §3.1.
    @Test func rfc7638Thumbprint() {
        let n = "0vx7agoebGcQSuuPiLJXZptN9nndrQmbXEps2aiAFbWhM78LhWx4cbbfAAtVT86zwu1RK7aPFFxuhDR1L6tSoc_BJECPebWKRXjBZCiFV4n3oknjhMstn64tZ_2W-5JsGY4Hc5n9yBXArwl93lqt7_RN5w6Cf0h4QyQ5v-65YGjQR0_FDW2QvzqY368QQMicAtaSqzs8KJZgnYb9c7d0zgdAZHzu6qMQvRL5hajrn1n91CbOpbISD08qNLyrdkt-bFTWhAI4vMQFh6WeZu0fM4lFd2NcRwr3XPksINHaQ-G_xBniIqbw0Ls1jF44-csFCur-kEgU8awapJzKnqDKgw"
        let jwk = JWK.rsa(n: n, e: "AQAB")
        #expect(jwk.canonicalJSON == #"{"e":"AQAB","kty":"RSA","n":"\#(n)"}"#)
        #expect(jwk.thumbprint == "NzbLsXh8uDCcd-6MNwXF4W_7noWXFZAfHkxZsRGC9Xs")
    }

    @Test func ecThumbprintUsesTheCanonicalMemberOrder() {
        let jwk = JWK.ec(crv: "P-256", x: "f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU", y: "x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0")
        #expect(jwk.canonicalJSON == #"{"crv":"P-256","kty":"EC","x":"f83OJ3D2xF1Bg8vub9tLe1gHMzV76e8Tus9uPHvRVEU","y":"x_FEzRu9m36HLN_tue659LNpXW6pCyStikYjKIWI5a0"}"#)
        #expect(jwk.thumbprint == Base64URL.encode(SHA256.hash(data: Array(jwk.canonicalJSON.utf8))))
    }

    @Test func flattenedJWSForACME() throws {
        let key = P256.Signing.PrivateKey()
        let body = try JWS.sign(payload: Array(#"{"termsOfServiceAgreed":true}"#.utf8),
                                url: "https://127.0.0.1:14000/sign-me-up", nonce: "abc_-123",
                                keyIdentifier: .jwk, key: key)
        let object = try #require(try JSONSerialization.jsonObject(with: Data(body)) as? [String: String])
        let protectedBytes = try #require(Base64URL.decode(object["protected"]!))
        let header = try #require(try JSONSerialization.jsonObject(with: Data(protectedBytes)) as? [String: Any])
        #expect(header["alg"] as? String == "ES256")
        #expect(header["nonce"] as? String == "abc_-123")
        #expect(header["url"] as? String == "https://127.0.0.1:14000/sign-me-up")
        #expect((header["jwk"] as? [String: String])?["kty"] == "EC")
        #expect(header["kid"] == nil)
        #expect(Base64URL.decode(object["payload"]!) == Array(#"{"termsOfServiceAgreed":true}"#.utf8))
        let signature = try #require(Base64URL.decode(object["signature"]!))
        #expect(JWS.verifyES256(signature, signingInput: Array("\(object["protected"]!).\(object["payload"]!)".utf8), key: key.publicKey))

        // POST-as-GET with kid: empty payload, no jwk.
        let get = try JWS.sign(payload: nil, url: "https://x/acct/1", nonce: "n", keyIdentifier: .kid("https://x/acct/\"1\""), key: key)
        let getObject = try #require(try JSONSerialization.jsonObject(with: Data(get)) as? [String: String])
        #expect(getObject["payload"] == "")
        let getHeader = try #require(try JSONSerialization.jsonObject(with: Data(Base64URL.decode(getObject["protected"]!)!)) as? [String: Any])
        #expect(getHeader["kid"] as? String == "https://x/acct/\"1\"")
        #expect(getHeader["jwk"] == nil)
    }

    @Test func keyAuthorization() {
        let key = P256.Signing.PrivateKey()
        #expect(JWS.keyAuthorization(token: "tok", accountKey: key.publicKey) == "tok." + JWK(key.publicKey).thumbprint)
    }

    @Test func base64URLRoundTrips() {
        for count in 0..<10 {
            let bytes = (0..<count).map { UInt8(($0 * 77 + 250) & 0xFF) }
            let encoded = Base64URL.encode(bytes)
            #expect(!encoded.contains("=") && !encoded.contains("+") && !encoded.contains("/"))
            #expect(Base64URL.decode(encoded) == bytes)
        }
    }
}
