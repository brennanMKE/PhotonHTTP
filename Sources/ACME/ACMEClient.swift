import Foundation
import Synchronization

/// An RFC 8555 ACME client: a thin async runner around ``ACMEOrderFlow``. It signs each POST
/// with the account key (ES256 or RS256, `jwk` for newAccount, `kid` after), sends it through an
/// ``ACMETransport``, presents challenges through an ``ACMEChallengeResponder`` and sleeps for
/// polls. Everything else (nonces, badNonce retry, Retry-After, status handling) is the state
/// machine's.
///
/// Between calls it caches the directory, one unused `Replay-Nonce` and the account URL. Calls
/// may run concurrently; each flow takes the cached nonce or asks newNonce.
///
/// ```swift
/// let client = ACMEClient(directory: .letsEncryptStaging, accountKey: key)
/// _ = try await client.register(contact: ["mailto:ops@example.com"], termsOfServiceAgreed: true)
/// let chain = try await client.issue(names: ["example.com", "www.example.com"],
///                                    certificateKey: try ACMECrypto.platform.generateKey(.p256), responder: http01)
/// ```
///
/// Keys are ``ACMESigningKey``s from an ``ACMECryptoBackend`` (#0164); on macOS the
/// CryptoKit `P256.Signing.PrivateKey` overloads wrap them.
public final class ACMEClient: Sendable {
    public struct Options: Sendable, Hashable {
        /// The delay between polls when the CA sends no `Retry-After`.
        public var pollInterval: Duration = .seconds(2)
        /// The longest a single poll waits, whatever `Retry-After` says.
        public var maxPollInterval: Duration = .seconds(60)
        /// Polls per authorization and per order before ``ACMEError/timedOut(_:)``.
        public var maxPollAttempts: Int = 60
        public var maxBadNonceRetries: Int = 3
        /// RFC 8555 §6.1: clients must send a User-Agent.
        public var userAgent: String = "PhotonHTTP-ACME/1"

        public init() {}
    }

    struct Cache {
        var directory: ACMEDirectory?
        var nonce: String?
        var accountURL: String?
    }

    public let directoryURL: ACMEDirectoryURL
    public let accountKey: any ACMESigningKey
    public let options: Options
    let transport: any ACMETransport
    let cache: Mutex<Cache>

    /// - Parameters:
    ///   - directory: the CA's directory URL.
    ///   - accountKey: the account key; persist it (`pemRepresentation`) and reuse it.
    ///   - accountURL: a stored account URL, to skip the account lookup.
    ///   - transport: defaults to ``URLSessionACMETransport`` with system trust.
    public init(directory: ACMEDirectoryURL, accountKey: any ACMESigningKey, accountURL: String? = nil,
                transport: any ACMETransport = URLSessionACMETransport(), options: Options = Options()) {
        directoryURL = directory
        self.accountKey = accountKey
        self.transport = transport
        self.options = options
        cache = Mutex(Cache(accountURL: accountURL))
    }

    /// The account URL once known (registered, looked up or given).
    public var accountURL: String? { cache.withLock { $0.accountURL } }

    /// The directory, fetched once and cached.
    public func directory() async throws -> ACMEDirectory {
        if let cached = cache.withLock({ $0.directory }) { return cached }
        let response: ACMEHTTPResponse
        do {
            response = try await transport.send(ACMEHTTPRequest(method: .get, url: directoryURL.url, headers: ["User-Agent": options.userAgent]))
        } catch {
            throw Self.mapTransport(error)
        }
        guard (200..<300).contains(response.status) else {
            if let problem = ACMEOrderFlow.problem(in: response) { throw ACMEError.problem(problem) }
            throw ACMEError.unexpectedStatus(response.status, url: directoryURL.url)
        }
        guard let directory = ACMEOrderFlow.decode(ACMEDirectory.self, response.body) else {
            throw ACMEError.malformedResponse("directory is not an ACME directory object")
        }
        cache.withLock { $0.directory = directory }
        return directory
    }

    /// newAccount (RFC 8555 §7.3). If the key already has an account the CA returns it.
    public func register(contact: [String] = [], termsOfServiceAgreed: Bool,
                         externalAccountBinding: ACMEExternalAccountBinding? = nil) async throws -> ACMEAccount {
        try await run(account: .register(contact: contact, termsOfServiceAgreed: termsOfServiceAgreed,
                                         externalAccountBinding: externalAccountBinding),
                      order: nil, responder: nil).account
    }

    /// The existing account for ``accountKey`` (`onlyReturnExisting`). Throws a problem of
    /// kind `accountDoesNotExist` when there is none.
    public func lookupAccount() async throws -> ACMEAccount {
        try await run(account: .lookup, order: nil, responder: nil).account
    }

