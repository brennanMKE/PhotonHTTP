import ACME
import Auth
import Testing
@testable import OpenIDConnect

/// Makes ID tokens the way a provider would, with invented keys that exist only in memory.
struct FakeSigner {
    let key: any ACMESigningKey
    let id: String

    init(_ algorithm: ACMEKeyAlgorithm = .p256, id: String = "k1") throws {
        key = try ACMECrypto.platform.generateKey(algorithm)
        self.id = id
    }

    var jwk: String {
        switch key.jwk {
        case .ec(let crv, let x, let y): #"{"kty":"EC","crv":"\#(crv)","x":"\#(x)","y":"\#(y)","kid":"\#(id)"}"#
        case .rsa(let n, let e): #"{"kty":"RSA","n":"\#(n)","e":"\#(e)","kid":"\#(id)"}"#
        }
    }

    var keySetJSON: String { #"{"keys":[\#(jwk)]}"# }
    func keySet() throws -> ProviderKeySet { try ProviderKeySet(json: Array(keySetJSON.utf8)) }

    func token(_ claims: String, header: String? = nil) throws -> String {
        let algorithm = key.algorithm == .p256 ? "ES256" : "RS256"
        let header = header ?? #"{"alg":"\#(algorithm)","kid":"\#(id)"}"#
        let input = Self.base64(header) + "." + Self.base64(claims)
        return input + "." + Base64.encode(try key.jwsSignature(for: Array(input.utf8)), alphabet: .url, padded: false)
    }

    static func base64(_ text: String) -> String { Base64.encode(Array(text.utf8), alphabet: .url, padded: false) }
}

/// #0285: every check on an ID token, each with a token that fails only that one.
@Suite struct IDTokenTests {
    static let now: Int64 = 1_800_000_000
    static let validator = IDTokenValidator(issuer: "https://id.example", clientID: "app")

