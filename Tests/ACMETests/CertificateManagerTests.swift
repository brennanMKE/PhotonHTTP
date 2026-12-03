@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import NetworkTransport
import Synchronization
import Testing

/// A clock the tests move by hand. `sleep(until:)` suspends until ``advance(to:)`` passes the
/// deadline or the task is cancelled.
final class ManualClock: ACMEClock {
    struct Sleeper {
        var deadline: Date
        var continuation: CheckedContinuation<Void, any Error>
    }

    struct State {
        var now: Date
        var sleepers: [Int: Sleeper] = [:]
        var nextID = 0
    }

    let state: Mutex<State>

    init(now: Date = Date()) {
        state = Mutex(State(now: now))
    }

    var now: Date { state.withLock { $0.now } }

    func sleep(until deadline: Date) async throws {
        let id = state.withLock { state -> Int in
            state.nextID += 1
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let outcome = state.withLock { state -> Result<Void, any Error>? in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= state.now { return .success(()) }
                    state.sleepers[id] = Sleeper(deadline: deadline, continuation: continuation)
                    return nil
                }
                if let outcome { continuation.resume(with: outcome) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(to date: Date) {
        let due = state.withLock { state -> [Sleeper] in
            state.now = max(state.now, date)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers.removeValue(forKey: id) }
            return Array(due.values)
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    func advance(by seconds: TimeInterval) {
        advance(to: now.addingTimeInterval(seconds))
    }

    /// The earliest deadline someone sleeps until, if anyone sleeps.
    var sleepingUntil: Date? {
        state.withLock { $0.sleepers.values.map(\.deadline).min() }
    }
}

/// Polls `condition` every 2 ms for up to 10 s (real time).
func eventually(_ what: String = "condition", _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("timed out waiting for \(what)")
            throw TimeoutError()
        }
        try await Task.sleep(for: .milliseconds(2))
    }
}

final class LogLines: Sendable {
    let lines = Mutex<[String]>([])
}

/// A manager, its fake CA, manual clock, challenge store and a temporary state directory.
struct ManagerHarness {
    let clock: ManualClock
    let ca: FakeACMEServer
    let challenges = HTTP01ChallengeStore()
    let directory: String
    let logs = LogLines()
    let names = ["a.example", "b.example"]

    init(faults: FakeACMEServer.Faults = FakeACMEServer.Faults(), directory: String? = nil, clock: ManualClock = ManualClock()) throws {
        var faults = faults
        faults.issueForCSR = true
        faults.pendingPolls = 0
        faults.processingPolls = 0
        self.clock = clock
        self.directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("acme-manager-\(UUID().uuidString)").appendingPathComponent("state").path
        let challenges = challenges
        ca = try FakeACMEServer(faults: faults, now: { [clock] in clock.now },
                                fetch: { _, token in challenges.keyAuthorization(for: token) })
    }

    func configuration(_ edit: (inout ACMECertificateManager.Configuration) -> Void = { _ in }) -> ACMECertificateManager.Configuration {
        var configuration = ACMECertificateManager.Configuration(names: names, directory: ACMEDirectoryURL(FakeACMEServer.base + "/directory"),
                                                                 stateDirectory: directory)
        configuration.termsOfServiceAgreed = true
        configuration.contact = ["mailto:ops@a.example"]
        configuration.clientOptions.pollInterval = .milliseconds(1)
        edit(&configuration)
        return configuration
    }

    func manager(_ edit: (inout ACMECertificateManager.Configuration) -> Void = { _ in }) throws -> ACMECertificateManager {
        let logs = logs
        return try ACMECertificateManager(configuration: configuration(edit), responder: challenges, transport: ca, clock: clock,
                                          log: { line in logs.lines.withLock { $0.append(line) } })
    }

    var log: [String] { logs.lines.withLock { $0 } }

    /// Runs `body` while the manager's loop runs, then stops the loop.
    func running<T: Sendable>(_ manager: ACMECertificateManager, _ body: () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await manager.run() }
            defer { group.cancelAll() }
            return try await body()
        }
    }

