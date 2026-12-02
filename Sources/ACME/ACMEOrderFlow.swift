import Foundation

/// The RFC 8555 issuance flow as a value-type state machine: no I/O, no `await`, no clock, no
/// randomness. ``ACMEClient`` drives it: it performs each ``Action`` (signing POSTs with the
/// account key, sending them, presenting challenges, sleeping) and feeds back the ``Event``.
///
/// Flow: directory → newNonce (only when no nonce is cached) → newAccount (register or
/// `onlyReturnExisting` lookup, skipped for a known account URL) → newOrder → each
/// authorization → present every challenge → POST `{}` to each → poll each authorization →
/// poll the order until `ready` → finalize with the CSR → poll while `processing` → download
/// the PEM chain → clean up every presented challenge → finished.
///
/// Every response's `Replay-Nonce` is kept for the next POST. A `badNonce` problem re-sends the
/// same request with the fresh nonce, up to ``Configuration/maxBadNonceRetries`` times. Polls
/// wait for `Retry-After` (capped by ``Configuration/maxPollInterval``) or
/// ``Configuration/pollInterval``. Presented challenges are always cleaned up, on failure too,
/// before the terminal ``Action/finished(_:)`` or ``Action/failed(_:)``.
public struct ACMEOrderFlow: Sendable {
    /// How the flow gets its account URL.
    public enum AccountMode: Sendable, Hashable {
        /// newAccount; an existing account for the key is returned as is (RFC 8555 §7.3.1).
        case register(contact: [String], termsOfServiceAgreed: Bool, externalAccountBinding: ACMEExternalAccountBinding?)
        /// newAccount with `onlyReturnExisting` (RFC 8555 §7.3.1): fails with
        /// `accountDoesNotExist` if the key has no account.
        case lookup
        /// A stored account URL: no request.
        case known(String)
    }

    /// What to order. Without one the flow stops once it has the account.
    public struct OrderRequest: Sendable, Hashable {
        public var identifiers: [ACMEIdentifier]
        public var challengeType: ACMEChallengeType
        /// DER PKCS#10 for the identifiers (``CSR/make(key:names:)``).
        public var csr: [UInt8]
        /// An ACME profile name (`newOrder.profile`), when the CA offers profiles.
        public var profile: String?
        /// The RFC 9773 certificate ID of the certificate this order renews (`newOrder.replaces`).
        public var replaces: String?

        public init(identifiers: [ACMEIdentifier], challengeType: ACMEChallengeType = .http01, csr: [UInt8], profile: String? = nil,
                    replaces: String? = nil) {
            self.identifiers = identifiers
            self.challengeType = challengeType
            self.csr = csr
            self.profile = profile
            self.replaces = replaces
        }
    }

    public struct Configuration: Sendable, Hashable {
        public var directoryURL: String
        /// A directory fetched earlier; nil fetches it.
        public var directory: ACMEDirectory?
        /// A cached `Replay-Nonce`; nil asks newNonce before the first POST.
        public var nonce: String?
        /// The account's public key, for `jwk`-signed requests' payloads (EAB) and key authorizations.
        public var accountKey: JWK
        public var account: AccountMode
        public var order: OrderRequest?
        public var maxBadNonceRetries: Int = 3
        public var pollInterval: Duration = .seconds(2)
        public var maxPollInterval: Duration = .seconds(60)
        /// Polls per resource (each authorization, the order) before ``ACMEError/timedOut(_:)``.
        public var maxPollAttempts: Int = 60

        public init(directoryURL: String, directory: ACMEDirectory? = nil, nonce: String? = nil, accountKey: JWK,
                    account: AccountMode, order: OrderRequest? = nil) {
            self.directoryURL = directoryURL
            self.directory = directory
            self.nonce = nonce
            self.accountKey = accountKey
            self.account = account
            self.order = order
        }
    }

    /// A request for the runner to send. POSTs are signed by the runner with ``signer`` over
    /// ``payload`` (nil: POST-as-GET), ``nonce`` and ``url``.
    public struct Request: Sendable, Hashable {
        public enum Purpose: Sendable, Hashable {
            case directory, newNonce, newAccount, newOrder, authorization, challenge, order, finalize, certificate
        }

