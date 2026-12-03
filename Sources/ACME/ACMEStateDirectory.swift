public import Foundation
import HTTPCore

/// What the certificate manager remembers between runs besides keys and the chain (#0151):
/// `metadata.json` in the state directory.
public struct ACMEStoredMetadata: Sendable, Hashable, Codable {
    public var version: Int = 1
    /// The directory URL the account and certificate came from.
    public var directory: String
    public var accountURL: String?
    /// The names the stored certificate was ordered for.
    public var names: [String]
    public var profile: String?
    public var certificateURL: String?
    /// When the stored certificate was issued (downloaded).
    public var issuedAt: Date?
    /// The last successful issuance or renewal.
    public var lastSuccess: Date?

    public init(directory: String, accountURL: String? = nil, names: [String] = [], profile: String? = nil,
                certificateURL: String? = nil, issuedAt: Date? = nil, lastSuccess: Date? = nil) {
        self.directory = directory
        self.accountURL = accountURL
        self.names = names
        self.profile = profile
        self.certificateURL = certificateURL
        self.issuedAt = issuedAt
        self.lastSuccess = lastSuccess
    }
}

/// The certificate manager's state directory (#0151). Never the keychain: the account key,
/// the certificate key (PKCS#8 PEM), the PEM chain and `metadata.json`, each written
/// atomically (a `0600` temporary file in the same folder, `fsync`, `rename`). The folder is
/// `0700`. The PKCS#12 bundle a TLS identity is made from exists only in memory.
public struct ACMEStateDirectory: Sendable {
    public static let accountKeyFile = "account-key.pem"
    public static let certificateKeyFile = "certificate-key.pem"
    public static let certificateFile = "certificate.pem"
    public static let metadataFile = "metadata.json"

    public let path: String

    public init(path: String) {
        self.path = path
    }

    public func url(_ file: String) -> URL {
        URL(fileURLWithPath: path).appendingPathComponent(file)
    }

    /// Creates the folder (and its parents) if needed and makes it `0700`.
    public func prepare() throws(ACMEStateError) {
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw ACMEStateError(path: path, reason: "cannot create the folder: \(error.localizedDescription)")
        }
        guard chmod(path, 0o700) == 0 else { throw ACMEStateError(path: path, reason: "chmod 0700: \(Self.errnoText())") }
    }

    /// The file's bytes, or nil when it does not exist.
    public func read(_ file: String) throws(ACMEStateError) -> [UInt8]? {
        let url = url(file)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = FileManager.default.contents(atPath: url.path) else {
            throw ACMEStateError(path: url.path, reason: "cannot be read")
        }
        return [UInt8](data)
    }

    /// Replaces `file` atomically with `bytes`, mode `0600`.
    public func write(_ file: String, _ bytes: [UInt8]) throws(ACMEStateError) {
        let target = url(file).path
        let temporary = url(".\(file).\(UInt32.random(in: 0 ... .max)).tmp").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ACMEStateError(path: temporary, reason: "cannot create: \(Self.errnoText())") }
        var failure: String?
        if fchmod(fd, 0o600) != 0 { failure = "fchmod: \(Self.errnoText())" }
        var offset = 0
        while failure == nil, offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Libc.write(fd, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR { continue }
                failure = "write: \(Self.errnoText())"
            } else {
                offset += written
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = "fsync: \(Self.errnoText())" }
        close(fd)
        if failure == nil, rename(temporary, target) != 0 { failure = "rename: \(Self.errnoText())" }
        if let failure {
            unlink(temporary)
            throw ACMEStateError(path: target, reason: failure)
        }
    }

    public func remove(_ file: String) {
        unlink(url(file).path)
    }

    // MARK: Typed files

    /// A PEM private key (P-256 or RSA-2048), imported by `backend` (#0164).
    public func readSigningKey(_ file: String, backend: any ACMECryptoBackend) throws(ACMEStateError) -> (any ACMESigningKey)? {
        guard let bytes = try read(file) else { return nil }
        do {
            return try backend.importKey(pem: String(decoding: bytes, as: UTF8.self))
        } catch {
            throw ACMEStateError(path: url(file).path, reason: "not a P-256 or RSA-2048 private key in PEM: \(error)")
        }
    }

    /// Writes `key` as PEM (`PRIVATE KEY`, PKCS#8), mode `0600`.
    public func writeKey(_ file: String, _ key: any ACMESigningKey) throws(ACMEStateError) {
        try write(file, Array(key.pemRepresentation.utf8))
    }

    public func readMetadata() throws(ACMEStateError) -> ACMEStoredMetadata? {
        guard let bytes = try read(Self.metadataFile) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(ACMEStoredMetadata.self, from: Data(bytes))
        } catch {
            throw ACMEStateError(path: url(Self.metadataFile).path, reason: "not valid metadata: \(error)")
        }
    }

    public func writeMetadata(_ metadata: ACMEStoredMetadata) throws(ACMEStateError) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do { data = try encoder.encode(metadata) } catch {
            throw ACMEStateError(path: url(Self.metadataFile).path, reason: "cannot encode: \(error)")
        }
        try write(Self.metadataFile, [UInt8](data) + [0x0A])
    }

    static func errnoText() -> String {
        String(cString: strerror(errno))
    }
}

/// A state directory problem: which file and what went wrong.
public struct ACMEStateError: Error, Sendable, Hashable, CustomStringConvertible {
    public var path: String
    public var reason: String

    public init(path: String, reason: String) {
        self.path = path
        self.reason = reason
    }

    public var description: String { "\(path): \(reason)" }
}
