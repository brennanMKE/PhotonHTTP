/// External account binding (RFC 8555 §7.3.4): a CA-issued key ID and HMAC key that tie a new
/// ACME account to an account at the CA (ZeroSSL, Google Trust Services, …).
public struct ACMEExternalAccountBinding: Sendable, Hashable {
    public var keyID: String
    public var macKey: [UInt8]

    public init(keyID: String, macKey: [UInt8]) {
        self.keyID = keyID
        self.macKey = macKey
    }

    /// The HMAC key as CAs hand it out: base64url. Nil when it does not decode.
    public init?(keyID: String, base64URLMacKey: String) {
        guard let key = Base64URL.decode(base64URLMacKey), !key.isEmpty else { return nil }
        self.init(keyID: keyID, macKey: key)
    }

    /// The `externalAccountBinding` member of a newAccount payload: a flattened JWS, HS256,
    /// over the account's public JWK, with `kid` = ``keyID`` and `url` = the newAccount URL.
    /// HMAC-SHA256 comes from the platform's crypto backend (#0164).
    public func jws(accountKey: JWK, url: String) -> String {
        let header = #"{"alg":"HS256","kid":\#(JWS.jsonString(keyID)),"url":\#(JWS.jsonString(url))}"#
        let protected = Base64URL.encode(Array(header.utf8))
        let payload = Base64URL.encode(Array(accountKey.canonicalJSON.utf8))
        let mac = ACMECrypto.platform.hmacSHA256(key: macKey, message: Array("\(protected).\(payload)".utf8))
        return #"{"protected":"\#(protected)","payload":"\#(payload)","signature":"\#(Base64URL.encode(mac))"}"#
    }
}
