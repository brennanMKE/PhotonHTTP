import Foundation

/// Where an ACME CA's directory lives (RFC 8555 §7.1.1): a Let's Encrypt preset or any URL.
public struct ACMEDirectoryURL: Sendable, Hashable, CustomStringConvertible {
    public var url: String

    public init(_ url: String) {
        self.url = url
    }

    /// Let's Encrypt production. Rate limits are strict: test against ``letsEncryptStaging``.
    public static let letsEncrypt = ACMEDirectoryURL("https://acme-v02.api.letsencrypt.org/directory")
    /// Let's Encrypt staging: untrusted certificates, generous rate limits.
    public static let letsEncryptStaging = ACMEDirectoryURL("https://acme-staging-v02.api.letsencrypt.org/directory")

    public var description: String { url }
}

/// The directory object (RFC 8555 §7.1.1).
public struct ACMEDirectory: Sendable, Hashable, Codable {
    public struct Meta: Sendable, Hashable, Codable {
        public var termsOfService: String?
        public var website: String?
        public var caaIdentities: [String]?
        public var externalAccountRequired: Bool?
        /// ACME profiles offered by the CA (draft-aaron-acme-profiles), name → description.
        public var profiles: [String: String]?

        public init(termsOfService: String? = nil, website: String? = nil, caaIdentities: [String]? = nil,
                    externalAccountRequired: Bool? = nil, profiles: [String: String]? = nil) {
            self.termsOfService = termsOfService
            self.website = website
            self.caaIdentities = caaIdentities
            self.externalAccountRequired = externalAccountRequired
            self.profiles = profiles
        }
    }

    public var newNonce: String
    public var newAccount: String
    public var newOrder: String
    public var revokeCert: String?
    public var keyChange: String?
    public var newAuthz: String?
    /// ACME Renewal Information (RFC 9773), when offered.
    public var renewalInfo: String?
    public var meta: Meta?

    public init(newNonce: String, newAccount: String, newOrder: String, revokeCert: String? = nil,
                keyChange: String? = nil, newAuthz: String? = nil, renewalInfo: String? = nil, meta: Meta? = nil) {
        self.newNonce = newNonce
        self.newAccount = newAccount
        self.newOrder = newOrder
        self.revokeCert = revokeCert
        self.keyChange = keyChange
        self.newAuthz = newAuthz
        self.renewalInfo = renewalInfo
        self.meta = meta
    }
}

/// Status of an account, order, authorization or challenge (RFC 8555 §7.1.6).
public enum ACMEStatus: Sendable, Hashable, Codable, CustomStringConvertible {
    case pending, ready, processing, valid, invalid, deactivated, expired, revoked
    case other(String)

    public init(_ raw: String) {
        switch raw {
        case "pending": self = .pending
        case "ready": self = .ready
        case "processing": self = .processing
        case "valid": self = .valid
        case "invalid": self = .invalid
        case "deactivated": self = .deactivated
        case "expired": self = .expired
        case "revoked": self = .revoked
        default: self = .other(raw)
        }
    }

    public var description: String {
        switch self {
        case .pending: "pending"
        case .ready: "ready"
        case .processing: "processing"
        case .valid: "valid"
        case .invalid: "invalid"
        case .deactivated: "deactivated"
        case .expired: "expired"
        case .revoked: "revoked"
        case .other(let raw): raw
        }
    }

