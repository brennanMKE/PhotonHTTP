import HTTPCore
import NetworkTransport

/// Built-in ACME (RFC 8555) support, M18 (docs/ROADMAP.md).
///
/// #0147 (spike) adds the keychain-free building blocks: ``DER``, ``PEM``, ``CSR``,
/// ``CertificateBuilder``, ``CertificateInfo``, ``PKCS12``, ``JWS``/``JWK``,
/// ``InMemoryIdentity`` and ``AnchoredTrustDelegate``. #0149 adds the RFC 8555 client:
/// ``ACMEClient`` (async runner) over ``ACMEOrderFlow`` (value-type state machine), an
/// ``ACMETransport`` (``URLSessionACMETransport`` in production) and the
/// ``ACMEChallengeResponder`` protocol that the HTTP-01 responder (#0150) implements. #0151
/// adds ``ACMECertificateManager`` (state directory, RFC 9773 renewal, identity swap).
public enum ACMEModule {
    /// The module name.
    public static let name = "ACME"

    /// Direct dependencies; referencing them checks the target graph at compile time.
    public static let dependencies: [String] = [HTTPCoreModule.name, NetworkTransportModule.name]
}