    /// Waits until the loop sleeps (idle) and returns the deadline.
    func idle() async throws -> Date {
        try await eventually("the renewal loop to sleep") { clock.sleepingUntil != nil }
        return clock.sleepingUntil!
    }

    func cleanUp() {
        try? FileManager.default.removeItem(atPath: URL(fileURLWithPath: directory).deletingLastPathComponent().path)
    }
}

@Suite(.timeLimit(.minutes(1))) struct CertificateManagerTests {
    @Test func firstIssuanceFromEmptyState() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        #expect(manager.status.isPlaceholder)
        let placeholder = manager.identityStore.identity.certificateDER
        #expect(try CertificateInfo(der: placeholder).issuer == "PhotonHTTP placeholder")

        try await h.running(manager) {
            await manager.certificateReady()
            let status = manager.status
            #expect(!status.isPlaceholder)
            #expect(status.certificateNames == h.names)
            #expect(status.issuer == "Fake ACME Intermediate")
            #expect(status.lastSuccess == h.clock.now)
            #expect(status.lastError == nil)
            let served = manager.identityStore.identity.certificateDER
            #expect(served != placeholder)
            // What is served is what is stored.
            let pem = try #require(try ACMEStateDirectory(path: h.directory).read(ACMEStateDirectory.certificateFile))
            let chain = try PEM.certificates(in: String(decoding: pem, as: UTF8.self))
            #expect(chain == [served, h.ca.intermediate])
            let metadata = try #require(try ACMEStateDirectory(path: h.directory).readMetadata())
            #expect(metadata.accountURL?.hasPrefix(FakeACMEServer.base + "/acct/") == true)
            #expect(metadata.names == h.names)
            // The loop then sleeps until the planned renewal.
            let wake = try await h.idle()
            #expect(wake == manager.status.nextRenewal)
        }
        #expect(h.ca.newOrderCount == 1)
        #expect(h.log.contains { $0.hasPrefix("acme: certificate for a.example,b.example issued, expires ") })
        #expect(h.challenges.tokens.isEmpty)
    }

    @Test func restartPicksUpStoredStateAndDoesNotReissue() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let first = try h.manager()
        let issued = try await h.running(first) {
            await first.certificateReady()
            _ = try await h.idle()
            return first.identityStore.identity.certificateDER
        }
        let requests = h.ca.log.count

        let second = try h.manager()
        #expect(!second.status.isPlaceholder)
        #expect(second.identityStore.identity.certificateDER == issued)
        try await h.running(second) {
            await second.certificateReady()
            _ = try await h.idle()
        }
        // No new order, no new account: only nothing (the directory is fetched lazily).
        #expect(h.ca.newOrderCount == 1)
        #expect(!h.ca.log.dropFirst(requests).contains { $0.hasPrefix("POST") })
        #expect(h.log.contains { $0.hasPrefix("acme: serving the stored certificate for a.example,b.example") })

        // Different names: the stored certificate no longer covers them, so a new one is ordered.
        let third = try h.manager { $0.names = ["a.example", "c.example"] }
        #expect(third.status.isPlaceholder)
        try await h.running(third) { await third.certificateReady() }
        #expect(third.status.certificateNames == ["a.example", "c.example"])
        #expect(h.ca.newOrderCount == 2)
    }

    @Test func renewsAtOneThirdOfTheLifetimeRemaining() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        try await h.running(manager) {
            await manager.certificateReady()
            let wake = try await h.idle()
            let status = manager.status
            let notBefore = try #require(status.notBefore), notAfter = try #require(status.notAfter)
            let lifetime = notAfter.timeIntervalSince(notBefore)
            let renewal = try #require(status.nextRenewal)
            #expect(wake == renewal)
            #expect(renewal <= notAfter.addingTimeInterval(-lifetime / 3))
            #expect(renewal >= notAfter.addingTimeInterval(-lifetime / 3 - 0.02 * lifetime - 1))
            #expect(status.renewalBasis == "one third of the lifetime remaining")
            let serial = status.serial

            h.clock.advance(to: renewal.addingTimeInterval(-1))
            try await Task.sleep(for: .milliseconds(50))
            #expect(h.ca.newOrderCount == 1)

            h.clock.advance(to: renewal)
            try await eventually("renewal") { manager.status.serial != serial }
            #expect(h.ca.newOrderCount == 2)
            // Issued at the renewal time (certificates have whole seconds).
            #expect(abs(manager.status.notBefore!.timeIntervalSince(renewal)) < 1)
            // No renewalInfo in the directory: no `replaces`.
            #expect(h.ca.state.withLock { $0.newOrders.last }?.contains("replaces") == false)
        }
        #expect(h.log.contains { $0.hasPrefix("acme: certificate for a.example,b.example renewed, expires ") })
    }

    @Test func honoursTheRenewalInfoWindow() async throws {
        var faults = FakeACMEServer.Faults()
        faults.renewalWindow = 0.40 ... 0.45   // well before the one-third rule (~0.65)
        faults.renewalInfoRetryAfter = 3600
        let h = try ManagerHarness(faults: faults)
        defer { h.cleanUp() }
        let manager = try h.manager()
        try await h.running(manager) {
            await manager.certificateReady()
            let first = manager.status
            let oldID = try #require(ACMERenewalInfo.certificateID(of: manager.identityStore.identity.certificateDER))
            let wake = try await h.idle()
            let status = manager.status
            let notBefore = try #require(first.notBefore), lifetime = try #require(first.notAfter).timeIntervalSince(notBefore)
            let start = notBefore.addingTimeInterval(lifetime * 0.40), end = notBefore.addingTimeInterval(lifetime * 0.45)
            #expect(status.renewalWindowStart == start)
            #expect(status.renewalWindowEnd == end)
            let renewal = try #require(status.nextRenewal)
            #expect(renewal >= start && renewal <= end)
            #expect(status.renewalBasis == "inside the CA's renewal window")
            // It wakes for the next renewalInfo check (Retry-After 3600) before the renewal.
            #expect(wake == min(renewal, h.clock.now.addingTimeInterval(3600)))
            #expect(h.ca.state.withLock { $0.renewalInfoRequests } == [oldID])

            // Step through the hourly checks to the chosen time.
            while manager.status.serial == first.serial {
                let next = try await h.idle()
                h.clock.advance(to: next)
                try await eventually("the loop to move on") {
                    (h.clock.sleepingUntil.map { $0 > next } ?? false) || manager.status.serial != first.serial
                }
            }
            #expect(manager.status.notBefore! >= start.addingTimeInterval(-1))   // whole seconds
            #expect(manager.status.notBefore! <= end)
            // The renewal order names the certificate it replaces.
            #expect(h.ca.state.withLock { $0.newOrders.last }?.contains(#""replaces":"\#(oldID)""#) == true)
        }
        #expect(h.log.contains { $0.contains("renewal window for a.example,b.example from the CA") })
    }

    @Test func failureKeepsTheOldCertificateAndBacksOff() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        try await h.running(manager) {
            await manager.certificateReady()
            _ = try await h.idle()
            let served = manager.identityStore.identity.certificateDER
            h.ca.state.withLock { $0.faults.failNewOrder = 2 }

            await #expect(throws: ACMEError.self) { try await manager.renewNow(force: true) }
            #expect(manager.identityStore.identity.certificateDER == served)
            var status = manager.status
            #expect(status.consecutiveFailures == 1)
            #expect(status.lastError?.contains("serverInternal") == true)
            let firstRetry = try #require(status.nextRenewal)
            let delay1 = firstRetry.timeIntervalSince(h.clock.now)
            #expect(delay1 >= 60 && delay1 <= 66)
            #expect(try await h.idle() == firstRetry)

            h.clock.advance(to: firstRetry)
            try await eventually("second failure") { manager.status.consecutiveFailures == 2 }
            status = manager.status
            let delay2 = try #require(status.nextRenewal).timeIntervalSince(h.clock.now)
            #expect(delay2 >= 120 && delay2 <= 132)
            #expect(manager.identityStore.identity.certificateDER == served)

            h.clock.advance(to: status.nextRenewal!)
            try await eventually("recovery") { manager.status.consecutiveFailures == 0 }
            #expect(manager.identityStore.identity.certificateDER != served)
            #expect(manager.status.lastError == nil)
        }
        #expect(h.ca.newOrderCount == 4)
        #expect(h.log.contains { $0.contains("failed (attempt 1)") && $0.contains("keeping the current certificate") })
    }

    @Test func rateLimitedHonoursRetryAfter() async throws {
        var faults = FakeACMEServer.Faults()
        faults.rateLimitNewOrder = 3600
        let h = try ManagerHarness(faults: faults)
        defer { h.cleanUp() }
        let manager = try h.manager()
        try await h.running(manager) {
            let wake = try await h.idle()
            let start = h.clock.now
            #expect(wake == start.addingTimeInterval(3600))
            #expect(manager.status.isPlaceholder)
            #expect(manager.status.lastError?.contains("rateLimited") == true)
            // Neither a forced renewal nor the loop asks again before Retry-After.
            await #expect(throws: ACMECertificateManagerError.rateLimited(until: wake)) { try await manager.renewNow(force: true) }
            h.clock.advance(by: 1800)
            try await Task.sleep(for: .milliseconds(50))
            #expect(h.ca.newOrderCount == 1)

            h.ca.state.withLock { $0.faults.rateLimitNewOrder = nil }
            h.clock.advance(to: wake)
            await manager.certificateReady()
            #expect(h.ca.newOrderCount == 2)
        }
    }

    @Test func renewNowWithoutForceOnlyRenewsWhenDue() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        await #expect(throws: ACMECertificateManagerError.notRunning) { try await manager.renewNow() }
        try await h.running(manager) {
            await manager.certificateReady()
            _ = try await h.idle()
            let serial = manager.status.serial
            #expect(try await manager.renewNow().serial == serial)
            #expect(h.ca.newOrderCount == 1)
            #expect(try await manager.renewNow(force: true).serial != serial)
            #expect(h.ca.newOrderCount == 2)
        }
    }

    @Test func profileIsSentInNewOrder() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager { $0.profile = "shortlived" }
        try await h.running(manager) { await manager.certificateReady() }
        #expect(h.ca.state.withLock { $0.newOrders.first }?.contains(#""profile":"shortlived""#) == true)
    }

    @Test func newHandshakeSeesTheSwappedIdentity() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        let tls = TLSConfiguration(identityStore: manager.identityStore)
        let placeholder = manager.identityStore.identity.certificateDER
        #expect(try await handshake(tls: tls, expectedLeaf: placeholder) == [placeholder])
        try await h.running(manager) { await manager.certificateReady() }
        let leaf = manager.identityStore.identity.certificateDER
        #expect(leaf != placeholder)
        #expect(try await handshake(tls: tls, expectedLeaf: leaf) == [leaf, h.ca.intermediate])
    }

    @Test func stateFilesArePrivate() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        try await h.running(manager) { await manager.certificateReady() }
        func mode(_ path: String) throws -> Int {
            try #require(FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int)
        }
        #expect(try mode(h.directory) == 0o700)
        let files = try FileManager.default.contentsOfDirectory(atPath: h.directory).sorted()
        #expect(files == [ACMEStateDirectory.accountKeyFile, ACMEStateDirectory.certificateFile,
                          ACMEStateDirectory.certificateKeyFile, ACMEStateDirectory.metadataFile].sorted())
        for file in files {
            #expect(try mode(h.directory + "/" + file) == 0o600, "\(file)")
        }
        // A wider folder is tightened at the next start.
        chmod(h.directory, 0o755)
        _ = try h.manager()
        #expect(try mode(h.directory) == 0o700)
    }

    @Test func mismatchedStoredKeyFallsBackToThePlaceholder() async throws {
        let h = try ManagerHarness()
        defer { h.cleanUp() }
        let manager = try h.manager()
        try await h.running(manager) { await manager.certificateReady() }
        try ACMEStateDirectory(path: h.directory).writeKey(ACMEStateDirectory.certificateKeyFile, P256.Signing.PrivateKey())
        let restarted = try h.manager()
        #expect(restarted.status.isPlaceholder)
        #expect(h.log.contains { $0.contains("cannot use the stored certificate") })
    }
}

