public import CryptoKit
import Foundation

/// base64url without padding (RFC 7515 §2).
public enum Base64URL {
    public static func encode(_ bytes: some Sequence<UInt8>) -> String {
        Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode(_ text: String) -> [UInt8]? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        return Data(base64Encoded: base64).map { [UInt8]($0) }
    }
}

/// A public JSON Web Key (RFC 7517), enough for ACME account keys and the RFC 7638 thumbprint.
public enum JWK: Sendable, Hashable {
    /// An EC key; coordinates base64url-encoded.
    case ec(crv: String, x: String, y: String)
    /// An RSA key; modulus and exponent base64url-encoded.
    case rsa(n: String, e: String)

    public init(_ key: P256.Signing.PublicKey) {
        let point = [UInt8](key.x963Representation)   // 0x04 || X || Y
        self = .ec(crv: "P-256", x: Base64URL.encode(point[1...32]), y: Base64URL.encode(point[33...64]))
    }

    /// The JSON object with only the required members in lexicographic order and no
    /// whitespace (RFC 7638 §3.2–3.3). Member values are base64url or fixed tokens, so they
    /// need no JSON escaping.
    public var canonicalJSON: String {
        switch self {
        case .ec(let crv, let x, let y): #"{"crv":"\#(crv)","kty":"EC","x":"\#(x)","y":"\#(y)"}"#
        case .rsa(let n, let e): #"{"e":"\#(e)","kty":"RSA","n":"\#(n)"}"#
        }
    }

    /// The RFC 7638 SHA-256 thumbprint, base64url-encoded.
    public var thumbprint: String {
        Base64URL.encode(SHA256.hash(data: Array(canonicalJSON.utf8)))
    }
}

/// JWS for ACME requests (RFC 8555 §6.2): flattened JSON serialization, ES256 with the
/// signature as raw `r || s` (RFC 7518 §3.4), not DER.
public enum JWS {
    /// Who signs: the account key embedded as `jwk` (newAccount, revokeCert by key) or the
    /// account URL as `kid` (everything else).
    public enum KeyIdentifier: Sendable, Hashable {
        case jwk
        case kid(String)
    }

    /// The flattened JWS JSON body of an ACME POST. `payload` nil is POST-as-GET (empty
    /// payload string, RFC 8555 §6.3).
    public static func sign(
        payload: [UInt8]?,
        url: String,
        nonce: String?,
        keyIdentifier: KeyIdentifier,
        key: P256.Signing.PrivateKey
    ) throws -> [UInt8] {
        var header = #"{"alg":"ES256","#
        switch keyIdentifier {
        case .jwk: header += #""jwk":\#(JWK(key.publicKey).canonicalJSON),"#
        case .kid(let kid): header += #""kid":\#(jsonString(kid)),"#
        }
        if let nonce { header += #""nonce":\#(jsonString(nonce)),"# }
        header += #""url":\#(jsonString(url))}"#
        let protected = Base64URL.encode(Array(header.utf8))
        let payloadText = payload.map { Base64URL.encode($0) } ?? ""
        let signature = try signES256(Array("\(protected).\(payloadText)".utf8), key: key)
        let body = #"{"protected":"\#(protected)","payload":"\#(payloadText)","signature":"\#(Base64URL.encode(signature))"}"#
        return Array(body.utf8)
    }

    /// An ES256 signature over `signingInput` as 64 raw bytes `r || s`.
    public static func signES256(_ signingInput: [UInt8], key: P256.Signing.PrivateKey) throws -> [UInt8] {
        [UInt8](try key.signature(for: signingInput).rawRepresentation)
    }

    /// Verifies a raw `r || s` ES256 signature.
    public static func verifyES256(_ signature: [UInt8], signingInput: [UInt8], key: P256.Signing.PublicKey) -> Bool {
        guard let parsed = try? P256.Signing.ECDSASignature(rawRepresentation: signature) else { return false }
        return key.isValidSignature(parsed, for: signingInput)
    }

    /// The RFC 8555 §8.1 key authorization: `token "." thumbprint`.
    public static func keyAuthorization(token: String, accountKey: P256.Signing.PublicKey) -> String {
        "\(token).\(JWK(accountKey).thumbprint)"
    }

    /// A JSON string literal with the escapes RFC 8259 requires.
    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}
