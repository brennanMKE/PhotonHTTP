#if canImport(ACME) // M18 ACME client: Apple platforms only until M19 #0159
import ACME
import ConfigFile
import Foundation
import HTTPCore
import NetworkTransport
import Synchronization

/// `tls.acme` in the running server (#0152): the certificate manager (#0151) as a server
/// component, the challenge store its HTTP-01 answers come from (#0150), and the identity
/// store the HTTPS and HTTP/3 listeners read.
///
/// - A reload or restart whose `tls.acme` changes the names, the CA or the account replaces
///   the manager: the old renewal loop is cancelled, a new one starts on the same identity
///   store and orders a certificate when the stored one does not cover the names. The current
///   certificate keeps serving meanwhile.
/// - `photon cert renew` (SIGUSR1) runs ``ACMECertificateManager/renewNow(force:)``.
/// - Every manager log line also refreshes the certificate in the status file.
///
/// Lifetimes are children of ``run(server:)``; no unstructured tasks.
final class ACMEService: ServerComponent {
    /// What makes a different manager: everything but `startup` and `redirectHTTP`.
    struct Key: Equatable {
        var names: [String]
        var acme: ServerSettings.ACMESettings
        var anchors: [[UInt8]]
        var baseDirectory: String
    }

    struct Generation: Sendable {
        var manager: ACMECertificateManager?
        var key: Key?
    }

    /// A prepared replacement: applied by ``commit(_:)`` once the rest of a reload succeeded.
    struct Change: Sendable {
        fileprivate var generation: Generation
    }

    let challenges = HTTP01ChallengeStore()
    let identityStore: TLSIdentityStore
    let environment: [String: String]
    let shared: Shared
    let changes = ChangeSignal()
    let renewals: AsyncStream<Bool>
    let renewalRequests: AsyncStream<Bool>.Continuation
    /// The first manager's startup policy asked to hold HTTPS back until a certificate exists.
    let defersTLS: Bool

    /// The current generation and the callbacks, shared with the managers' log closures.
    final class Shared: Sendable {
        let generation: Mutex<Generation>
        let hooks = Mutex<Hooks>(Hooks())

        struct Hooks {
            var certificate: (@Sendable (ServerStatus.Certificate?) -> Void)?
            var request: (@Sendable (ServerStatus.CertificateRequest) -> Void)?
            var ready: (@Sendable () -> Void)?
        }

        init(_ generation: Generation) {
            self.generation = Mutex(generation)
        }

        var manager: ACMECertificateManager? { generation.withLock { $0.manager } }

        /// Writes the current manager's status to the status file.
        func refresh() {
            let status = manager?.status
            hooks.withLock { $0.certificate }?(status.map(ServerStatus.Certificate.init))
        }

        /// The managers' log: stderr, then the status file.
        func log(_ line: String) {
            printError("\(ServerMain.name): \(line)")
            refresh()
        }
    }

    /// `nil` without `tls.acme`. Loads the state directory (no network) and serves the stored
    /// certificate or a placeholder, or holds HTTPS back (`startup: "wait"`).
    static func make(_ settings: ServerSettings, environment: [String: String]) throws(ConfigFileError) -> ACMEService? {
        guard settings.tls?.acme != nil else { return nil }
        return try ACMEService(settings, environment: environment)
    }

