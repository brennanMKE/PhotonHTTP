public import Foundation
public import HTTPCore
public import NetworkTransport
import Synchronization

/// Time for the certificate manager (#0151): tests drive renewal with a manual clock instead of
/// waiting. Times are wall-clock `Date`s because certificate validity and ARI windows are.
public protocol ACMEClock: Sendable {
    var now: Date { get }
    /// Returns at `deadline` (at once if it has passed); throws `CancellationError` when the
    /// task is cancelled first.
    func sleep(until deadline: Date) async throws
}

/// The real clock. Sleeps in slices of at most an hour and re-reads the wall clock, so a Mac
/// that slept through a deadline or had its clock changed renews on time.
public struct SystemACMEClock: ACMEClock {
    public init() {}

    public var now: Date { Date() }

    public func sleep(until deadline: Date) async throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return }
            try await Task.sleep(for: .milliseconds(Int64(min(remaining, 3600) * 1000) + 1))
        }
    }
}

/// A snapshot of the managed certificate, for `photon status` and `photon cert status` (#0152).
public struct ACMECertificateStatus: Sendable, Hashable, CustomStringConvertible {
    /// The configured names.
    public var names: [String]
    public var directory: String
    public var profile: String?
    public var stateDirectory: String
    /// True while the self-signed placeholder is served (no ACME certificate yet).
    public var isPlaceholder: Bool
    /// The served certificate's names, issuer, serial (hex) and validity.
    public var certificateNames: [String]
    public var issuer: String?
    public var serial: String?
    public var notBefore: Date?
    public var notAfter: Date?
    /// When the manager will next try to obtain a certificate, and why then.
    public var nextRenewal: Date?
    public var renewalBasis: String?
    /// The CA's RFC 9773 window, when it offers one.
    public var renewalWindowStart: Date?
    public var renewalWindowEnd: Date?
    public var lastSuccess: Date?
    public var lastError: String?
    public var lastErrorAt: Date?
    /// Failed attempts since the last success.
    public var consecutiveFailures: Int