    /// Orders and downloads a certificate for `names` (DNS names or IP literals), answering
    /// challenges with `responder`. Uses the known account URL, or looks the account up.
    ///
    /// - Parameters:
    ///   - certificateKey: the certificate's key (not the account key); it signs the CSR.
    ///   - profile: an ACME profile name, when the CA offers profiles.
    ///   - replaces: the RFC 9773 certificate ID (``ACMERenewalInfo/certificateID(of:)``) of
    ///     the certificate this one renews, sent as `newOrder.replaces`.
    public func issue(names: [String], certificateKey: any ACMESigningKey,
                      responder: any ACMEChallengeResponder, profile: String? = nil,
                      replaces: String? = nil) async throws -> ACMECertificateChain {
        precondition(!names.isEmpty, "an order needs at least one name")
        let csr: [UInt8]
        do {
            csr = try CSR.make(key: certificateKey, names: names.map(SubjectAlternativeName.init))
        } catch {
            throw ACMEError.signing("CSR: \(error)")
        }
        let order = ACMEOrderFlow.OrderRequest(identifiers: names.map(ACMEIdentifier.init), challengeType: responder.challengeType,
                                               csr: csr, profile: profile, replaces: replaces)
        let account: ACMEOrderFlow.AccountMode = accountURL.map { .known($0) } ?? .lookup
        guard let chain = try await run(account: account, order: order, responder: responder).certificate else {
            throw ACMEError.malformedResponse("order finished without a certificate")
        }
        return chain
    }

    /// Runs one flow to its terminal action.
    func run(account: ACMEOrderFlow.AccountMode, order: ACMEOrderFlow.OrderRequest?,
             responder: (any ACMEChallengeResponder)?) async throws -> ACMEOrderFlow.Outcome {
        let (directory, nonce) = cache.withLock { cache in
            defer { cache.nonce = nil }
            return (cache.directory, cache.nonce)
        }
        var configuration = ACMEOrderFlow.Configuration(directoryURL: directoryURL.url, directory: directory, nonce: nonce,
                                                        accountKey: accountKey.jwk, account: account, order: order)
        configuration.pollInterval = options.pollInterval
        configuration.maxPollInterval = options.maxPollInterval
        configuration.maxPollAttempts = options.maxPollAttempts
        configuration.maxBadNonceRetries = options.maxBadNonceRetries
        var flow = ACMEOrderFlow(configuration)

        var action = flow.handle(.start)
        while true {
            switch action {
            case .send(let request):
                let httpRequest: ACMEHTTPRequest
                do {
                    httpRequest = try self.httpRequest(for: request)
                } catch {
                    action = flow.handle(.failure(.signing(String(describing: error))))
                    continue
                }
                do {
                    let response = try await transport.send(httpRequest)
                    action = flow.handle(.response(response))
                } catch {
                    action = flow.handle(.failure(Self.mapTransport(error)))
                }
            case .present(let challenge):
                guard let responder else {
                    action = flow.handle(.failure(.challengeResponder("no responder")))
                    continue
                }
                do {
                    try await responder.present(challenge)
                    action = flow.handle(.presented)
                } catch {
                    action = flow.handle(.failure(Task.isCancelled ? .cancelled : .challengeResponder(String(describing: error))))
                }
            case .cleanUp(let challenge):
                await responder?.cleanUp(challenge)
                action = flow.handle(.cleanedUp)
            case .wait(let delay):
                do {
                    try await Task.sleep(for: delay)
                    action = flow.handle(.waited)
                } catch {
                    action = flow.handle(.failure(.cancelled))
                }
            case .finished(let outcome):
                remember(flow, accountURL: outcome.account.url)
                return outcome
            case .failed(let error):
                remember(flow, accountURL: nil)
                throw error
            }
        }
    }

    private func remember(_ flow: ACMEOrderFlow, accountURL: String?) {
        cache.withLock { cache in
            if let directory = flow.directory { cache.directory = directory }
            if let nonce = flow.nonce { cache.nonce = nonce }
            if let accountURL { cache.accountURL = accountURL }
        }
    }

    /// The HTTP request for a flow request: POSTs become a flattened JWS signed with the account key.
    func httpRequest(for request: ACMEOrderFlow.Request) throws -> ACMEHTTPRequest {
        var headers = ["User-Agent": options.userAgent]
        if let accept = request.accept { headers["Accept"] = accept }
        guard request.method == .post else { return ACMEHTTPRequest(method: request.method, url: request.url, headers: headers) }
        headers["Content-Type"] = "application/jose+json"
        let body = try JWS.sign(payload: request.payload, url: request.url, nonce: request.nonce,
                                keyIdentifier: request.signer ?? .jwk, key: accountKey)
        return ACMEHTTPRequest(method: .post, url: request.url, headers: headers, body: body)
    }

    static func mapTransport(_ error: any Error) -> ACMEError {
        if let error = error as? ACMEError { return error }
        if Task.isCancelled || error is CancellationError { return .cancelled }
        return .transport(String(describing: error))
    }
}