    public init(from decoder: any Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// An identifier in an order or authorization (RFC 8555 §9.7.7, RFC 8738 for `ip`).
public struct ACMEIdentifier: Sendable, Hashable, Codable, CustomStringConvertible {
    public var type: String
    public var value: String

    public init(type: String, value: String) {
        self.type = type
        self.value = value
    }

    /// `ip` for an IPv4/IPv6 literal, else `dns`.
    public init(_ name: String) {
        switch SubjectAlternativeName(name) {
        case .ip: self.init(type: "ip", value: name)
        case .dns: self.init(type: "dns", value: name)
        }
    }

    public static func dns(_ name: String) -> ACMEIdentifier { ACMEIdentifier(type: "dns", value: name) }

    public var description: String { "\(type):\(value)" }
}

/// A challenge type name (RFC 8555 §8, RFC 8737).
public struct ACMEChallengeType: Sendable, Hashable, Codable, CustomStringConvertible, ExpressibleByStringLiteral {
    public var rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(stringLiteral value: String) {
        self.rawValue = value
    }

    public static let http01: ACMEChallengeType = "http-01"
    public static let dns01: ACMEChallengeType = "dns-01"
    public static let tlsALPN01: ACMEChallengeType = "tls-alpn-01"

    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// An account object (RFC 8555 §7.1.2) and its URL (the `kid` of later requests).
public struct ACMEAccount: Sendable, Hashable {
    public var url: String
    public var status: ACMEStatus
    public var contact: [String]
    public var termsOfServiceAgreed: Bool?
    public var orders: String?

    public init(url: String, status: ACMEStatus, contact: [String] = [], termsOfServiceAgreed: Bool? = nil, orders: String? = nil) {
        self.url = url
        self.status = status
        self.contact = contact
        self.termsOfServiceAgreed = termsOfServiceAgreed
        self.orders = orders
    }
}

/// An order object (RFC 8555 §7.1.3).
public struct ACMEOrder: Sendable, Hashable, Codable {
    public var status: ACMEStatus
    public var expires: String?
    public var identifiers: [ACMEIdentifier]
    public var authorizations: [String]
    public var finalize: String
    public var certificate: String?
    public var error: ACMEProblem?
    public var profile: String?

    public init(status: ACMEStatus, expires: String? = nil, identifiers: [ACMEIdentifier], authorizations: [String],
                finalize: String, certificate: String? = nil, error: ACMEProblem? = nil, profile: String? = nil) {
        self.status = status
        self.expires = expires
        self.identifiers = identifiers
        self.authorizations = authorizations
        self.finalize = finalize
        self.certificate = certificate
        self.error = error
        self.profile = profile
    }
}

/// A challenge object (RFC 8555 §7.1.5).
public struct ACMEChallenge: Sendable, Hashable, Codable {
    public var type: ACMEChallengeType
    public var url: String
    public var status: ACMEStatus
    public var token: String?
    public var validated: String?
    public var error: ACMEProblem?

    public init(type: ACMEChallengeType, url: String, status: ACMEStatus, token: String? = nil,
                validated: String? = nil, error: ACMEProblem? = nil) {
        self.type = type
        self.url = url
        self.status = status
        self.token = token
        self.validated = validated
        self.error = error
    }
}

/// An authorization object (RFC 8555 §7.1.4).
public struct ACMEAuthorization: Sendable, Hashable, Codable {
    public var identifier: ACMEIdentifier
    public var status: ACMEStatus
    public var expires: String?
    public var challenges: [ACMEChallenge]
    public var wildcard: Bool?

    public init(identifier: ACMEIdentifier, status: ACMEStatus, expires: String? = nil,
                challenges: [ACMEChallenge], wildcard: Bool? = nil) {
        self.identifier = identifier
        self.status = status
        self.expires = expires
        self.challenges = challenges
        self.wildcard = wildcard
    }
}

/// A challenge the client is about to answer, as handed to an ``ACMEChallengeResponder``.
public struct ACMEPendingChallenge: Sendable, Hashable {
    public var identifier: ACMEIdentifier
    public var type: ACMEChallengeType
    public var token: String
    /// `token "." base64url(JWK thumbprint)` (RFC 8555 §8.1). HTTP-01 serves it verbatim.
    public var keyAuthorization: String
    /// The challenge URL the client POSTs `{}` to.
    public var url: String
    /// The authorization URL the client polls.
    public var authorizationURL: String

    public init(identifier: ACMEIdentifier, type: ACMEChallengeType, token: String, keyAuthorization: String,
                url: String, authorizationURL: String) {
        self.identifier = identifier
        self.type = type
        self.token = token
        self.keyAuthorization = keyAuthorization
        self.url = url
        self.authorizationURL = authorizationURL
    }

    /// The HTTP-01 resource path (RFC 8555 §8.3).
    public var http01Path: String { "/.well-known/acme-challenge/\(token)" }
}

/// What a successful order yields: the PEM chain as downloaded and its DER certificates.
public struct ACMECertificateChain: Sendable, Hashable {
    /// `application/pem-certificate-chain` exactly as the CA sent it, leaf first.
    public var pem: String
    /// DER certificates, leaf first.
    public var certificates: [[UInt8]]
    /// The order URL, the certificate URL and the account URL that issued it.
    public var orderURL: String
    public var certificateURL: String
    public var accountURL: String

    public init(pem: String, certificates: [[UInt8]], orderURL: String, certificateURL: String, accountURL: String) {
        self.pem = pem
        self.certificates = certificates
        self.orderURL = orderURL
        self.certificateURL = certificateURL
        self.accountURL = accountURL
    }

    /// The leaf certificate's DER.
    public var leaf: [UInt8] { certificates[0] }
}
