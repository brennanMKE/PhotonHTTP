public import Foundation

/// An RFC 7807 problem document as ACME uses it (RFC 8555 §6.7), with subproblems (§6.7.1).
public struct ACMEProblem: Sendable, Hashable, Codable, CustomStringConvertible {
    /// The ACME error types (RFC 8555 §6.7, Table 1).
    public enum Kind: Sendable, Hashable {
        case accountDoesNotExist, alreadyRevoked, badCSR, badNonce, badPublicKey, badRevocationReason
        case badSignatureAlgorithm, caa, compound, connection, dns, externalAccountRequired
        case incorrectResponse, invalidContact, malformed, orderNotReady, rateLimited, rejectedIdentifier
        case serverInternal, tls, unauthorized, unsupportedContact, unsupportedIdentifier, userActionRequired
        /// Any other type URI, including non-ACME ones (`about:blank`).
        case other(String)

        static let prefix = "urn:ietf:params:acme:error:"
        static let known: [String: Kind] = [
            "accountDoesNotExist": .accountDoesNotExist, "alreadyRevoked": .alreadyRevoked, "badCSR": .badCSR,
            "badNonce": .badNonce, "badPublicKey": .badPublicKey, "badRevocationReason": .badRevocationReason,
            "badSignatureAlgorithm": .badSignatureAlgorithm, "caa": .caa, "compound": .compound,
            "connection": .connection, "dns": .dns, "externalAccountRequired": .externalAccountRequired,
            "incorrectResponse": .incorrectResponse, "invalidContact": .invalidContact, "malformed": .malformed,
            "orderNotReady": .orderNotReady, "rateLimited": .rateLimited, "rejectedIdentifier": .rejectedIdentifier,
            "serverInternal": .serverInternal, "tls": .tls, "unauthorized": .unauthorized,
            "unsupportedContact": .unsupportedContact, "unsupportedIdentifier": .unsupportedIdentifier,
            "userActionRequired": .userActionRequired,
        ]

        public init(type: String) {
            if type.hasPrefix(Self.prefix), let kind = Self.known[String(type.dropFirst(Self.prefix.count))] {
                self = kind
            } else {
                self = .other(type)
            }
        }
    }

    /// A per-identifier problem inside a `compound` (or any) problem.
    public struct Subproblem: Sendable, Hashable, Codable {
        public var type: String
        public var detail: String?
        public var identifier: ACMEIdentifier?

        public init(type: String, detail: String? = nil, identifier: ACMEIdentifier? = nil) {
            self.type = type
            self.detail = detail
            self.identifier = identifier
        }

        public var kind: Kind { Kind(type: type) }
    }

    public var type: String
    public var detail: String?
    public var status: Int?
    public var instance: String?
    public var subproblems: [Subproblem]?
    /// From the response's `Retry-After` header (not part of the JSON). Set on `rateLimited`
    /// and on any problem whose response carried it.
    public var retryAfter: Duration?

    public init(type: String, detail: String? = nil, status: Int? = nil, instance: String? = nil,
                subproblems: [Subproblem]? = nil, retryAfter: Duration? = nil) {
        self.type = type
        self.detail = detail
        self.status = status
        self.instance = instance
        self.subproblems = subproblems
        self.retryAfter = retryAfter
    }

    public var kind: Kind { Kind(type: type) }

    enum CodingKeys: String, CodingKey {
        case type, detail, status, instance, subproblems
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decodeIfPresent(String.self, forKey: .type) ?? "about:blank"
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        status = try container.decodeIfPresent(Int.self, forKey: .status)
        instance = try container.decodeIfPresent(String.self, forKey: .instance)
        subproblems = try container.decodeIfPresent([Subproblem].self, forKey: .subproblems)
        retryAfter = nil
    }

