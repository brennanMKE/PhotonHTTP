#if canImport(COpenSSL) && !canImport(Network)
public import HTTPCore
import COpenSSL
import Foundation
import Synchronization

// TLS identities on Linux over the system OpenSSL (M19 #0159). The same names as the
// Security.framework versions on Apple platforms (TLSIdentity.swift), so ConfigFile and the
// photon executable load, swap and compare identities the same way.

/// An `SSL_CTX` holding one certificate chain and its key, shared by every connection that
/// presents it. Freed when the last ``TLSIdentity`` and connection using it are gone (each
/// `SSL` holds its own reference).
final class OpenSSLContext: @unchecked Sendable {
    // @unchecked: an SSL_CTX is safe to share once configured; it is never changed afterwards.
    let pointer: OpaquePointer

    init(_ pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        SSL_CTX_free(pointer)
    }
}

/// A TLS server identity: a certificate, its private key and the intermediates sent after it.
///
/// Loads PKCS#12 (`identity` files on macOS) or PEM: a file with the certificate chain and the
/// key (certbot's `fullchain.pem` and `privkey.pem` concatenated), or the chain and the key in
/// separate files (``init(pemCertificatePath:keyPath:password:)``). Everything stays in memory.
public struct TLSIdentity: Sendable {
    /// The leaf certificate in DER form.
    public let certificateDER: [UInt8]
    /// The intermediates sent after the leaf, in DER form.
    public let intermediatesDER: [[UInt8]]
    let context: OpenSSLContext
    /// The key the ngtcp2 QUIC engines encrypt TLS session tickets with (#0223): random, made
    /// once per identity (at startup, and by each reload or renewal that loads a new one), and
    /// copied into every engine's TLS context, so a ticket resumes on any engine.
    let sessionTicketKey: [UInt8] = TLSIdentity.newSessionTicketKey()