        public var purpose: Purpose
        public var method: ACMEHTTPRequest.Method
        public var url: String
        public var payload: [UInt8]?
        public var nonce: String?
        public var signer: JWS.KeyIdentifier?
        /// An `Accept` value (the certificate download asks for `application/pem-certificate-chain`).
        public var accept: String?

        public init(purpose: Purpose, method: ACMEHTTPRequest.Method, url: String, payload: [UInt8]? = nil,
                    nonce: String? = nil, signer: JWS.KeyIdentifier? = nil, accept: String? = nil) {
            self.purpose = purpose
            self.method = method
            self.url = url
            self.payload = payload
            self.nonce = nonce
            self.signer = signer
            self.accept = accept
        }
    }

    public struct Outcome: Sendable, Hashable {
        public var account: ACMEAccount
        /// Nil when the configuration had no order.
        public var certificate: ACMECertificateChain?
    }

    public enum Event: Sendable {
        case start
        case response(ACMEHTTPResponse)
        case presented
        case cleanedUp
        case waited
        /// The runner could not perform the last action (transport, signing, responder,
        /// cancellation). Presented challenges are still cleaned up.
        case failure(ACMEError)
    }

    public enum Action: Sendable, Hashable {
        case send(Request)
        case present(ACMEPendingChallenge)
        case cleanUp(ACMEPendingChallenge)
        case wait(Duration)
        case finished(Outcome)
        case failed(ACMEError)
    }

    enum Step: Sendable, Hashable {
        case idle, directory, newNonce, account, newOrder
        case authorization(Int)
        case presenting(Int)
        case respond(Int)
        case pollAuthorization(Int)
        case pollOrder, finalize, certificate, waiting, cleaningUp, done
    }

    public let configuration: Configuration
    public private(set) var directory: ACMEDirectory?
    /// The unused nonce, if any: the runner caches it for the next flow.
    public private(set) var nonce: String?
    public private(set) var account: ACMEAccount?
    public private(set) var orderURL: String?
    public private(set) var order: ACMEOrder?
    /// Challenges to answer, in authorization order.
    public private(set) var challenges: [ACMEPendingChallenge] = []

    private(set) var step: Step = .idle
    private var inFlight: Request?
    private var queued: (request: Request, step: Step)?
    private var badNonceRetries = 0
    private var polls = 0
    private var fetchedAuthorizations = false
    private var finalized = false
    private var presentedCount = 0
    private var cleanupIndex = 0
    private var terminal: Action?

    public init(_ configuration: Configuration) {
        self.configuration = configuration
        directory = configuration.directory
        nonce = configuration.nonce
    }

    /// `"." + thumbprint`: a key authorization is `token + keyAuthorizationSuffix` (RFC 8555 §8.1).
    private var keyAuthorizationSuffix: String { "." + configuration.accountKey.thumbprint }

    public mutating func handle(_ event: Event) -> Action {
        if step == .done, let terminal { return terminal }
        switch event {
        case .start:
            guard step == .idle else { return fail(.malformedResponse("flow started twice")) }
            if directory != nil { return afterDirectory() }
            return send(Request(purpose: .directory, method: .get, url: configuration.directoryURL), as: .directory)

        case .waited:
            guard step == .waiting, let (request, next) = queued else { return unexpected("waited") }
            queued = nil
            return send(request, as: next)

        case .presented:
            guard case .presenting(let index) = step else { return unexpected("presented") }
            presentedCount = index + 1
            if index + 1 < challenges.count {
                step = .presenting(index + 1)
                return .present(challenges[index + 1])
            }
            return respond(0)

        case .cleanedUp:
            guard step == .cleaningUp else { return unexpected("cleanedUp") }
            cleanupIndex += 1
            return continueCleanup()

        case .failure(let error):
            if step == .cleaningUp { return continueCleanup() }
            return fail(error)

        case .response(let response):
            return handle(response)
        }
    }

    // MARK: - Responses