    public var description: String {
        var text = type.hasPrefix(Kind.prefix) ? String(type.dropFirst(Kind.prefix.count)) : type
        if let detail { text += ": \(detail)" }
        for sub in subproblems ?? [] {
            text += "; \(sub.identifier.map { "\($0.value): " } ?? "")\(sub.type.hasPrefix(Kind.prefix) ? String(sub.type.dropFirst(Kind.prefix.count)) : sub.type)"
            if let detail = sub.detail { text += " (\(detail))" }
        }
        if let retryAfter { text += " (retry after \(retryAfter.components.seconds) s)" }
        return text
    }
}

/// Everything the ACME client can fail with.
public enum ACMEError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The CA answered with a problem document. `rateLimited` carries `retryAfter`.
    case problem(ACMEProblem)
    /// A body that is not the JSON (or PEM) the step expects.
    case malformedResponse(String)
    /// A required header (`Location`, `Replay-Nonce`) is missing.
    case missingHeader(String)
    /// A non-2xx status without a problem document.
    case unexpectedStatus(Int, url: String)
    /// The CA requires external account binding and none was configured.
    case externalAccountRequired
    /// The account exists but is not `valid` (deactivated or revoked).
    case accountNotValid(ACMEStatus)
    /// No challenge of the responder's type was offered for an identifier.
    case noSupportedChallenge(ACMEIdentifier, offered: [ACMEChallengeType])
    /// An authorization ended `invalid` (or expired, deactivated, revoked); `problem` is the
    /// challenge's error when the CA gave one.
    case authorizationFailed(ACMEIdentifier, status: ACMEStatus, problem: ACMEProblem?)
    /// The order became `invalid`.
    case orderInvalid(ACMEProblem?)
    /// Polling gave up after the configured number of attempts.
    case timedOut(String)
    /// The transport (URLSession, DNS, TLS) failed.
    case transport(String)
    /// The challenge responder failed to present a challenge.
    case challengeResponder(String)
    /// Signing a request failed.
    case signing(String)
    case cancelled

    /// The problem document, when there is one.
    public var problem: ACMEProblem? {
        switch self {
        case .problem(let p): p
        case .authorizationFailed(_, _, let p), .orderInvalid(let p): p
        default: nil
        }
    }

    /// The server's `Retry-After`, when the error carries one (always set for a `rateLimited`
    /// response that sent the header).
    public var retryAfter: Duration? { problem?.retryAfter }

    /// True for `urn:ietf:params:acme:error:rateLimited`.
    public var isRateLimited: Bool { problem?.kind == .rateLimited }

    public var description: String {
        switch self {
        case .problem(let p): "ACME error \(p)"
        case .malformedResponse(let what): "malformed ACME response: \(what)"
        case .missingHeader(let name): "ACME response has no \(name) header"
        case .unexpectedStatus(let status, let url): "unexpected HTTP \(status) from \(url)"
        case .externalAccountRequired: "the ACME server requires external account binding"
        case .accountNotValid(let status): "the ACME account is \(status)"
        case .noSupportedChallenge(let id, let offered):
            "no supported challenge for \(id.value) (offered: \(offered.map(\.rawValue).joined(separator: ", ")))"
        case .authorizationFailed(let id, let status, let p):
            "authorization for \(id.value) is \(status)\(p.map { ": \($0)" } ?? "")"
        case .orderInvalid(let p): "order is invalid\(p.map { ": \($0)" } ?? "")"
        case .timedOut(let what): "timed out waiting for \(what)"
        case .transport(let what): "ACME transport failed: \(what)"
        case .challengeResponder(let what): "challenge responder failed: \(what)"
        case .signing(let what): "signing failed: \(what)"
        case .cancelled: "cancelled"
        }
    }
}

/// `Retry-After` (RFC 9110 §10.2.3): delay-seconds or an HTTP-date.
public enum RetryAfter {
    /// The delay, never negative; nil when the value is neither form.
    public static func parse(_ value: String, now: Date) -> Duration? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let seconds = Int(trimmed) { return seconds >= 0 ? .seconds(seconds) : nil }
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) {
                return .seconds(max(0, Int(date.timeIntervalSince(now).rounded(.up))))
            }
        }
        return nil
    }
}