    /// 80 random bytes (key name, HMAC key, AES key) from the system's secure generator.
    static func newSessionTicketKey() -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<80).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    /// PKCS#12 bytes, or PEM bytes holding the chain and the key (detected by the
    /// `-----BEGIN` marker).
    public init(pkcs12 bytes: [UInt8], password: String) throws(TLSIdentityError) {
        if Self.isPEM(bytes) {
            try self.init(pemCertificates: bytes, key: bytes, password: password)
            return
        }
        ERR_clear_error()
        let parsed: OpaquePointer? = bytes.withUnsafeBufferPointer { buffer in
            var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
            return d2i_PKCS12(nil, &cursor, buffer.count)
        }
        guard let pkcs12 = parsed else { throw .importFailed(Self.lastError("not a PKCS#12 or PEM file")) }
        defer { PKCS12_free(pkcs12) }
        var key: OpaquePointer?
        var leaf: OpaquePointer?
        var extra: OpaquePointer?
        guard PKCS12_parse(pkcs12, password, &key, &leaf, &extra) == 1 else {
            throw .importFailed(Self.lastError("wrong password or unreadable PKCS#12"))
        }
        defer {
            if let key { EVP_PKEY_free(key) }
            if let leaf { X509_free(leaf) }
            if let extra { photon_x509_stack_free(extra) }
        }
        guard let key, let leaf else { throw .noIdentity }
        var chain: [OpaquePointer] = []
        for index in 0..<photon_x509_stack_count(extra) {
            if let certificate = photon_x509_stack_value(extra, index) { chain.append(certificate) }
        }
        try self.init(leaf: leaf, key: key, chain: chain)
    }

    /// A PKCS#12 or PEM file (see ``init(pkcs12:password:)``).
    public init(pkcs12Path path: String, password: String) throws(TLSIdentityError) {
        guard let data = FileManager.default.contents(atPath: path) else { throw .fileUnreadable(path: path) }
        try self.init(pkcs12: [UInt8](data), password: password)
    }

    /// A PEM certificate chain (leaf first, as certbot's `fullchain.pem`) and a PEM private key
    /// (`privkey.pem`; `password` for an encrypted key, else ignored).
    public init(pemCertificatePath: String, keyPath: String, password: String = "") throws(TLSIdentityError) {
        guard let certificates = FileManager.default.contents(atPath: pemCertificatePath) else {
            throw .fileUnreadable(path: pemCertificatePath)
        }
        guard let key = FileManager.default.contents(atPath: keyPath) else { throw .fileUnreadable(path: keyPath) }
        try self.init(pemCertificates: [UInt8](certificates), key: [UInt8](key), password: password)
    }

    /// PEM bytes: every `CERTIFICATE` block of `pemCertificates` (leaf first) and the first
    /// private key in `key`.
    public init(pemCertificates: [UInt8], key keyPEM: [UInt8], password: String = "") throws(TLSIdentityError) {
        ERR_clear_error()
        var certificates: [OpaquePointer] = []
        defer { for certificate in certificates { X509_free(certificate) } }
        pemCertificates.withUnsafeBytes { raw in
            guard let bio = BIO_new_mem_buf(raw.baseAddress, Int32(raw.count)) else { return }
            defer { BIO_free(bio) }
            while let certificate = PEM_read_bio_X509(bio, nil, nil, nil) { certificates.append(certificate) }
        }
        ERR_clear_error()   // the loop ends with a "no start line" error
        guard let leaf = certificates.first else { throw .importFailed("no PEM certificate found") }
        let key: OpaquePointer? = keyPEM.withUnsafeBytes { raw in
            guard let bio = BIO_new_mem_buf(raw.baseAddress, Int32(raw.count)) else { return nil }
            defer { BIO_free(bio) }
            return password.withCString { passphrase in
                PEM_read_bio_PrivateKey(bio, nil, nil, UnsafeMutableRawPointer(mutating: passphrase))
            }
        }
        guard let key else { throw .importFailed(Self.lastError("no PEM private key found (or a wrong password)")) }
        defer { EVP_PKEY_free(key) }
        try self.init(leaf: leaf, key: key, chain: Array(certificates.dropFirst()))
    }

    /// A private key in DER (PKCS#8, or a traditional SEC1/PKCS#1 key) and the certificate
    /// chain in DER, leaf first: what the ACME certificate manager produces (#0164).
    public init(privateKeyDER: [UInt8], chainDER: [[UInt8]]) throws(TLSIdentityError) {
        ERR_clear_error()
        let key: OpaquePointer? = privateKeyDER.withUnsafeBufferPointer { buffer in
            var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
            return d2i_AutoPrivateKey(nil, &cursor, buffer.count)
        }
        guard let key else { throw .importFailed(Self.lastError("not a DER private key")) }
        defer { EVP_PKEY_free(key) }
        var certificates: [OpaquePointer] = []
        defer { for certificate in certificates { X509_free(certificate) } }
        for der in chainDER {
            let certificate: OpaquePointer? = der.withUnsafeBufferPointer { buffer in
                var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
                return d2i_X509(nil, &cursor, buffer.count)
            }
            guard let certificate else { throw .importFailed(Self.lastError("not a DER certificate")) }
            certificates.append(certificate)
        }
        guard let leaf = certificates.first else { throw .noIdentity }
        try self.init(leaf: leaf, key: key, chain: Array(certificates.dropFirst()))
    }

    /// Builds the `SSL_CTX`. `leaf`, `key` and `chain` stay owned by the caller.
    init(leaf: OpaquePointer, key: OpaquePointer, chain: [OpaquePointer]) throws(TLSIdentityError) {
        let leafDER = Self.der(leaf)
        let chainDER = chain.map(Self.der).filter { $0 != leafDER }
        guard let ctx = SSL_CTX_new(TLS_server_method()) else { throw .notUsableForTLS(Self.lastError("SSL_CTX_new failed")) }
        let context = OpenSSLContext(ctx)
        let stack = photon_x509_stack_new()
        defer { photon_x509_stack_free(stack) }
        for certificate in chain where Self.der(certificate) != leafDER {
            X509_up_ref(certificate)
            _ = photon_x509_stack_push(stack, certificate)
        }
        guard SSL_CTX_use_cert_and_key(ctx, leaf, key, stack, 1) == 1 else {
            throw .notUsableForTLS(Self.lastError("the certificate and key cannot be used together"))
        }
        guard SSL_CTX_check_private_key(ctx) == 1 else {
            throw .notUsableForTLS(Self.lastError("the private key does not belong to the certificate"))
        }
        _ = SSL_CTX_set_options(ctx, photon_options_server())
        _ = photon_ssl_ctx_set_mode(ctx, photon_mode_partial_write())
        photon_ssl_ctx_enable_alpn(ctx)
        // Client certificates go to the connection's verifier, if it has one (#0181). Runs only
        // on connections that ask for a certificate (SSL_set_verify in TLSSocketTransport).
        SSL_CTX_set_cert_verify_callback(ctx, { store, _ in verifyClientCertificate(store) }, nil)
        self.certificateDER = leafDER
        self.intermediatesDER = chainDER
        self.context = context
    }

    static func isPEM(_ bytes: [UInt8]) -> Bool {
        let marker = Array("-----BEGIN ".utf8)
        guard bytes.count >= marker.count else { return false }
        // Allow leading whitespace or comments before the first block.
        return bytes.prefix(4096).withUnsafeBufferPointer { buffer in
            guard buffer.count >= marker.count else { return false }
            for start in 0...(buffer.count - marker.count) where buffer[start] == marker[0] {
                if Array(buffer[start..<(start + marker.count)]) == marker { return true }
            }
            return false
        }
    }

    static func der(_ certificate: OpaquePointer) -> [UInt8] {
        let length = i2d_X509(certificate, nil)
        guard length > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: Int(length))
        bytes.withUnsafeMutableBufferPointer { buffer in
            var cursor: UnsafeMutablePointer<UInt8>? = buffer.baseAddress
            _ = i2d_X509(certificate, &cursor)
        }
        return bytes
    }

    /// The oldest error on OpenSSL's queue (cleared), or `fallback`.
    static func lastError(_ fallback: String) -> String {
        let code = ERR_get_error()
        ERR_clear_error()
        guard code != 0 else { return fallback }
        var buffer = [CChar](repeating: 0, count: 256)
        ERR_error_string_n(code, &buffer, buffer.count)
        return "\(fallback) (\(String(cString: buffer)))"
    }
}