    public var description: String {
        var lines = ["names: \(names.joined(separator: ","))"]
        if isPlaceholder {
            lines.append("certificate: self-signed placeholder (no ACME certificate yet)")
        } else {
            lines.append("certificate: \(certificateNames.joined(separator: ",")) issued by \(issuer ?? "?"), serial \(serial ?? "?")")
            if let notAfter { lines.append("expires: \(ACMECertificateManager.format(notAfter))") }
        }
        if let nextRenewal {
            lines.append("next renewal: \(ACMECertificateManager.format(nextRenewal))\(renewalBasis.map { " (\($0))" } ?? "")")
        }
        if let lastSuccess { lines.append("last success: \(ACMECertificateManager.format(lastSuccess))") }
        if let lastError {
            lines.append("last error: \(lastErrorAt.map(ACMECertificateManager.format) ?? "") \(lastError) (\(consecutiveFailures) failed attempts)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Why ``ACMECertificateManager/renewNow(force:)`` did not run.
public enum ACMECertificateManagerError: Error, Sendable, Hashable, CustomStringConvertible {
    /// The manager's ``ACMECertificateManager/run(server:)`` is not running.
    case notRunning
    /// The CA rate-limited the last attempt; it may be retried at this time.
    case rateLimited(until: Date)
    /// The CA returned a chain that does not belong to the key or cannot be read.
    case badCertificate(String)

    public var description: String {
        switch self {
        case .notRunning: "the certificate manager is not running"
        case .rateLimited(let until): "rate limited by the CA until \(ACMECertificateManager.format(until))"
        case .badCertificate(let reason): "the CA returned an unusable certificate: \(reason)"
        }
    }
}

/// Owns the lifecycle of one ACME certificate (#0151): loads it from the state directory at
/// startup, obtains one when there is none, renews it before expiry (RFC 9773 renewal
/// information when the CA offers it, else at one third of the lifetime remaining), and swaps
/// each new identity into ``identityStore`` so new HTTPS and HTTP/3 handshakes use it.
///
/// ```swift
/// let challenges = HTTP01ChallengeStore()          // also in the HTTP chain (#0150)
/// let manager = try ACMECertificateManager(configuration: config, responder: challenges)
/// let tls = TLSConfiguration(identityStore: manager.identityStore)
/// // register `manager` as a server component: its renewal loop runs in run(server:)
/// ```
///
/// The renewal loop is ``run(server:)``, a child of the server's task tree; it stops when the
/// server cancels its components. Issuance runs only there, one at a time;
/// ``renewNow(force:)`` asks the loop and waits for its answer.
public final class ACMECertificateManager: ServerComponent {
    /// What to serve before the first certificate.
    public enum StartupPolicy: Sendable, Hashable {
        /// A self-signed certificate for the names, replaced when the first one is issued.
        case placeholder
        /// The same placeholder is installed, but the caller is expected to start its HTTPS
        /// listeners only after ``certificateReady()`` returns.
        case wait
    }

    public struct Configuration: Sendable {
        /// DNS names (or IP literals) the certificate covers. At least one.
        public var names: [String]
        public var directory: ACMEDirectoryURL
        /// Folder for keys, chain and metadata (created `0700`).
        public var stateDirectory: String
        public var contact: [String] = []
        public var termsOfServiceAgreed: Bool = false
        public var externalAccountBinding: ACMEExternalAccountBinding?
        /// An ACME profile (for example Let's Encrypt's `shortlived`).
        public var profile: String?
        public var startup: StartupPolicy = .placeholder
        /// Ask the CA's renewalInfo (RFC 9773) when the directory offers it.
        public var useRenewalInfo: Bool = true
        /// Without ARI, renew when this fraction of the lifetime remains.
        public var renewalFraction: Double = 1.0 / 3.0
        /// Without ARI, renew up to this fraction of the lifetime earlier, at random.
        public var jitterFraction: Double = 0.02
        /// First retry delay after a failure; doubles per consecutive failure.
        public var retryBase: Duration = .seconds(60)
        /// Longest backoff between retries (a `Retry-After` from the CA may be longer).
        public var retryMax: Duration = .seconds(6 * 3600)
        /// Longest `Retry-After` honoured, so one bad header cannot stop renewal for good.
        public var retryAfterMax: Duration = .seconds(7 * 86_400)
        /// How often renewalInfo is fetched when the CA sends no `Retry-After` (clamped to
        /// one minute … one day either way).
        public var renewalInfoInterval: Duration = .seconds(6 * 3600)
        public var clientOptions: ACMEClient.Options = ACMEClient.Options()

        public init(names: [String], directory: ACMEDirectoryURL, stateDirectory: String) {
            self.names = names
            self.directory = directory
            self.stateDirectory = stateDirectory
        }
    }

    /// The managed certificate in memory.
    struct Current {
        var key: any ACMESigningKey
        var chain: [[UInt8]]
        var info: CertificateInfo
        var renewalID: String?
        /// The no-ARI renewal time, jittered once per certificate.
        var lifetimeRenewal: Date
    }

    struct Request {
        var force: Bool
        var continuation: CheckedContinuation<ACMECertificateStatus, any Error>
    }

    struct State {
        var current: Current?
        var metadata: ACMEStoredMetadata
        var renewalInfo: ACMERenewalInfo?
        var renewalInfoChoice: Date?
        var renewalInfoCheck: Date?
        var failures = 0
        var retryAt: Date?
        var rateLimitedUntil: Date?
        var useReplaces = true
        var lastError: String?
        var lastErrorAt: Date?
        var nextRenewal: Date?
        var renewalBasis: String?
        var loggedPlan: Date?
        var running = false
        var requests: [Request] = []
        var readyWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
        var nextWaiterID = 0
    }

    public let configuration: Configuration
    /// The identity the TLS and QUIC listeners present; share it with both.
    public let identityStore: TLSIdentityStore
    public let stateDirectory: ACMEStateDirectory
    let client: ACMEClient
    let responder: any ACMEChallengeResponder
    let clock: any ACMEClock
    /// The crypto seam (#0164): every key, signature and identity goes through it.
    let crypto: any ACMECryptoBackend
    let log: @Sendable (String) -> Void
    let state: Mutex<State>
    let wakeup = Wakeup()

    /// Loads the state directory (creating it and an account key if needed) and makes
    /// ``identityStore``: the stored certificate when it is valid and covers the names, else a
    /// self-signed placeholder. No network access; issuance starts in ``run(server:)``.
    ///
    /// - Parameters:
    ///   - responder: answers challenges; the ``HTTP01ChallengeStore`` behind the server's
    ///     ``ACMEChallengeMiddleware``.
    ///   - transport: defaults to ``URLSessionACMETransport`` with system trust.
    ///   - crypto: keys, signatures and TLS identities (#0164); the platform's backend by default.
    ///   - log: one line per step; defaults to stderr.
    ///   - identityStore: a store the listeners already read (#0152: a reload that changes the
    ///     names or the CA makes a new manager for the same listeners). A valid stored
    ///     certificate replaces what it holds; a placeholder does not, so the previous
    ///     certificate keeps serving until the new one is issued. `nil` makes a new store.
    public init(configuration: Configuration, responder: any ACMEChallengeResponder,
                transport: any ACMETransport = URLSessionACMETransport(),
                clock: any ACMEClock = SystemACMEClock(),
                crypto: any ACMECryptoBackend = ACMECrypto.platform,
                identityStore existing: TLSIdentityStore? = nil,
                log: @escaping @Sendable (String) -> Void = ACMECertificateManager.standardError) throws {
        precondition(!configuration.names.isEmpty, "ACMECertificateManager needs at least one name")
        self.configuration = configuration
        self.responder = responder
        self.clock = clock
        self.crypto = crypto
        self.log = log
        let directory = ACMEStateDirectory(path: configuration.stateDirectory)
        stateDirectory = directory
        try directory.prepare()

        let accountKey: any ACMESigningKey
        if let stored = try directory.readSigningKey(ACMEStateDirectory.accountKeyFile, backend: crypto) {
            accountKey = stored
        } else {
            accountKey = try crypto.generateKey(.p256)
            try directory.writeKey(ACMEStateDirectory.accountKeyFile, accountKey)
            log("acme: created a new account key in \(directory.path)")
        }
        var metadata = try directory.readMetadata() ?? ACMEStoredMetadata(directory: configuration.directory.url)
        if metadata.directory != configuration.directory.url {
            // Another CA (staging → production): its account does not exist here.
            metadata.accountURL = nil
        }
        client = ACMEClient(directory: configuration.directory, accountKey: accountKey, accountURL: metadata.accountURL,
                            transport: transport, options: configuration.clientOptions)

        let now = clock.now
        var current: Current?
        var identity: TLSIdentity?
        let names = configuration.names.joined(separator: ",")
        do {
            if let loaded = try Self.loadStored(directory, crypto: crypto) {
                let covers = Set(configuration.names).isSubset(of: Set(loaded.info.names))
                if loaded.info.notAfter <= now {
                    log("acme: the stored certificate for \(loaded.info.names.joined(separator: ",")) expired \(Self.format(loaded.info.notAfter)); requesting a new one")
                } else if !covers {
                    log("acme: the stored certificate covers \(loaded.info.names.joined(separator: ",")), not \(names); requesting a new one")
                } else {
                    identity = try crypto.makeTLSIdentity(key: loaded.key, chain: loaded.chain)
                    current = Self.makeCurrent(key: loaded.key, chain: loaded.chain, info: loaded.info, configuration: configuration)
                    log("acme: serving the stored certificate for \(loaded.info.names.joined(separator: ",")), expires \(Self.format(loaded.info.notAfter))")
                }
            }
        } catch {
            log("acme: warning: cannot use the stored certificate: \(error); requesting a new one")
        }
        if let existing {
            if let identity { existing.replace(with: identity) } else {
                log("acme: no certificate for \(names) yet; the current certificate keeps serving until one is issued")
            }
            identityStore = existing
        } else {
            if identity == nil {
                identity = try Self.placeholderIdentity(names: configuration.names, now: now, crypto: crypto)
                log("acme: no certificate for \(names) yet; serving a self-signed placeholder until one is issued")
            }
            identityStore = TLSIdentityStore(identity!)
        }
        state = Mutex(State(current: current, metadata: metadata))
    }

    // MARK: - Public API

    /// The current status.
    public var status: ACMECertificateStatus {
        state.withLock { makeStatus($0) }
    }

    /// Asks the renewal loop to renew now and waits for the outcome. Without `force` it only
    /// renews when a renewal is due (no certificate yet, names changed, inside the renewal
    /// window, or a retry is due); with `force` it renews regardless of the schedule and of
    /// backoff, but never while the CA's rate limit `Retry-After` runs. Throws the issuance
    /// error, ``ACMECertificateManagerError/rateLimited(until:)``, or
    /// ``ACMECertificateManagerError/notRunning`` when ``run(server:)`` is not running.
    @discardableResult
    public func renewNow(force: Bool = false) async throws -> ACMECertificateStatus {
        try await withCheckedThrowingContinuation { continuation in
            let accepted = state.withLock { state -> Bool in
                guard state.running else { return false }
                state.requests.append(Request(force: force, continuation: continuation))
                return true
            }
            if accepted { wakeup.signal() } else { continuation.resume(throwing: ACMECertificateManagerError.notRunning) }
        }
    }

    /// Returns once an ACME certificate (not the placeholder) is being served: at once when
    /// one was stored. For ``StartupPolicy/wait``: start the HTTPS listeners after this.
    public func certificateReady() async {
        let id = state.withLock { state -> Int in
            state.nextWaiterID += 1
            return state.nextWaiterID
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state -> Bool in
                    if state.current != nil || Task.isCancelled { return true }
                    state.readyWaiters[id] = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.readyWaiters.removeValue(forKey: id) }?.resume()
        }
    }

    // MARK: - Renewal loop

    /// The renewal loop. Runs until cancelled (server shutdown).
    public func run(server: ServerHandle) async throws {
        try await run()
    }

    /// The loop without a server (tests, or a caller with its own task tree).
    public func run() async throws {
        state.withLock { $0.running = true }
        defer {
            let pending = state.withLock { state -> [Request] in
                state.running = false
                defer { state.requests = [] }
                return state.requests
            }
            for request in pending { request.continuation.resume(throwing: CancellationError()) }
        }
        while true {
            try Task.checkCancellation()
            let requests = state.withLock { state -> [Request] in
                defer { state.requests = [] }
                return state.requests
            }
            if !requests.isEmpty {
                let force = requests.contains { $0.force }
                let result = await attempt(force: force, requested: true)
                if Task.isCancelled {
                    for request in requests { request.continuation.resume(throwing: CancellationError()) }
                    throw CancellationError()
                }
                for request in requests { request.continuation.resume(with: result) }
                continue
            }
            if configuration.useRenewalInfo { await refreshRenewalInfoIfDue() }
            try Task.checkCancellation()
            let (renewal, wake) = plan()
            if renewal <= clock.now {
                _ = await attempt(force: false, requested: false)
                continue
            }
            await wait(until: wake)
        }
    }

    /// Decides when to renew; records it for the status. Returns the renewal time and the
    /// time to wake up (earlier when renewalInfo must be fetched again).
    func plan() -> (renewal: Date, wake: Date) {
        let now = clock.now
        let (renewal, wake, log) = state.withLock { state -> (Date, Date, String?) in
            let renewal: Date
            let basis: String
            if let retryAt = state.retryAt, state.failures > 0 {
                renewal = retryAt
                basis = "retry \(state.failures) after a failure"
            } else if let current = state.current, needsNewOrder(state) == nil {
                if let choice = state.renewalInfoChoice {
                    renewal = choice
                    basis = "inside the CA's renewal window"
                } else {
                    renewal = current.lifetimeRenewal
                    basis = "one third of the lifetime remaining"
                }
            } else {
                renewal = now
                basis = needsNewOrder(state) ?? "no certificate"
            }
            state.nextRenewal = renewal
            state.renewalBasis = basis
            var wake = renewal
            if configuration.useRenewalInfo, state.current != nil, let check = state.renewalInfoCheck { wake = min(wake, check) }
            var line: String?
            if renewal > now, state.loggedPlan != renewal {
                state.loggedPlan = renewal
                line = "acme: certificate for \(names) expires \(state.current.map { Self.format($0.info.notAfter) } ?? "-"), next renewal \(Self.format(renewal)) (\(basis))"
            }
            return (renewal, wake, line)
        }
        if let log { self.log(log) }
        return (renewal, wake)
    }

    /// Why the current certificate can't simply be renewed on schedule, or nil.
    func needsNewOrder(_ state: State) -> String? {
        guard let current = state.current else { return "no certificate" }
        if !Set(configuration.names).isSubset(of: Set(current.info.names)) { return "the names changed" }
        if current.info.notAfter <= clock.now { return "the certificate expired" }
        return nil
    }

    var names: String { configuration.names.joined(separator: ",") }

    /// Fetches renewalInfo when a certificate is served and the last answer is stale.
    func refreshRenewalInfoIfDue() async {
        let now = clock.now
        let due = state.withLock { state -> Current? in
            guard let current = state.current, current.renewalID != nil, state.failures == 0 else { return nil }
            if let check = state.renewalInfoCheck, check > now { return nil }
            return current
        }
        guard let current = due else { return }
        do {
            guard let info = try await client.renewalInfo(for: current.chain[0]) else {
                // No renewalInfo in the directory: don't ask again for this certificate.
                state.withLock { $0.renewalInfoCheck = .distantFuture }
                return
            }
            let interval = Self.clamp(info.retryAfter ?? configuration.renewalInfoInterval, min: .seconds(60), max: .seconds(86_400))
            let line = state.withLock { state -> String? in
                state.renewalInfoCheck = now.addingTimeInterval(Self.seconds(interval))
                guard state.renewalInfo?.start != info.start || state.renewalInfo?.end != info.end else {
                    state.renewalInfo = info
                    return nil
                }
                state.renewalInfo = info
                let span = max(0, info.end.timeIntervalSince(info.start))
                let choice = info.start.addingTimeInterval(Double.random(in: 0 ... 1) * span)
                state.renewalInfoChoice = choice
                return "acme: renewal window for \(names) from the CA: \(Self.format(info.start)) to \(Self.format(info.end)); renewing at \(Self.format(choice))"
                    + (info.explanationURL.map { " (see \($0))" } ?? "")
            }
            if let line { log(line) }
        } catch {
            if Task.isCancelled { return }
            state.withLock { $0.renewalInfoCheck = now.addingTimeInterval(min(3600, Self.seconds(configuration.retryMax))) }
            log("acme: warning: renewalInfo for \(names) failed: \(error); using the certificate's lifetime meanwhile")
        }
    }

    /// One issuance attempt (or none, when not due and not forced).
    func attempt(force: Bool, requested: Bool) async -> Result<ACMECertificateStatus, any Error> {
        let now = clock.now
        let gate = state.withLock { state -> Result<(replaces: String?, renewing: Bool)?, any Error> in
            if let until = state.rateLimitedUntil, until > now, requested {
                return .failure(ACMECertificateManagerError.rateLimited(until: until))
            }
            if !force {
                let due: Bool
                if state.failures > 0, let retryAt = state.retryAt {
                    due = retryAt <= now
                } else if needsNewOrder(state) != nil {
                    due = true
                } else {
                    due = (state.renewalInfoChoice ?? state.current?.lifetimeRenewal ?? now) <= now
                }
                guard due else { return .success(nil) }
            }
            let renewing = state.current != nil
            return .success((state.useReplaces ? state.current?.renewalID : nil, renewing))
        }
        let plan: (replaces: String?, renewing: Bool)?
        switch gate {
        case .failure(let error): return .failure(error)
        case .success(let value): plan = value
        }
        guard let plan else { return .success(status) }

        log("acme: requesting a certificate for \(names) from \(configuration.directory)\(configuration.profile.map { " (profile \($0))" } ?? "")")
        do {
            if client.accountURL == nil {
                let account = try await client.register(contact: configuration.contact,
                                                        termsOfServiceAgreed: configuration.termsOfServiceAgreed,
                                                        externalAccountBinding: configuration.externalAccountBinding)
                log("acme: using account \(account.url)")
                try saveAccount(account.url)
            }
            // RFC 9773 §5: `replaces` only to a CA that offers renewalInfo, and only when ARI
            // is in use (`useRenewalInfo: false` opts out of RFC 9773 altogether).
            var replaces = configuration.useRenewalInfo ? plan.replaces : nil
            if replaces != nil, try await client.directory().renewalInfo == nil { replaces = nil }
            let key = try crypto.generateKey(.p256)
            let chain = try await client.issue(names: configuration.names, certificateKey: key, responder: responder,
                                               profile: configuration.profile, replaces: replaces)
            try install(key: key, chain: chain, renewed: plan.renewing)
            return .success(status)
        } catch {
            if Task.isCancelled { return .failure(CancellationError()) }
            recordFailure(error)
            return .failure(error)
        }
    }

    func saveAccount(_ url: String) throws {
        let metadata = state.withLock { state -> ACMEStoredMetadata in
            state.metadata.directory = configuration.directory.url
            state.metadata.accountURL = url
            return state.metadata
        }
        do { try stateDirectory.writeMetadata(metadata) } catch {
            log("acme: warning: cannot save the account URL: \(error)")
        }
    }

    /// Checks, persists and serves a new chain.
    func install(key: any ACMESigningKey, chain: ACMECertificateChain, renewed: Bool) throws {
        guard !chain.certificates.isEmpty else { throw ACMECertificateManagerError.badCertificate("empty chain") }
        let info: CertificateInfo
        do { info = try CertificateInfo(der: chain.leaf) } catch {
            throw ACMECertificateManagerError.badCertificate("leaf: \(error)")
        }
        guard info.subjectPublicKeyInfo == key.subjectPublicKeyInfo else {
            throw ACMECertificateManagerError.badCertificate("the leaf is not for the certificate key")
        }
        let identity: TLSIdentity
        do { identity = try crypto.makeTLSIdentity(key: key, chain: chain.certificates) } catch {
            throw ACMECertificateManagerError.badCertificate("\(error)")
        }
        let now = clock.now
        let metadata = state.withLock { state -> ACMEStoredMetadata in
            state.metadata.directory = configuration.directory.url
            state.metadata.accountURL = chain.accountURL
            state.metadata.names = configuration.names
            state.metadata.profile = configuration.profile
            state.metadata.certificateURL = chain.certificateURL
            state.metadata.issuedAt = now
            state.metadata.lastSuccess = now
            return state.metadata
        }
        // Key first: a crash between the two leaves a chain that does not match the key,
        // which loading rejects (and the next start issues again).
        do {
            try stateDirectory.writeKey(ACMEStateDirectory.certificateKeyFile, key)
            try stateDirectory.write(ACMEStateDirectory.certificateFile, Array(chain.pem.utf8))
            try stateDirectory.writeMetadata(metadata)
        } catch {
            log("acme: warning: cannot save the certificate: \(error); serving it from memory, the next start requests a new one")
        }
        identityStore.replace(with: identity)
        let current = Self.makeCurrent(key: key, chain: chain.certificates, info: info, configuration: configuration)
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.current = current
            state.failures = 0
            state.retryAt = nil
            state.rateLimitedUntil = nil
            state.useReplaces = true
            state.lastError = nil
            state.lastErrorAt = nil
            state.renewalInfo = nil
            state.renewalInfoChoice = nil
            state.renewalInfoCheck = nil
            defer { state.readyWaiters = [:] }
            return Array(state.readyWaiters.values)
        }
        log("acme: certificate for \(info.names.joined(separator: ",")) \(renewed ? "renewed" : "issued"), expires \(Self.format(info.notAfter)) (issuer \(info.issuer))")
        for waiter in waiters { waiter.resume() }
    }

    func recordFailure(_ error: any Error) {
        let now = clock.now
        let acmeError = error as? ACMEError
        let line = state.withLock { state -> String in
            state.failures += 1
            state.useReplaces = false   // a CA that rejects `replaces` gets an order without it next
            var delay = Self.seconds(configuration.retryBase) * pow(2, Double(min(state.failures - 1, 30)))
            delay = min(delay, Self.seconds(configuration.retryMax))
            delay *= Double.random(in: 1.0 ... 1.1)
            if let retryAfter = acmeError?.retryAfter {
                delay = max(delay, min(Self.seconds(retryAfter), Self.seconds(configuration.retryAfterMax)))
            }
            let retryAt = now.addingTimeInterval(delay)
            state.retryAt = retryAt
            if acmeError?.isRateLimited == true { state.rateLimitedUntil = retryAt }
            state.lastError = String(describing: error)
            state.lastErrorAt = now
            let keeping = state.current.map { "keeping the current certificate (expires \(Self.format($0.info.notAfter)))" }
                ?? "still serving the placeholder"
            return "acme: certificate for \(names) failed (attempt \(state.failures)): \(error); \(keeping); retrying at \(Self.format(retryAt))"
        }
        log(line)
    }

    /// Sleeps until `deadline` or a ``renewNow(force:)`` request, whichever comes first.
    func wait(until deadline: Date) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { [clock] in try? await clock.sleep(until: deadline) }
            group.addTask { [wakeup] in await wakeup.wait() }
            await group.next()
            group.cancelAll()
        }
    }

