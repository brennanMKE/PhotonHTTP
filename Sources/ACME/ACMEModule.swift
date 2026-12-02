import HTTPCore
import NetworkTransport

/// Built-in ACME (RFC 8555) support, M18 (docs/ROADMAP.md).
///
/// #0147 (spike) adds the keychain-free building blocks: ``DER``, ``PEM``, ``CSR``,
/// ``CertificateBuilder``, ``CertificateInfo``, ``PKCS12``, ``JWS``/``JWK``,
/// ``InMemoryIdentity`` and ``AnchoredTrustDelegate``. The client (#0149), HTTP-01 responder
/// (#0150) and certificate manager (#0151) build on them.
public enum ACMEModule {
    /// The module name.
    public static let name = "ACME"

    /// Direct dependencies; referencing them checks the target graph at compile time.
    public static let dependencies: [String] = [HTTPCoreModule.name, NetworkTransportModule.name]
}
