import Auth
import HTTPCore

/// Secrets that sign this server's cookies. The first signs; all of them are accepted, so a new
/// one can be put in front and the old one dropped once its sessions have expired.
public struct CookieKeys: Sendable {
    /// Shortest secret accepted, bytes.
    public static let minimumLength = 32

    let secrets: [[UInt8]]

    /// `nil` when there is no secret or one is shorter than ``minimumLength``. Use random bytes,
    /// for example from `openssl rand -base64 32`, and the same ones after a restart: other
    /// secrets sign everyone out.
    public init?(_ secrets: [[UInt8]]) {
        guard !secrets.isEmpty, secrets.allSatisfy({ $0.count >= Self.minimumLength }) else { return nil }
        self.secrets = secrets
    }

    static func hmac(_ secret: [UInt8], _ message: String) -> [UInt8] {
        var output = [UInt8](repeating: 0, count: Digest.length)
        secret.withUnsafeBytes { secret in
            Array(message.utf8).withUnsafeBytes { message in
                output.withUnsafeMutableBytes { Digest.hmacSHA256(key: secret, data: message, into: $0) }
            }
        }
        return output
    }
}

/// What a signed value is for. It is part of what is signed, so a value made for one purpose is
/// refused for every other.
enum CookiePurpose: String {
    case session
    case signIn = "sign-in"
}

/// Text fields signed with HMAC-SHA256: `field.field.….mac`, each part base64url. The browser
/// can read the fields but not change them.
enum SignedValue {
    /// Browsers keep cookies of up to 4096 bytes, name and attributes included.
    static let maximumLength = 3800

    /// `nil` when the result would be too long for a cookie.
    static func seal(_ fields: [String], for purpose: CookiePurpose, keys: CookieKeys) -> String? {
        let text = fields.map { Base64.encode(Array($0.utf8), alphabet: .url, padded: false) }.joined(separator: ".")
        let mac = CookieKeys.hmac(keys.secrets[0], message(text, purpose))
        let value = text + "." + Base64.encode(mac, alphabet: .url, padded: false)
        return value.utf8.count <= maximumLength ? value : nil
    }

    /// The `count` fields of `value`, or `nil` unless one of our keys signed it for `purpose`.
    static func open(_ value: String, count: Int, for purpose: CookiePurpose, keys: CookieKeys) -> [String]? {
        guard value.utf8.count <= maximumLength, let dot = value.lastIndex(of: "."),
              let mac = Base64.decode(String(value[value.index(after: dot)...]), alphabet: .url) else { return nil }
        let text = String(value[..<dot])
        let signed = message(text, purpose)
        guard keys.secrets.contains(where: { ConstantTime.equals(CookieKeys.hmac($0, signed), mac) }) else { return nil }
        var fields: [String] = []
        for part in text.split(separator: ".", omittingEmptySubsequences: false) {
            guard let bytes = Base64.decode(String(part), alphabet: .url),
                  let field = String(validating: bytes, as: UTF8.self) else { return nil }
            fields.append(field)
        }
        return fields.count == count ? fields : nil
    }

    /// A purpose never contains a colon, so purpose and text can't run into each other.
    private static func message(_ text: String, _ purpose: CookiePurpose) -> String { "photon-oidc-1:\(purpose.rawValue):\(text)" }
}

/// Cookies with the `__Host-` prefix: browsers accept them only over HTTPS, for this host alone,
/// so neither a subdomain nor a plain HTTP response can plant one.
enum HostCookie {
    /// The value of the cookie `name`. `nil` when it is absent or there are several, since then
    /// it isn't known which one this server set.
    static func value(_ name: String, in headers: HTTPFieldsView) -> String? {
        guard headers.contains(.cookie) else { return nil }
        var found: String?
        for index in 0..<headers.count where headers[index].name == .cookie {
            for pair in headers.valueString(at: index).split(separator: ";") {
                let pair = pair.drop { $0 == " " || $0 == "\t" }
                guard let equals = pair.firstIndex(of: "="), pair[..<equals] == name else { continue }
                guard found == nil else { return nil }
                found = String(pair[pair.index(after: equals)...])
            }
        }
        return found
    }

    /// A `Set-Cookie` value. `Lax`: sent when someone follows a link here (the provider's answer
    /// arrives that way), not with another site's forms or scripts.
    static func set(_ name: String, _ value: String, maxAge: Int64) -> String {
        "\(name)=\(value); Path=/; Max-Age=\(maxAge); Secure; HttpOnly; SameSite=Lax"
    }

    static func clear(_ name: String) -> String { set(name, "", maxAge: 0) }
}