    func makeStatus(_ state: State) -> ACMECertificateStatus {
        let current = state.current
        return ACMECertificateStatus(
            names: configuration.names, directory: configuration.directory.url, profile: configuration.profile,
            stateDirectory: stateDirectory.path, isPlaceholder: current == nil,
            certificateNames: current?.info.names ?? [], issuer: current?.info.issuer,
            serial: current.map { $0.info.serial.map { String(format: "%02x", $0) }.joined() },
            notBefore: current?.info.notBefore, notAfter: current?.info.notAfter,
            nextRenewal: state.nextRenewal, renewalBasis: state.renewalBasis,
            renewalWindowStart: state.renewalInfo?.start, renewalWindowEnd: state.renewalInfo?.end,
            lastSuccess: state.metadata.lastSuccess, lastError: state.lastError, lastErrorAt: state.lastErrorAt,
            consecutiveFailures: state.failures)
    }

    // MARK: - Helpers

    struct Loaded {
        var key: any ACMESigningKey
        var chain: [[UInt8]]
        var info: CertificateInfo
    }

    /// The stored key and chain, if both exist and belong together.
    static func loadStored(_ directory: ACMEStateDirectory, crypto: any ACMECryptoBackend) throws -> Loaded? {
        guard let key = try directory.readSigningKey(ACMEStateDirectory.certificateKeyFile, backend: crypto),
              let pem = try directory.read(ACMEStateDirectory.certificateFile) else { return nil }
        let chain = try PEM.certificates(in: String(decoding: pem, as: UTF8.self))
        guard let leaf = chain.first else { throw ACMEStateError(path: directory.url(ACMEStateDirectory.certificateFile).path, reason: "no certificate") }
        let info = try CertificateInfo(der: leaf)
        guard info.subjectPublicKeyInfo == key.subjectPublicKeyInfo else {
            throw ACMEStateError(path: directory.url(ACMEStateDirectory.certificateFile).path, reason: "the certificate does not match \(ACMEStateDirectory.certificateKeyFile)")
        }
        return Loaded(key: key, chain: chain, info: info)
    }