/// The app's ``TLSConfiguration/ClientAuthentication/verify`` for one connection, found by
/// OpenSSL's certificate callback through the `SSL`'s ex_data (#0181). Owned by the
/// ``OpenSSLConnection`` whose `SSL` points to it, so it outlives every callback.
final class ClientCertificateVerifier: Sendable {
    let verify: @Sendable ([[UInt8]]) -> Bool

    init(_ verify: @escaping @Sendable ([[UInt8]]) -> Bool) {
        self.verify = verify
    }

    /// The `SSL` ex_data slot holding a connection's verifier.
    static let index: Int32 = photon_ssl_new_ex_index()
}

/// OpenSSL's certificate verification for every ``TLSIdentity`` context (#0181), replacing
/// `X509_verify_cert`: a connection with a ``ClientCertificateVerifier`` hands the peer's chain
/// (leaf first) to the app and does no CA, hostname or expiry check of its own. Without one,
/// OpenSSL's default verification runs.
func verifyClientCertificate(_ store: OpaquePointer?) -> Int32 {
    guard let store else { return 0 }
    guard let ssl = X509_STORE_CTX_get_ex_data(store, SSL_get_ex_data_X509_STORE_CTX_idx()),
          let slot = SSL_get_ex_data(OpaquePointer(ssl), ClientCertificateVerifier.index) else {
        return X509_verify_cert(store)
    }
    let verifier = Unmanaged<ClientCertificateVerifier>.fromOpaque(slot).takeUnretainedValue()
    var chain: [[UInt8]] = []
    if let leaf = X509_STORE_CTX_get0_cert(store) { chain.append(TLSIdentity.der(leaf)) }
    let sent = X509_STORE_CTX_get0_untrusted(store)   // the peer's chain as sent, leaf included
    for index in 0..<photon_x509_stack_count(sent) {
        guard let certificate = photon_x509_stack_value(sent, index) else { continue }
        let der = TLSIdentity.der(certificate)
        if der != chain.first { chain.append(der) }
    }
    if !chain.isEmpty, verifier.verify(chain) {
        X509_STORE_CTX_set_error(store, X509_V_OK)
        return 1
    }
    X509_STORE_CTX_set_error(store, X509_V_ERR_CERT_REJECTED)
    return 0
}