    private mutating func handle(_ response: ACMEHTTPResponse) -> Action {
        if let fresh = response[header: "replay-nonce"], !fresh.isEmpty { nonce = fresh }
        guard let request = inFlight else { return unexpected("response") }

        if step == .newNonce {
            guard (200..<300).contains(response.status) else { return fail(.unexpectedStatus(response.status, url: request.url)) }
            guard nonce != nil else { return fail(.missingHeader("Replay-Nonce")) }
            guard let (queuedRequest, next) = queued else { return unexpected("nonce") }
            queued = nil
            return send(queuedRequest, as: next)
        }

        guard (200..<300).contains(response.status) else {
            guard let problem = Self.problem(in: response) else {
                return fail(.unexpectedStatus(response.status, url: request.url))
            }
            if problem.kind == .badNonce, request.method == .post, badNonceRetries < configuration.maxBadNonceRetries {
                badNonceRetries += 1
                var retry = request
                retry.nonce = nil
                return send(retry, as: step)
            }
            return fail(.problem(problem))
        }
        badNonceRetries = 0

        switch step {
        case .directory:
            guard let decoded = Self.decode(ACMEDirectory.self, response.body) else {
                return fail(.malformedResponse("directory is not an ACME directory object"))
            }
            directory = decoded
            return afterDirectory()

        case .account:
            guard let location = response[header: "location"], !location.isEmpty else { return fail(.missingHeader("Location")) }
            struct Body: Decodable {
                var status: ACMEStatus?
                var contact: [String]?
                var termsOfServiceAgreed: Bool?
                var orders: String?
            }
            var body = Body()
            if !response.body.isEmpty {
                guard let decoded = Self.decode(Body.self, response.body) else {
                    return fail(.malformedResponse("account is not JSON"))
                }
                body = decoded
            }
            let status = body.status ?? .valid
            guard status == .valid else { return fail(.accountNotValid(status)) }
            account = ACMEAccount(url: location, status: status, contact: body.contact ?? [],
                                  termsOfServiceAgreed: body.termsOfServiceAgreed, orders: body.orders)
            return afterAccount()

        case .newOrder:
            guard let location = response[header: "location"], !location.isEmpty else { return fail(.missingHeader("Location")) }
            orderURL = location
            guard let decoded = Self.decode(ACMEOrder.self, response.body) else {
                return fail(.malformedResponse("order is not an ACME order object"))
            }
            return handle(order: decoded, retryAfter: response.retryAfter)

        case .pollOrder, .finalize:
            guard let decoded = Self.decode(ACMEOrder.self, response.body) else {
                return fail(.malformedResponse("order is not an ACME order object"))
            }
            return handle(order: decoded, retryAfter: response.retryAfter)

        case .authorization(let index):
            guard let authorization = Self.decode(ACMEAuthorization.self, response.body) else {
                return fail(.malformedResponse("authorization is not an ACME authorization object"))
            }
            return handle(authorization: authorization, at: index, url: request.url)

        case .respond(let index):
            if index + 1 < challenges.count { return respond(index + 1) }
            polls = 0
            return pollAuthorization(0, after: nil)

        case .pollAuthorization(let index):
            guard let authorization = Self.decode(ACMEAuthorization.self, response.body) else {
                return fail(.malformedResponse("authorization is not an ACME authorization object"))
            }
            switch authorization.status {
            case .valid:
                polls = 0
                if index + 1 < challenges.count { return pollAuthorization(index + 1, after: nil) }
                return afterAuthorizations()
            case .pending, .processing:
                return pollAuthorization(index, after: response.retryAfter ?? configuration.pollInterval)
            default:
                return fail(Self.authorizationFailure(authorization, type: challenges[index].type))
            }

        case .certificate:
            guard let account, let orderURL, let certificateURL = order?.certificate else { return unexpected("certificate") }
            let pem = String(decoding: response.body, as: UTF8.self)
            guard let certificates = try? PEM.certificates(in: pem), !certificates.isEmpty else {
                return fail(.malformedResponse("certificate is not a PEM chain"))
            }
            let chain = ACMECertificateChain(pem: pem, certificates: certificates, orderURL: orderURL,
                                             certificateURL: certificateURL, accountURL: account.url)
            return finish(Outcome(account: account, certificate: chain))

        default:
            return unexpected("response")
        }
    }