    static func makeCurrent(key: any ACMESigningKey, chain: [[UInt8]], info: CertificateInfo,
                            configuration: Configuration) -> Current {
        let lifetime = max(0, info.notAfter.timeIntervalSince(info.notBefore))
        let jitter = Double.random(in: 0 ... 1) * configuration.jitterFraction * lifetime
        let renewal = info.notAfter.addingTimeInterval(-lifetime * configuration.renewalFraction - jitter)
        return Current(key: key, chain: chain, info: info, renewalID: ACMERenewalInfo.certificateID(of: info), lifetimeRenewal: renewal)
    }

    /// A self-signed certificate for `names`, valid 90 days, key in memory only.
    static func placeholderIdentity(names: [String], now: Date, crypto: any ACMECryptoBackend) throws -> TLSIdentity {
        let key = try crypto.generateKey(.p256)
        let der = try CertificateBuilder.make(subjectPublicKeyInfo: key.subjectPublicKeyInfo, names: names.map(SubjectAlternativeName.init),
                                              notBefore: now.addingTimeInterval(-60), notAfter: now.addingTimeInterval(90 * 86_400),
                                              issuerName: "PhotonHTTP placeholder", issuerKey: key)
        return try crypto.makeTLSIdentity(key: key, chain: [der])
    }

    static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    static func clamp(_ duration: Duration, min low: Duration, max high: Duration) -> Duration {
        Swift.min(Swift.max(duration, low), high)
    }

    /// `2027-03-02T12:00:00Z`.
    public static func format(_ date: Date) -> String {
        if date == .distantFuture { return "never" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// The default log: one line on stderr.
    public static let standardError: @Sendable (String) -> Void = { line in
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }
}

/// A one-slot wake-up signal for the renewal loop (low rate: one per ``renewNow(force:)``).
/// A signal with nobody waiting is kept for the next wait.
final class Wakeup: Sendable {
    struct State {
        var pending = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.pending = true
            return nil
        }
        waiter?.resume()
    }

    func wait() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumeNow = state.withLock { state -> Bool in
                    if state.pending || Task.isCancelled {
                        state.pending = false
                        return true
                    }
                    state.waiter = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        } onCancel: {
            state.withLock { state -> CheckedContinuation<Void, Never>? in
                defer { state.waiter = nil }
                return state.waiter
            }?.resume()
        }
    }
}
