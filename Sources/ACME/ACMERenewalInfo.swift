public import Foundation

/// ACME Renewal Information (RFC 9773): the window in which the CA suggests renewing a
/// certificate (#0151).
public struct ACMERenewalInfo: Sendable, Hashable {
    /// The suggested renewal window. A client renews at a random point inside it.
    public var start: Date
    public var end: Date
    /// A page explaining the window, when the CA moved it (for example for a revocation).
    public var explanationURL: String?
    /// The response's `Retry-After`: when to ask again.
    public var retryAfter: Duration?

    public init(start: Date, end: Date, explanationURL: String? = nil, retryAfter: Duration? = nil) {
        self.start = start
        self.end = end
        self.explanationURL = explanationURL
        self.retryAfter = retryAfter
    }

    /// The RFC 9773 §4.1 certificate ID of a DER certificate: `base64url(AKI keyIdentifier)`
    /// `.` `base64url(serial)`, the serial being the INTEGER's content octets (a leading zero
    /// included). Nil when the certificate has no authorityKeyIdentifier.
    public static func certificateID(of certificate: [UInt8]) -> String? {
        guard let info = try? CertificateInfo(der: certificate) else { return nil }
        return certificateID(of: info)
    }

    public static func certificateID(of info: CertificateInfo) -> String? {
        guard let keyIdentifier = info.authorityKeyIdentifier, !keyIdentifier.isEmpty, !info.serial.isEmpty else { return nil }
        return Base64URL.encode(keyIdentifier) + "." + Base64URL.encode(info.serial)
    }

    struct Body: Decodable {
        struct Window: Decodable {
            var start: String
            var end: String
        }

        var suggestedWindow: Window
        var explanationURL: String?
    }

    /// Parses a renewalInfo response body (RFC 3339 times, with or without fractions).
    static func parse(_ body: [UInt8], retryAfter: Duration?) -> ACMERenewalInfo? {
        guard let decoded = try? JSONDecoder().decode(Body.self, from: Data(body)),
              let start = parseTime(decoded.suggestedWindow.start), let end = parseTime(decoded.suggestedWindow.end),
              start <= end else { return nil }
        return ACMERenewalInfo(start: start, end: end, explanationURL: decoded.explanationURL, retryAfter: retryAfter)
    }

    static func parseTime(_ text: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: text) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text)
    }
}

extension ACMEClient {
    /// The CA's renewal window for `certificate` (DER leaf), or nil when the directory offers
    /// no `renewalInfo` or the certificate has no authorityKeyIdentifier (RFC 9773 §4.2). An
    /// unauthenticated GET; not signed, no nonce.
    public func renewalInfo(for certificate: [UInt8]) async throws -> ACMERenewalInfo? {
        guard let base = try await directory().renewalInfo,
              let id = ACMERenewalInfo.certificateID(of: certificate) else { return nil }
        let url = base.hasSuffix("/") ? base + id : base + "/" + id
        let response: ACMEHTTPResponse
        do {
            response = try await transport.send(ACMEHTTPRequest(method: .get, url: url, headers: ["User-Agent": options.userAgent]))
        } catch {
            throw Self.mapTransport(error)
        }
        guard response.status == 200 else {
            if var problem = ACMEOrderFlow.problem(in: response) {
                problem.retryAfter = problem.retryAfter ?? response.retryAfter
                throw ACMEError.problem(problem)
            }
            throw ACMEError.unexpectedStatus(response.status, url: url)
        }
        guard let info = ACMERenewalInfo.parse(response.body, retryAfter: response.retryAfter) else {
            throw ACMEError.malformedResponse("renewalInfo is not a suggestedWindow object")
        }
        return info
    }
}