    private init(_ settings: ServerSettings, environment: [String: String]) throws(ConfigFileError) {
        self.environment = environment
        let shared = Shared(Generation())
        self.shared = shared
        (renewals, renewalRequests) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(4))
        let challenges = self.challenges
        let (manager, key) = try Self.makeManager(settings, environment: environment, challenges: challenges,
                                                  identityStore: nil, shared: shared)
        identityStore = manager.identityStore
        defersTLS = settings.tls?.acme?.startup == .wait && manager.status.isPlaceholder
        shared.generation.withLock { $0 = Generation(manager: manager, key: key) }
        let names = key.names.joined(separator: ",")
        printError("\(ServerMain.name): acme: certificate for \(names) from \(key.acme.directoryURL), state in \(manager.stateDirectory.path)")
        if defersTLS {
            printError("\(ServerMain.name): acme: startup \"wait\": HTTPS starts once the certificate is issued")
        }
    }

    static func key(_ settings: ServerSettings) throws(ConfigFileError) -> Key? {
        guard var acme = settings.tls?.acme else { return nil }
        acme.startup = .placeholder
        acme.redirectHTTP = nil
        return Key(names: settings.acmeNames, acme: acme, anchors: try settings.acmeTrustAnchors(),
                   baseDirectory: settings.baseDirectory)
    }

    static func makeManager(_ settings: ServerSettings, environment: [String: String], challenges: HTTP01ChallengeStore,
                            identityStore: TLSIdentityStore?, shared: Shared) throws(ConfigFileError)
        -> (ACMECertificateManager, Key) {
        guard let configuration = try settings.acmeConfiguration(environment: environment),
              let key = try key(settings) else {
            throw ConfigFileError(key: "tls.acme", "\"tls.acme\" is not set")
        }
        let transport = URLSessionACMETransport(anchors: key.anchors)
        do {
            let manager = try ACMECertificateManager(configuration: configuration, responder: challenges, transport: transport,
                                                     identityStore: identityStore, log: { shared.log($0) })
            return (manager, key)
        } catch {
            throw ConfigFileError(key: "tls.acme.stateDirectory",
                                  "\"tls.acme.stateDirectory\": cannot use \(configuration.stateDirectory): \(error)")
        }
    }

    // MARK: Status file and control

    /// Connects the status file (certificate lines and `cert renew` outcomes) and the action
    /// run once the first certificate is ready (the deferred HTTPS start).
    func connect(certificate: @escaping @Sendable (ServerStatus.Certificate?) -> Void,
                 request: @escaping @Sendable (ServerStatus.CertificateRequest) -> Void,
                 ready: (@Sendable () -> Void)?) {
        shared.hooks.withLock { $0 = Shared.Hooks(certificate: certificate, request: request, ready: ready) }
        shared.refresh()
    }

    var status: ACMECertificateStatus? { shared.manager?.status }

    /// SIGUSR1 (`photon cert renew`): asks the renewal child to renew. Never blocks.
    func requestRenewal(force: Bool) {
        renewalRequests.yield(force)
    }

    // MARK: Reload and restart

    /// The manager `next` needs: unchanged (`nil`), a new one on the same identity store, or
    /// none (`tls.acme` removed by a restart). Throws when the new one cannot be made, so the
    /// reload fails whole and the running manager stays.
    func prepare(_ next: ServerSettings) throws(ConfigFileError) -> Change? {
        let key = try Self.key(next)
        let current = shared.generation.withLock { $0.key }
        guard key != current else { return nil }
        guard key != nil else { return Change(generation: Generation()) }
        let (manager, newKey) = try Self.makeManager(next, environment: environment, challenges: challenges,
                                                     identityStore: identityStore, shared: shared)
        return Change(generation: Generation(manager: manager, key: newKey))
    }

    /// Makes a prepared change current: the old renewal loop is cancelled and the new one runs.
    func commit(_ change: Change?) {
        guard let change else { return }
        let names = change.generation.key?.names.joined(separator: ",")
        shared.generation.withLock { $0 = change.generation }
        printError("\(ServerMain.name): acme: \(names.map { "the certificate configuration changed; managing \($0)" } ?? "tls.acme removed; no longer managing a certificate")")
        changes.signal()
        shared.refresh()
    }

    // MARK: Component

    func run(server: ServerHandle) async throws {
        await withDiscardingTaskGroup { group in
            group.addTask { await self.runManagers() }
            group.addTask { await self.answerRenewals() }
            if defersTLS, let first = shared.manager {
                group.addTask {
                    await first.certificateReady()
                    guard !Task.isCancelled else { return }
                    self.shared.hooks.withLock { $0.ready }?()
                }
            }
        }
    }

    /// Runs the current manager's renewal loop; when ``commit(_:)`` replaces it, cancels it and
    /// runs the next. Ends when the server cancels the component.
    func runManagers() async {
        while !Task.isCancelled {
            let manager = shared.manager
            let replaced = await withTaskGroup(of: Bool.self) { group in
                if let manager {
                    group.addTask {
                        try? await manager.run()
                        return false
                    }
                }
                group.addTask { await self.changes.wait() }
                var replaced = false
                for await result in group where result {
                    replaced = true
                    break
                }
                group.cancelAll()
                return replaced
            }
            if !replaced { return }
        }
    }

    /// Answers `photon cert renew` requests one at a time.
    func answerRenewals() async {
        for await force in renewals {
            guard let manager = shared.manager else {
                record(force: force, .failed, "tls.acme is not configured")
                continue
            }
            let before = manager.status
            do {
                let after = try await manager.renewNow(force: force)
                if after.serial != before.serial || after.isPlaceholder != before.isPlaceholder {
                    record(force: force, .renewed, "certificate for \(after.certificateNames.joined(separator: ",")) \(before.isPlaceholder ? "issued" : "renewed"), expires \(after.notAfter.map(ACMECertificateManager.format) ?? "?")")
                } else {
                    record(force: force, .notDue, "not due: next renewal \(after.nextRenewal.map(ACMECertificateManager.format) ?? "?")\(after.renewalBasis.map { " (\($0))" } ?? ""); use --force to renew now")
                }
            } catch is CancellationError {
                if Task.isCancelled { return }
                record(force: force, .failed, "the certificate configuration changed during the request; try again")
            } catch {
                record(force: force, .failed, "\(error)")
            }
        }
    }

    func record(force: Bool, _ result: ServerStatus.CertificateRequest.Result, _ message: String) {
        printError("\(ServerMain.name): acme: cert renew\(force ? " --force" : ""): \(message)")
        shared.hooks.withLock { $0.request }?(ServerStatus.CertificateRequest(time: Date(), force: force, result: result, message: message))
        shared.refresh()
    }
}