    /// Valid claims with `changes` made (`nil` removes a claim). Values are raw JSON.
    static func claims(_ changes: [String: String?] = [:]) -> String {
        var claims: [String: String?] = [
            "iss": #""https://id.example""#, "sub": #""user-1""#, "aud": #""app""#, "nonce": #""n1""#,
            "exp": "\(now + 300)", "iat": "\(now)",
        ]
        for (name, value) in changes { claims.updateValue(value, forKey: name) }
        return "{" + claims.compactMap { name, value in value.map { #""\#(name)":\#($0)"# } }.joined(separator: ",") + "}"
    }

    static func check(_ signer: FakeSigner, _ token: String, maximumAge: Int64? = nil) throws -> IDToken {
        try validator.validate(token, keys: signer.keySet(), nonce: "n1", maximumAge: maximumAge, now: now)
    }

    @Test(arguments: [ACMEKeyAlgorithm.p256, .rsa2048])
    func genuineTokenIsAccepted(algorithm: ACMEKeyAlgorithm) throws {
        let signer = try FakeSigner(algorithm)
        let token = try Self.check(signer, signer.token(Self.claims([
            "email": #""a@example.com""#, "email_verified": "true", "name": #""Zo\u00eb""#, "auth_time": "\(Self.now - 9)", "extra": "[1,{}]",
        ])))
        #expect(token.identity == Identity(issuer: "https://id.example", subject: "user-1"))
        #expect(token.expiresAt == Self.now + 300 && token.authenticatedAt == Self.now - 9)
        #expect(token.email == "a@example.com" && token.isEmailVerified && token.name == "Zoë")
        let plain = try Self.check(signer, signer.token(Self.claims()))
        #expect(plain.email == nil && !plain.isEmailVerified && plain.authenticatedAt == nil)
        #expect(try Self.check(signer, signer.token(Self.claims(["aud": #"["app","api"]"#, "azp": #""app""#]))).identity.subject == "user-1")
    }

    @Test(arguments: [
        (["iss": #""https://id.example/""#], .issuerMismatch), (["iss": nil], .malformed), (["iss": "1"], .malformed),
        (["aud": #""other""#], .audienceMismatch), (["aud": "[]"], .audienceMismatch), (["aud": nil], .malformed), (["aud": "[1]"], .malformed),
        (["aud": #"["app","other"]"#], .audienceMismatch), (["azp": #""other""#], .audienceMismatch),
        (["exp": "\(now - 60)"], .expired), (["exp": nil], .malformed), (["exp": #""1900000000""#], .malformed), (["exp": "1e12"], .malformed),
        (["iat": "\(now + 61)"], .notYetValid), (["iat": nil], .malformed), (["nbf": "\(now + 61)"], .notYetValid),
        (["nonce": #""n2""#], .nonceMismatch), (["nonce": nil], .nonceMismatch), (["nonce": #""""#], .nonceMismatch),
        (["sub": nil], .malformed), (["sub": #""""#], .malformed), (["sub": #""a\u0000b""#], .malformed),
        (["sub": "\"\(String(repeating: "x", count: 256))\""], .malformed),
    ] as [([String: String?], IDTokenError)])
    func wrongClaimsAreRefused(changes: [String: String?], error: IDTokenError) throws {
        let signer = try FakeSigner()
        #expect(throws: error) { try Self.check(signer, signer.token(Self.claims(changes))) }
    }

    @Test func freshSignInNeedsARecentTime() throws {
        let signer = try FakeSigner()
        func check(_ time: String?) throws -> IDToken {
            try Self.check(signer, signer.token(Self.claims(["auth_time": time])), maximumAge: 30)
        }
        #expect(try check("\(Self.now - 90)").authenticatedAt == Self.now - 90)   // 30 s and the leeway
        #expect(throws: IDTokenError.notFresh) { try check("\(Self.now - 91)") }
        #expect(throws: IDTokenError.notFresh) { try check("\(Self.now + 61)") }
        #expect(throws: IDTokenError.notFresh) { try check(nil) }
        #expect(throws: IDTokenError.malformed) { try check(#""now""#) }
    }

    @Test func forgedTokensAreRefused() throws {
        let signer = try FakeSigner(), stranger = try FakeSigner()
        let claims = Self.claims()
        #expect(throws: IDTokenError.badSignature) { try Self.check(signer, stranger.token(claims)) }
        #expect(throws: IDTokenError.unknownKey) { try Self.check(signer, FakeSigner(id: "k2").token(claims)) }
        #expect(throws: IDTokenError.unknownKey) { try Self.check(signer, FakeSigner(.rsa2048).token(claims)) }
        for header in [#"{"alg":"none"}"#, #"{"alg":"HS256","kid":"k1"}"#, #"{"alg":"es256","kid":"k1"}"#, #"{"alg":"ES256","kid":"k1","crit":["x"]}"#] {
            #expect(throws: IDTokenError.unsupportedAlgorithm) { try Self.check(signer, signer.token(claims, header: header)) }
        }
        for header in [#"{"kid":"k1"}"#, #"{"alg":"none","alg":"ES256","kid":"k1"}"#, #"{"alg":"ES256","kid":1}"#, "[]"] {
            #expect(throws: IDTokenError.malformed) { try Self.check(signer, signer.token(claims, header: header)) }
        }

        let token = try signer.token(claims), parts = token.split(separator: ".").map(String.init)
        let other = FakeSigner.base64(Self.claims(["sub": #""admin""#]))
        #expect(throws: IDTokenError.badSignature) { try Self.check(signer, "\(parts[0]).\(other).\(parts[2])") }
        #expect(throws: IDTokenError.badSignature) { try Self.check(signer, "\(parts[0]).\(parts[1]).") }
        for bad in ["", "a.b", "\(token).x", "\(parts[0]).\(parts[1])", token + "=", " " + token, String(repeating: "a", count: 16_385)] {
            #expect(throws: IDTokenError.malformed) { try Self.check(signer, bad) }
        }
        // A claim given twice, once under an escaped name.
        let twice = #"{"sub":"user-1",\#(claims.dropFirst())"#, escaped = #"{"\u0073ub":"user-1",\#(claims.dropFirst())"#
        #expect(throws: IDTokenError.malformed) { try Self.check(signer, signer.token(twice)) }
        #expect(throws: IDTokenError.malformed) { try Self.check(signer, signer.token(escaped)) }
    }
}
