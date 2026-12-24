package import HTTPCore

/// Keeps shared caches from storing what needed credentials (#0269).
///
/// RFC 9111 §3.5: a shared cache may store the response to a request with `Authorization` only
/// when `Cache-Control` says so (`public`, `s-maxage`, `must-revalidate`), which `StaticFiles`
/// does by default with `public, max-age=…`. The files behind a login don't know about it, so
/// the login takes that permission back.
package enum CredentialedResponse {
    /// `response` with `Cache-Control` made `private`: `public` and `s-maxage` are dropped and
    /// the rest is kept. Unchanged without the field (a shared cache then stores nothing) or
    /// when it already says `private` or `no-store`.
    package static func privatelyCached(_ response: HTTPResponse) -> HTTPResponse {
        guard response.headers.contains(.cacheControl) else { return response }
        var kept = ["private"]
        for i in 0..<response.headers.count where response.headers[i].name == .cacheControl {
            for part in response.headers.valueString(at: i).split(separator: ",") {
                let directive = String(part.drop { $0 == " " || $0 == "\t" })
                let name = directive.prefix { $0 != "=" && $0 != " " && $0 != "\t" }.lowercased()
                switch name {
                case "no-store": return response
                case "private" where !directive.contains("="): return response
                case "public", "s-maxage", "": continue
                default: kept.append(directive)
                }
            }
        }
        var response = response
        response.headers.removeAll(.cacheControl)
        response.headers.append(.cacheControl, string: kept.joined(separator: ", "))
        return response
    }
}