/// A one-slot "the manager changed" signal (low rate: one per reload that changes
/// `tls.acme`). A signal with nobody waiting is kept for the next wait.
final class ChangeSignal: Sendable {
    struct State {
        var pending = false
        var waiter: CheckedContinuation<Bool, Never>?
    }

    let state = Mutex(State())

    func signal() {
        let waiter = state.withLock { state -> CheckedContinuation<Bool, Never>? in
            if let waiter = state.waiter {
                state.waiter = nil
                return waiter
            }
            state.pending = true
            return nil
        }
        waiter?.resume(returning: true)
    }

    /// True on a signal, false when cancelled.
    func wait() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let result = state.withLock { state -> Bool? in
                    if state.pending {
                        state.pending = false
                        return true
                    }
                    if Task.isCancelled { return false }
                    state.waiter = continuation
                    return nil
                }
                if let result { continuation.resume(returning: result) }
            }
        } onCancel: {
            state.withLock { state -> CheckedContinuation<Bool, Never>? in
                defer { state.waiter = nil }
                return state.waiter
            }?.resume(returning: false)
        }
    }
}
#else
import ConfigFile
import HTTPCore
import NetworkTransport

/// No ACME client off Apple platforms yet (M19 #0159): `tls.acme` is rejected at startup with
/// the rest of TLS, so no value of this type ever exists. It keeps `Restart` and
/// `ServerMain` free of platform conditions.
enum ACMEService: ServerComponent {
    enum Change: Sendable {}

    /// `nil` without `tls.acme`; with it, the error that says it is not available here.
    static func make(_ settings: ServerSettings, environment: [String: String]) throws(ConfigFileError) -> ACMEService? {
        guard settings.tls?.acme != nil else { return nil }
        throw ConfigFileError(key: "tls.acme", "\"tls.acme\" is not available in the Linux build yet (M19 #0159)")
    }

    var identityStore: TLSIdentityStore { switch self {} }
    var defersTLS: Bool { switch self {} }

    func run(server: ServerHandle) async throws { switch self {} }
    func connect(certificate: @escaping @Sendable (ServerStatus.Certificate?) -> Void,
                 request: @escaping @Sendable (ServerStatus.CertificateRequest) -> Void,
                 ready: (@Sendable () -> Void)?) { switch self {} }
    var status: ServerStatus.Certificate? { switch self {} }
    func requestRenewal(force: Bool) { switch self {} }
    func prepare(_ next: ServerSettings) throws(ConfigFileError) -> Change? { switch self {} }
    func commit(_ change: Change?) { switch self {} }
}
#endif