@Suite struct RenewalInfoTests {
    /// RFC 9773 §4.1 example: AKI 69:88:5B:6B:87:46:40:41:E1:B3:7B:84:7B:A0:AE:2C:DE:01:C8:D4,
    /// serial 00:87:65:43:21.
    @Test func certificateIDMatchesTheRFCExample() throws {
        let (_, der) = try Fixtures.selfSigned()
        var info = try CertificateInfo(der: der)
        #expect(info.authorityKeyIdentifier == nil)
        #expect(ACMERenewalInfo.certificateID(of: info) == nil)
        info.authorityKeyIdentifier = [0x69, 0x88, 0x5B, 0x6B, 0x87, 0x46, 0x40, 0x41, 0xE1, 0xB3,
                                       0x7B, 0x84, 0x7B, 0xA0, 0xAE, 0x2C, 0xDE, 0x01, 0xC8, 0xD4]
        info.serial = [0x00, 0x87, 0x65, 0x43, 0x21]
        #expect(ACMERenewalInfo.certificateID(of: info) == "aYhba4dGQEHhs3uEe6CuLN4ByNQ.AIdlQyE")
    }

    @Test func authorityKeyIdentifierAndIssuerAreRead() throws {
        let caKey = P256.Signing.PrivateKey(), key = P256.Signing.PrivateKey()
        let aki: [UInt8] = Array(0..<20)
        let der = try CertificateBuilder.make(subjectKey: key.publicKey, names: [.dns("x.example"), SubjectAlternativeName("192.0.2.1")],
                                              notBefore: Date(), notAfter: Date().addingTimeInterval(86_400),
                                              issuerName: "Test CA", issuerKey: caKey, authorityKeyIdentifier: aki)
        let info = try CertificateInfo(der: der)
        #expect(info.authorityKeyIdentifier == aki)
        #expect(info.issuer == "Test CA")
        #expect(info.names == ["x.example", "192.0.2.1"])
    }

    @Test func parsesSuggestedWindows() {
        let info = ACMERenewalInfo.parse(Array(#"{"suggestedWindow":{"start":"2027-01-02T04:00:00Z","end":"2027-01-03T04:00:00.5Z"},"explanationURL":"https://ca.example/why"}"#.utf8),
                                         retryAfter: .seconds(21_600))
        #expect(info?.start == Date(timeIntervalSince1970: 1_798_862_400))
        #expect(info?.end == Date(timeIntervalSince1970: 1_798_948_800.5))
        #expect(info?.explanationURL == "https://ca.example/why")
        #expect(ACMERenewalInfo.parse(Array(#"{"suggestedWindow":{"start":"2027-01-03T04:00:00Z","end":"2027-01-02T04:00:00Z"}}"#.utf8), retryAfter: nil) == nil)
        #expect(ACMERenewalInfo.parse(Array("{}".utf8), retryAfter: nil) == nil)
    }
}
