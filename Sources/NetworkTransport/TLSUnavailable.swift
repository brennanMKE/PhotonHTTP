#if !canImport(Network) && !canImport(COpenSSL)
import Synchronization

// Linux (M19 phase 1, #0156): no TLS yet. These stand-ins keep the `photon` executable's TLS
// paths compiling; loading an identity fails with a message that says why. TLS over system
// OpenSSL replaces them in #0159.

/// A TLS identity. On this platform none can be loaded yet (#0159).
public struct TLSIdentity: Sendable {
    /// The leaf certificate, DER-encoded.
    public let certificateDER: [UInt8]

    public init(pkcs12 bytes: [UInt8], password: String) throws(TLSIdentityError) {
        throw .unavailable
    }

    public init(pkcs12Path path: String, password: String) throws(TLSIdentityError) {
        throw .unavailable
    }
}

/// The identity the secure listeners present, replaceable on reload.
public final class TLSIdentityStore: Sendable {
    private let current: Mutex<TLSIdentity>

    public init(_ identity: TLSIdentity) {
        current = Mutex(identity)
    }

    public var identity: TLSIdentity {
        current.withLock { $0 }
    }

    public func replace(with identity: TLSIdentity) {
        current.withLock { $0 = identity }
    }
}

/// Why a ``TLSIdentity`` could not be loaded.
public enum TLSIdentityError: Error, Sendable, Hashable, CustomStringConvertible {
    /// This platform has no TLS support yet.
    case unavailable

    public var description: String {
        "TLS is not available in the Linux build yet (M19 #0159); remove \"tls\" (and \"http3\") from the configuration"
    }
}
#endif