    private mutating func afterDirectory() -> Action {
        guard let directory else { return unexpected("directory") }
        switch configuration.account {
        case .known(let url):
            account = ACMEAccount(url: url, status: .valid)
            return afterAccount()
        case .lookup:
            return send(Request(purpose: .newAccount, method: .post, url: directory.newAccount,
                                payload: Array(#"{"onlyReturnExisting":true}"#.utf8), signer: .jwk), as: .account)
        case .register(let contact, let agreed, let binding):
            if directory.meta?.externalAccountRequired == true, binding == nil { return fail(.externalAccountRequired) }
            var members = [#""termsOfServiceAgreed":\#(agreed)"#]
            if !contact.isEmpty { members.append(#""contact":[\#(contact.map(JWS.jsonString).joined(separator: ","))]"#) }
            if let binding {
                members.append(#""externalAccountBinding":\#(binding.jws(accountKey: configuration.accountKey, url: directory.newAccount))"#)
            }
            return send(Request(purpose: .newAccount, method: .post, url: directory.newAccount,
                                payload: Array("{\(members.joined(separator: ","))}".utf8), signer: .jwk), as: .account)
        }
    }

    private mutating func afterAccount() -> Action {
        guard let account, let directory else { return unexpected("account") }
        guard let order = configuration.order else { return finish(Outcome(account: account, certificate: nil)) }
        guard !order.identifiers.isEmpty else { return fail(.malformedResponse("an order needs at least one identifier")) }
        let identifiers = order.identifiers.map { #"{"type":\#(JWS.jsonString($0.type)),"value":\#(JWS.jsonString($0.value))}"# }
        var payload = #"{"identifiers":[\#(identifiers.joined(separator: ","))]"#
        if let profile = order.profile { payload += #","profile":\#(JWS.jsonString(profile))"# }
        if let replaces = order.replaces { payload += #","replaces":\#(JWS.jsonString(replaces))"# }
        payload += "}"
        return send(Request(purpose: .newOrder, method: .post, url: directory.newOrder, payload: Array(payload.utf8),
                            signer: .kid(account.url)), as: .newOrder)
    }

    private mutating func handle(order: ACMEOrder, retryAfter: Duration?) -> Action {
        self.order = order
        switch order.status {
        case .pending where !fetchedAuthorizations:
            fetchedAuthorizations = true
            guard !order.authorizations.isEmpty else { return fail(.malformedResponse("pending order has no authorizations")) }
            return fetchAuthorization(0)
        case .ready where !finalized:
            guard let csr = configuration.order?.csr, let account else { return unexpected("finalize") }
            finalized = true
            polls = 0
            return send(Request(purpose: .finalize, method: .post, url: order.finalize,
                                payload: Array(#"{"csr":"\#(Base64URL.encode(csr))"}"#.utf8), signer: .kid(account.url)),
                        as: .finalize)
        case .pending, .ready, .processing:
            return pollOrder(after: retryAfter ?? configuration.pollInterval)
        case .valid:
            guard let certificate = order.certificate, let account else {
                return fail(.malformedResponse("valid order has no certificate URL"))
            }
            return send(Request(purpose: .certificate, method: .post, url: certificate, signer: .kid(account.url),
                                accept: "application/pem-certificate-chain"), as: .certificate)
        case .invalid, .expired, .deactivated, .revoked, .other:
            return fail(.orderInvalid(order.error))
        }
    }

    private mutating func handle(authorization: ACMEAuthorization, at index: Int, url: String) -> Action {
        guard let wanted = configuration.order?.challengeType else { return unexpected("authorization") }
        switch authorization.status {
        case .valid:
            break   // already authorized (reused authorization): nothing to answer
        case .pending:
            guard let challenge = authorization.challenges.first(where: { $0.type == wanted }) else {
                return fail(.noSupportedChallenge(authorization.identifier, offered: authorization.challenges.map(\.type)))
            }
            guard let token = challenge.token, !token.isEmpty else {
                return fail(.malformedResponse("\(wanted) challenge has no token"))
            }
            challenges.append(ACMEPendingChallenge(
                identifier: authorization.identifier, type: wanted, token: token,
                keyAuthorization: token + keyAuthorizationSuffix, url: challenge.url, authorizationURL: url))
        default:
            return fail(Self.authorizationFailure(authorization, type: wanted))
        }
        guard let order else { return unexpected("authorization") }
        if index + 1 < order.authorizations.count { return fetchAuthorization(index + 1) }
        if challenges.isEmpty { return afterAuthorizations() }
        inFlight = nil
        step = .presenting(0)
        return .present(challenges[0])
    }

    private mutating func afterAuthorizations() -> Action {
        polls = 0
        guard let orderURL, let account else { return unexpected("authorizations") }
        return send(Request(purpose: .order, method: .post, url: orderURL, signer: .kid(account.url)), as: .pollOrder)
    }

    // MARK: - Requests

    private mutating func fetchAuthorization(_ index: Int) -> Action {
        guard let order, let account else { return unexpected("authorization") }
        return send(Request(purpose: .authorization, method: .post, url: order.authorizations[index], signer: .kid(account.url)),
                    as: .authorization(index))
    }

    private mutating func respond(_ index: Int) -> Action {
        guard let account else { return unexpected("respond") }
        return send(Request(purpose: .challenge, method: .post, url: challenges[index].url, payload: Array("{}".utf8),
                            signer: .kid(account.url)), as: .respond(index))
    }

    private mutating func pollAuthorization(_ index: Int, after delay: Duration?) -> Action {
        guard let account else { return unexpected("poll") }
        let request = Request(purpose: .authorization, method: .post, url: challenges[index].authorizationURL, signer: .kid(account.url))
        guard let delay else { return send(request, as: .pollAuthorization(index)) }
        polls += 1
        guard polls <= configuration.maxPollAttempts else {
            return fail(.timedOut("authorization for \(challenges[index].identifier.value)"))
        }
        return wait(delay, then: request, as: .pollAuthorization(index))
    }

    private mutating func pollOrder(after delay: Duration) -> Action {
        guard let orderURL, let account else { return unexpected("poll") }
        polls += 1
        guard polls <= configuration.maxPollAttempts else { return fail(.timedOut("order \(orderURL)")) }
        return wait(delay, then: Request(purpose: .order, method: .post, url: orderURL, signer: .kid(account.url)), as: .pollOrder)
    }

    private mutating func wait(_ delay: Duration, then request: Request, as next: Step) -> Action {
        queued = (request, next)
        inFlight = nil
        step = .waiting
        return .wait(min(max(delay, .zero), configuration.maxPollInterval))
    }

    /// Sends `request`, first asking newNonce when a POST has no nonce to use.
    private mutating func send(_ request: Request, as next: Step) -> Action {
        var request = request
        if request.method == .post {
            if let fresh = nonce {
                nonce = nil   // each nonce is good for one request
                request.nonce = fresh
            } else {
                guard let directory else { return unexpected("nonce") }
                queued = (request, next)
                step = .newNonce
                let head = Request(purpose: .newNonce, method: .head, url: directory.newNonce)
                inFlight = head
                return .send(head)
            }
        }
        inFlight = request
        step = next
        return .send(request)
    }

    // MARK: - Terminal

    private mutating func finish(_ outcome: Outcome) -> Action {
        terminal = .finished(outcome)
        return continueCleanup()
    }

    private mutating func fail(_ error: ACMEError) -> Action {
        if case .presenting(let index) = step { presentedCount = index + 1 }   // the failed one may be half-presented
        terminal = .failed(error)
        return continueCleanup()
    }

    private mutating func continueCleanup() -> Action {
        inFlight = nil
        queued = nil
        if cleanupIndex < presentedCount {
            step = .cleaningUp
            return .cleanUp(challenges[cleanupIndex])
        }
        step = .done
        return terminal!
    }

    private mutating func unexpected(_ what: String) -> Action {
        fail(.malformedResponse("unexpected \(what) in step \(step)"))
    }

    // MARK: - Decoding

    static func decode<T: Decodable>(_ type: T.Type, _ body: [UInt8]) -> T? {
        try? JSONDecoder().decode(type, from: Data(body))
    }

    /// The problem document in an error response, with its `Retry-After`.
    static func problem(in response: ACMEHTTPResponse) -> ACMEProblem? {
        guard var problem = decode(ACMEProblem.self, response.body), problem.type != "about:blank" || problem.detail != nil else {
            return nil
        }
        problem.retryAfter = response.retryAfter
        if problem.status == nil { problem.status = response.status }
        return problem
    }

    static func authorizationFailure(_ authorization: ACMEAuthorization, type: ACMEChallengeType) -> ACMEError {
        let problem = authorization.challenges.first(where: { $0.type == type })?.error
            ?? authorization.challenges.lazy.compactMap(\.error).first
        return .authorizationFailed(authorization.identifier, status: authorization.status, problem: problem)
    }
}