/// The certificates the peer presented in a finished handshake (DER, leaf first), or `nil` when
/// it presented none (#0181). On a server `SSL_get_peer_cert_chain` leaves out the leaf.
func peerCertificateChain(of ssl: OpaquePointer) -> [[UInt8]]? {
    guard let leaf = SSL_get0_peer_certificate(ssl) else { return nil }
    let leafDER = TLSIdentity.der(leaf)
    var chain = [leafDER]
    let rest = SSL_get_peer_cert_chain(ssl)
    for index in 0..<photon_x509_stack_count(rest) {
        guard let certificate = photon_x509_stack_value(rest, index) else { continue }
        let der = TLSIdentity.der(certificate)
        if der != leafDER { chain.append(der) }
    }
    return chain
}

/// The identity the TLS listeners present, replaceable while they run (#0140): each new
/// handshake takes the identity current at that moment; established connections keep theirs.
public final class TLSIdentityStore: Sendable {
    /// Read on every handshake without a lock; replaced only by a reload or a renewal (#0208).
    /// Every identity published stays alive with the store (see ``PublishedValue``).
    private let current: PublishedValue<TLSIdentity>

    public init(_ identity: TLSIdentity) {
        current = PublishedValue(identity)
    }

    /// The identity new handshakes use. Lock-free.
    public var identity: TLSIdentity {
        current.value
    }

    /// Makes `identity` the one new handshakes present. The replaced identity is kept until
    /// the store is freed, so handshakes never lock (#0208).
    public func replace(with identity: TLSIdentity) {
        current.replace(with: identity)
    }
}

/// Why a ``TLSIdentity`` could not be loaded.
public enum TLSIdentityError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The file could not be read.
    case fileUnreadable(path: String)
    /// OpenSSL could not read the file: the message says what it found.
    case importFailed(String)
    /// The PKCS#12 bundle held no certificate with its private key.
    case noIdentity
    /// OpenSSL could not use the certificate and key for TLS.
    case notUsableForTLS(String)

    public var description: String {
        switch self {
        case .fileUnreadable(let path):
            "the file \(path) cannot be read; check the path (relative paths resolve against the config file's directory) and its permissions"
        case .importFailed(let message):
            "\(message); use a PKCS#12 file, or PEM with the certificate chain and the private key (\"tls.key\")"
        case .noIdentity:
            "the file holds no certificate with its private key"
        case .notUsableForTLS(let message):
            message
        }
    }
}

/// Server-side TLS settings for a ``TLSSocketListener`` on Linux.
public struct TLSConfiguration: Sendable {
    /// Verifies client certificates (mutual TLS, #0181). Off unless set. The same API as on
    /// macOS.
    ///
    /// OpenSSL's own certificate checks are skipped entirely: no CA, hostname, expiry or
    /// key-usage checks, so a self-signed client certificate reaches ``verify``, which alone
    /// decides. Pin clients by hashing the leaf's public key.
    public struct ClientAuthentication: Sendable {
        /// Whether a client must present a certificate. `true`: a client without one fails the
        /// handshake. `false`: the server asks for a certificate, a client may send none (the
        /// connection then has no `peerCertificateChain` and ``verify`` does not run), and one
        /// it does send must pass ``verify``. (On macOS `false` does not ask at all.)
        public var required: Bool
        /// Decides whether to accept a client's certificate chain (DER, leaf first, as the client
        /// sent it). Called during the handshake, on the connection's task, while OpenSSL holds
        /// the connection: must not block. Returning `false` fails the handshake with a
        /// `bad_certificate` alert. The chain it accepts is the connection's
        /// `ConnectionInfo.peerCertificateChain`, which handlers read from
        /// `RequestContext.connection`.
        public var verify: @Sendable (_ chainDER: [[UInt8]]) -> Bool

