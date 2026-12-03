#if canImport(ACME) // M18 ACME client: Apple platforms only until M19 #0159
public import ACME
#endif
public import Foundation

extension ServerStatus {
    /// The ACME certificate's state (#0152): ``ACMECertificateStatus`` as the status file
    /// stores it, for `photon status` and `photon cert status`.
    public struct Certificate: Codable, Sendable, Equatable {
        public var names: [String]
        public var directory: String
        public var profile: String?
        public var stateDirectory: String
        public var isPlaceholder: Bool
        public var certificateNames: [String]
        public var issuer: String?
        public var serial: String?
        public var notBefore: Date?
        public var notAfter: Date?
        public var nextRenewal: Date?
        public var renewalBasis: String?
        public var renewalWindowStart: Date?
        public var renewalWindowEnd: Date?
        public var lastSuccess: Date?
        public var lastError: String?
        public var lastErrorAt: Date?
        public var consecutiveFailures: Int

        #if canImport(ACME)
        public init(_ status: ACMECertificateStatus) {
            names = status.names
            directory = status.directory
            profile = status.profile
            stateDirectory = status.stateDirectory
            isPlaceholder = status.isPlaceholder
            certificateNames = status.certificateNames
            issuer = status.issuer
            serial = status.serial
            notBefore = status.notBefore
            notAfter = status.notAfter
            nextRenewal = status.nextRenewal
            renewalBasis = status.renewalBasis
            renewalWindowStart = status.renewalWindowStart
            renewalWindowEnd = status.renewalWindowEnd
            lastSuccess = status.lastSuccess
            lastError = status.lastError
            lastErrorAt = status.lastErrorAt
            consecutiveFailures = status.consecutiveFailures
        }
        #endif

        /// `photon cert status`: one `label: value` line each.
        public var lines: [String] {
            func format(_ date: Date) -> String { Self.format(date) }
            var lines = ["names: \(names.joined(separator: ", "))"]
            if isPlaceholder {
                lines.append("certificate: none yet; HTTPS serves a self-signed placeholder")
            } else {
                lines.append("certificate: \(certificateNames.joined(separator: ", "))")
                lines.append("issuer: \(issuer ?? "?")")
                lines.append("serial: \(serial ?? "?")")
                if let notBefore { lines.append("valid from: \(format(notBefore))") }
                if let notAfter { lines.append("expires: \(format(notAfter))") }
            }
            if let nextRenewal {
                lines.append("next renewal: \(format(nextRenewal))\(renewalBasis.map { " (\($0))" } ?? "")")
            }
            if let renewalWindowStart, let renewalWindowEnd {
                lines.append("renewal window (from the CA): \(format(renewalWindowStart)) to \(format(renewalWindowEnd))")
            }
            lines.append("last success: \(lastSuccess.map(format) ?? "never")")
            if let lastError {
                let attempts = consecutiveFailures == 1 ? "1 failed attempt" : "\(consecutiveFailures) failed attempts"
                lines.append("last error: \(lastErrorAt.map(format) ?? "?") \(lastError) (\(attempts))")
            } else {
                lines.append("last error: none")
            }
            lines.append("directory: \(directory)\(profile.map { " (profile \($0))" } ?? "")")
            lines.append("state directory: \(stateDirectory)")
            return lines
        }

        /// One line for `photon status`.
        /// `2027-03-02T12:00:00Z` (as `ACMECertificateManager.format`; here so the status file
        /// also reads on platforms without the ACME target).
        static func format(_ date: Date) -> String {
            if date == .distantFuture { return "never" }
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            return formatter.string(from: date)
        }

        public var summary: String {
            if isPlaceholder {
                return "\(names.joined(separator: ",")): no certificate yet (self-signed placeholder)"
                    + (lastError.map { "; last error: \($0)" } ?? "")
            }
            var text = "\(certificateNames.joined(separator: ",")) from \(issuer ?? "?")"
            if let notAfter { text += ", expires \(Self.format(notAfter))" }
            if let nextRenewal { text += ", next renewal \(Self.format(nextRenewal))" }
            if let lastError { text += "; last error: \(lastError)" }
            return text
        }
    }

    /// The outcome of a `photon cert renew` request (#0152).
    public struct CertificateRequest: Codable, Sendable, Equatable {
        public enum Result: String, Codable, Sendable {
            /// A new certificate is served.
            case renewed
            /// Without `--force`, and no renewal was due.
            case notDue
            case failed
        }

        public var time: Date
        public var force: Bool
        public var result: Result
        public var message: String

        public init(time: Date, force: Bool, result: Result, message: String) {
            self.time = time
            self.force = force
            self.result = result
            self.message = message
        }
    }
}
