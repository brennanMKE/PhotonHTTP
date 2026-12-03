#if canImport(Security)
public import Foundation
import Security

// Security.framework trust evaluation, macOS only (#0164). FoundationNetworking on Linux does
// not deliver server-trust challenges; see "Porting to Linux" in docs/spikes/acme-spike.md.

/// A `URLSession` delegate that trusts server certificates issued by `anchors` only, inside
/// this process (#0147). For Pebble's test CA (#0148) and any private ACME CA: no trust
/// settings change, no keychain item, no system prompt (AGENTS.md).
///
/// With `anchors` empty the system's default evaluation runs, so the same session type serves
/// Let's Encrypt. Use it with ``ephemeralConfiguration()`` so nothing (cookies, cache,
/// credentials) is persisted.
public final class AnchoredTrustDelegate: NSObject, URLSessionDelegate, Sendable {
    /// DER certificates to trust as roots; empty uses the system's evaluation.
    public let anchors: [[UInt8]]

    public init(anchors: [[UInt8]]) {
        self.anchors = anchors
    }

    /// An ephemeral configuration with no credential storage, cookies or cache.
    public static func ephemeralConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            // Client certificates and HTTP auth are never answered.
            return (.cancelAuthenticationChallenge, nil)
        }
        guard !anchors.isEmpty else { return (.performDefaultHandling, nil) }
        let certificates = anchors.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
        guard certificates.count == anchors.count,
              SecTrustSetAnchorCertificates(trust, certificates as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        return (.useCredential, URLCredential(trust: trust))
    }
}
#endif