        public init(required: Bool = true, verify: @escaping @Sendable (_ chainDER: [[UInt8]]) -> Bool) {
            self.required = required
            self.verify = verify
        }
    }

    /// Where each handshake takes its identity from.
    public var identityStore: TLSIdentityStore
    /// The identity new handshakes present.
    public var identity: TLSIdentity { identityStore.identity }
    /// Lowest version offered: TLS 1.2 (default) or 1.3.
    public var minimumVersion: TLSVersion
    /// Highest version offered; `nil` is the highest OpenSSL supports (TLS 1.3).
    public var maximumVersion: TLSVersion?
    /// ALPN tokens, in the server's preference order.
    public var alpn: [String]
    /// Client certificate checking; `nil` (the default) asks for no client certificate.
    public var clientAuthentication: ClientAuthentication?
    /// A connection that has not finished its handshake by then is closed.
    public var handshakeTimeout: Duration

    public init(
        identity: TLSIdentity,
        minimumVersion: TLSVersion = .v1_2,
        maximumVersion: TLSVersion? = nil,
        alpn: [String] = ["http/1.1"],
        clientAuthentication: ClientAuthentication? = nil,
        handshakeTimeout: Duration = .seconds(10)
    ) {
        self.init(identityStore: TLSIdentityStore(identity), minimumVersion: minimumVersion,
                  maximumVersion: maximumVersion, alpn: alpn, clientAuthentication: clientAuthentication,
                  handshakeTimeout: handshakeTimeout)
    }

    public init(
        identityStore: TLSIdentityStore,
        minimumVersion: TLSVersion = .v1_2,
        maximumVersion: TLSVersion? = nil,
        alpn: [String] = ["http/1.1"],
        clientAuthentication: ClientAuthentication? = nil,
        handshakeTimeout: Duration = .seconds(10)
    ) {
        precondition(handshakeTimeout > .zero, "handshakeTimeout must be positive")
        self.identityStore = identityStore
        self.minimumVersion = minimumVersion
        self.maximumVersion = maximumVersion
        self.alpn = alpn
        self.clientAuthentication = clientAuthentication
        self.handshakeTimeout = handshakeTimeout
    }

    /// Only TLS 1.2 and 1.3, minimum not above maximum.
    public func validate() throws(TLSConfigurationError) {
        let supported: Set<TLSVersion> = [.v1_2, .v1_3]
        guard supported.contains(minimumVersion) else { throw .unsupportedMinimumVersion(minimumVersion) }
        if let maximumVersion {
            guard supported.contains(maximumVersion) else { throw .unsupportedMaximumVersion(maximumVersion) }
            guard minimumVersion <= maximumVersion else {
                throw .emptyVersionRange(minimum: minimumVersion, maximum: maximumVersion)
            }
        }
    }
}

/// An invalid ``TLSConfiguration``.
public enum TLSConfigurationError: Error, Sendable, Hashable, CustomStringConvertible {
    case unsupportedMinimumVersion(TLSVersion)
    case unsupportedMaximumVersion(TLSVersion)
    case emptyVersionRange(minimum: TLSVersion, maximum: TLSVersion)

    public var description: String {
        switch self {
        case .unsupportedMinimumVersion(let version):
            "unsupported minimum TLS version \(version): use TLSv1.2 or TLSv1.3 (TLS 1.0 and 1.1 are not offered)"
        case .unsupportedMaximumVersion(let version):
            "unsupported maximum TLS version \(version): use TLSv1.2, TLSv1.3, or none for the highest"
        case .emptyVersionRange(let minimum, let maximum):
            "minimum TLS version \(minimum) is above the maximum \(maximum)"
        }
    }
}
#endif
