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

    /// The JSON object with only the required members in lexicographic order and no
    /// whitespace (RFC 7638 §3.2–3.3). Member values are base64url or fixed tokens, so they
    /// need no JSON escaping.
    public var canonicalJSON: String {
        switch self {
        case .ec(let crv, let x, let y): #"{"crv":"\#(crv)","kty":"EC","x":"\#(x)","y":"\#(y)"}"#
        case .rsa(let n, let e): #"{"e":"\#(e)","kty":"RSA","n":"\#(n)"}"#
        }
    }

    /// The RFC 7638 SHA-256 thumbprint, base64url-encoded. SHA-256 comes from the platform's
    /// crypto backend (#0164).
    public var thumbprint: String {
        Base64URL.encode(ACMECrypto.platform.sha256(Array(canonicalJSON.utf8)))
    }
}

/// JWS for ACME requests (RFC 8555 §6.2): flattened JSON serialization, ES256 with the
/// signature as raw `r || s` (RFC 7518 §3.4), not DER, or RS256.
public enum JWS {
    /// Who signs: the account key embedded as `jwk` (newAccount, revokeCert by key) or the
    /// account URL as `kid` (everything else).
    public enum KeyIdentifier: Sendable, Hashable {
        case jwk
        case kid(String)
    }

    /// The flattened JWS JSON body of an ACME POST, signed by `key` (`alg` is `ES256` or
    /// `RS256` by its algorithm). `payload` nil is POST-as-GET (empty payload string,
    /// RFC 8555 §6.3).
    public static func sign(
        payload: [UInt8]?,
        url: String,
        nonce: String?,
        keyIdentifier: KeyIdentifier,
        key: any ACMESigningKey
    ) throws -> [UInt8] {
        var header = #"{"alg":"\#(key.algorithm.jwsAlgorithm)","#
        switch keyIdentifier {
        case .jwk: header += #""jwk":\#(key.jwk.canonicalJSON),"#
        case .kid(let kid): header += #""kid":\#(jsonString(kid)),"#
        }
        if let nonce { header += #""nonce":\#(jsonString(nonce)),"# }
        header += #""url":\#(jsonString(url))}"#
        let protected = Base64URL.encode(Array(header.utf8))
        let payloadText = payload.map { Base64URL.encode($0) } ?? ""
        let signature = try key.jwsSignature(for: Array("\(protected).\(payloadText)".utf8))
        let body = #"{"protected":"\#(protected)","payload":"\#(payloadText)","signature":"\#(Base64URL.encode(signature))"}"#
        return Array(body.utf8)
    }

    /// The RFC 8555 §8.1 key authorization: `token "." thumbprint`.
    public static func keyAuthorization(token: String, accountKey: JWK) -> String {
        "\(token).\(accountKey.thumbprint)"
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
