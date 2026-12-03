@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Testing

/// A scripted CA for driving ``ACMEOrderFlow`` in memory: answers each request the way an RFC
/// 8555 server would, with knobs and per-purpose overrides for the error paths. Pure, no I/O.
final class ScriptedCA {
    static let base = "https://ca.test"
    static let directoryJSON = #"{"newNonce":"https://ca.test/nonce","newAccount":"https://ca.test/acct","newOrder":"https://ca.test/order","revokeCert":"https://ca.test/revoke","meta":{"termsOfService":"https://ca.test/tos"}}"#

    var names = ["a.example", "b.example"]
    /// Polls that see `pending` before an authorization turns valid.
    var authorizationPendingPolls = 1
    /// Polls that see `processing` after finalize.
    var processingPolls = 1
    var retryAfter: String? = "3"
    var nonceCounter = 0
    var finalized = false
    var authorizationPolls: [String: Int] = [:]
    var orderPolls = 0
    /// Return a response to replace the default for a request, or nil for the default.
    var override: (ACMEOrderFlow.Request) -> ACMEHTTPResponse? = { _ in nil }

    func nextNonce() -> String {
        nonceCounter += 1
        return "nonce-\(nonceCounter)"
    }

    static func token(_ index: Int) -> String { "token-\(index)" }

    func authorizationJSON(_ index: Int, status: String, challengeError: String? = nil) -> String {
        let error = challengeError.map { #","error":\#($0)"# } ?? ""
        return #"{"identifier":{"type":"dns","value":"\#(names[index])"},"status":"\#(status)","challenges":[{"type":"http-01","url":"\#(Self.base)/chall/\#(index)","status":"\#(status == "invalid" ? "invalid" : "pending")","token":"\#(Self.token(index))"\#(error)},{"type":"dns-01","url":"\#(Self.base)/chall-dns/\#(index)","status":"pending","token":"dns-\#(index)"}]}"#
    }

    func orderJSON(status: String, error: String? = nil) -> String {
        let identifiers = names.map { #"{"type":"dns","value":"\#($0)"}"# }.joined(separator: ",")
        let authorizations = names.indices.map { #""\#(Self.base)/authz/\#($0)""# }.joined(separator: ",")
        let certificate = status == "valid" ? #","certificate":"\#(Self.base)/cert/1""# : ""
        let problem = error.map { #","error":\#($0)"# } ?? ""
        return #"{"status":"\#(status)","identifiers":[\#(identifiers)],"authorizations":[\#(authorizations)],"finalize":"\#(Self.base)/finalize/1"\#(certificate)\#(problem)}"#
    }

    func response(_ json: String, status: Int = 200, headers: [String: String] = [:]) -> ACMEHTTPResponse {
        var all = headers
        all["Replay-Nonce"] = all["Replay-Nonce"] ?? nextNonce()
        all["Content-Type"] = all["Content-Type"] ?? "application/json"
        return ACMEHTTPResponse(status: status, headers: all, body: Array(json.utf8))
    }

    static func problem(_ type: String, status: Int, detail: String = "x", extra: String = "") -> String {
        #"{"type":"urn:ietf:params:acme:error:\#(type)","detail":"\#(detail)","status":\#(status)\#(extra)}"#
    }

    func respond(_ request: ACMEOrderFlow.Request) -> ACMEHTTPResponse {
        if let replaced = override(request) { return replaced }
        let path = String(request.url.dropFirst(Self.base.count))
        switch request.purpose {
        case .directory: return response(Self.directoryJSON, headers: ["Replay-Nonce": ""])   // GETs carry no nonce here
        case .newNonce: return response("")
        case .newAccount: return response(#"{"status":"valid","contact":["mailto:ops@a.example"]}"#, status: 201, headers: ["Location": "\(Self.base)/acct/1"])
        case .newOrder: return response(orderJSON(status: "pending"), status: 201, headers: ["Location": "\(Self.base)/order/1"])
        case .authorization:
            let index = Int(path.split(separator: "/").last!)!
            guard let polls = authorizationPolls[path] else {
                authorizationPolls[path] = 0
                return response(authorizationJSON(index, status: "pending"))
            }
            authorizationPolls[path] = polls + 1
            if polls < authorizationPendingPolls {
                return response(authorizationJSON(index, status: "pending"), headers: retryAfter.map { ["Retry-After": $0] } ?? [:])
            }
            return response(authorizationJSON(index, status: "valid"))
        case .challenge: return response(#"{"type":"http-01","url":"\#(request.url)","status":"processing","token":"t"}"#)
        case .finalize:
            finalized = true
            return response(orderJSON(status: processingPolls > 0 ? "processing" : "valid"), headers: retryAfter.map { ["Retry-After": $0] } ?? [:])
        case .order:
            guard finalized else { return response(orderJSON(status: "ready")) }
            orderPolls += 1
            return response(orderJSON(status: orderPolls < processingPolls ? "processing" : "valid"))
        case .certificate:
            return ACMEHTTPResponse(status: 200, headers: ["Content-Type": "application/pem-certificate-chain", "Replay-Nonce": nextNonce()],
                                    body: Array(Self.chainPEM.utf8))
        }
    }

    static let chainPEM: String = {
        let (_, chain, _) = try! Fixtures.issuedChain()
        return chain.map { PEM.encode(label: "CERTIFICATE", der: $0) }.joined()
    }()
}

/// Runs a flow to its terminal action, answering every action, and records the trace.
func drive(_ flow: inout ACMEOrderFlow, _ ca: ScriptedCA, presentFails: Int? = nil, limit: Int = 200) -> [ACMEOrderFlow.Action] {
    var trace: [ACMEOrderFlow.Action] = []
    var action = flow.handle(.start)
    var presented = 0
    for _ in 0..<limit {
        trace.append(action)
        switch action {
        case .send(let request): action = flow.handle(.response(ca.respond(request)))
        case .present:
            if presented == presentFails {
                action = flow.handle(.failure(.challengeResponder("boom")))
            } else {
                presented += 1
                action = flow.handle(.presented)
            }
        case .cleanUp: action = flow.handle(.cleanedUp)
        case .wait: action = flow.handle(.waited)
        case .finished, .failed: return trace
        }
    }
    Issue.record("flow did not terminate")
    return trace
}

extension ACMEOrderFlow.Action {
    var request: ACMEOrderFlow.Request? { if case .send(let r) = self { r } else { nil } }
    var error: ACMEError? { if case .failed(let e) = self { e } else { nil } }
    var outcome: ACMEOrderFlow.Outcome? { if case .finished(let o) = self { o } else { nil } }
    var cleanedToken: String? { if case .cleanUp(let c) = self { c.token } else { nil } }
}

@Suite struct ACMEOrderFlowTests {
    static let accountKey = P256.Signing.PrivateKey()
    static var jwk: JWK { JWK(accountKey.publicKey) }

    static func configuration(account: ACMEOrderFlow.AccountMode = .register(contact: ["mailto:ops@a.example"], termsOfServiceAgreed: true, externalAccountBinding: nil),
                              names: [String] = ["a.example", "b.example"], order: Bool = true) -> ACMEOrderFlow.Configuration {
        let csr = try! CSR.make(key: P256.Signing.PrivateKey(), names: names.map(SubjectAlternativeName.init))
        var configuration = ACMEOrderFlow.Configuration(
            directoryURL: "\(ScriptedCA.base)/directory", accountKey: jwk, account: account,
            order: order ? .init(identifiers: names.map(ACMEIdentifier.init), challengeType: .http01, csr: csr) : nil)
        configuration.pollInterval = .seconds(2)
        configuration.maxPollAttempts = 10
        return configuration
    }

    static func json(_ bytes: [UInt8]?) -> [String: Any]? {
        bytes.flatMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
    }

    /// Every step of a two-name issuance, in order, with nonces chained from response to request.
    @Test func happyPath() throws {
        let ca = ScriptedCA()
        var flow = ACMEOrderFlow(Self.configuration())
        var a = flow.handle(.start)
        #expect(a == .send(.init(purpose: .directory, method: .get, url: "https://ca.test/directory")))
        a = flow.handle(.response(ca.response(ScriptedCA.directoryJSON, headers: ["Replay-Nonce": ""])))
        #expect(a == .send(.init(purpose: .newNonce, method: .head, url: "https://ca.test/nonce")))
        a = flow.handle(.response(ca.response("", headers: ["Replay-Nonce": "N1"])))
        var r = try #require(a.request)
        #expect(r.purpose == .newAccount && r.method == .post && r.url == "https://ca.test/acct" && r.nonce == "N1" && r.signer == .jwk)
        let accountPayload = try #require(Self.json(r.payload))
        #expect(accountPayload["termsOfServiceAgreed"] as? Bool == true)
        #expect(accountPayload["contact"] as? [String] == ["mailto:ops@a.example"])

        a = flow.handle(.response(ca.response(#"{"status":"valid"}"#, status: 201, headers: ["Location": "https://ca.test/acct/1", "Replay-Nonce": "N2"])))
        r = try #require(a.request)
        #expect(r.purpose == .newOrder && r.nonce == "N2" && r.signer == .kid("https://ca.test/acct/1"))
        let identifiers = try #require(Self.json(r.payload)?["identifiers"] as? [[String: String]])
        #expect(identifiers == [["type": "dns", "value": "a.example"], ["type": "dns", "value": "b.example"]])
        #expect(flow.account?.url == "https://ca.test/acct/1")

        a = flow.handle(.response(ca.respond(r)))
        r = try #require(a.request)
        #expect(r.purpose == .authorization && r.url == "https://ca.test/authz/0" && r.payload == nil)
        #expect(flow.orderURL == "https://ca.test/order/1")
        a = flow.handle(.response(ca.respond(r)))
        r = try #require(a.request)
        #expect(r.url == "https://ca.test/authz/1")
        a = flow.handle(.response(ca.respond(r)))

        let thumbprint = Self.jwk.thumbprint
        let first = ACMEPendingChallenge(identifier: .dns("a.example"), type: .http01, token: "token-0",
                                         keyAuthorization: "token-0.\(thumbprint)", url: "https://ca.test/chall/0",
                                         authorizationURL: "https://ca.test/authz/0")
        var second = first
        second.identifier = .dns("b.example")
        second.token = "token-1"
        second.keyAuthorization = "token-1.\(thumbprint)"
        second.url = "https://ca.test/chall/1"
        second.authorizationURL = "https://ca.test/authz/1"
        #expect(a == .present(first))
        #expect(first.keyAuthorization == JWS.keyAuthorization(token: "token-0", accountKey: Self.accountKey.publicKey))
        a = flow.handle(.presented)
        #expect(a == .present(second))
        a = flow.handle(.presented)
        r = try #require(a.request)
        #expect(r.purpose == .challenge && r.url == "https://ca.test/chall/0" && r.payload == Array("{}".utf8))
        a = flow.handle(.response(ca.respond(r)))
        r = try #require(a.request)
        #expect(r.url == "https://ca.test/chall/1")
        a = flow.handle(.response(ca.respond(r)))
        r = try #require(a.request)
        #expect(r.purpose == .authorization && r.url == "https://ca.test/authz/0")
        a = flow.handle(.response(ca.respond(r)))   // pending, Retry-After: 3
        #expect(a == .wait(.seconds(3)))
        a = flow.handle(.waited)
        #expect(a.request?.url == "https://ca.test/authz/0")
        a = flow.handle(.response(ca.respond(a.request!)))   // valid
        r = try #require(a.request)
        #expect(r.url == "https://ca.test/authz/1")
        a = flow.handle(.response(ca.respond(r)))   // pending
        #expect(a == .wait(.seconds(3)))
        a = flow.handle(.waited)
        a = flow.handle(.response(ca.respond(a.request!)))   // valid
        r = try #require(a.request)
        #expect(r.purpose == .order && r.url == "https://ca.test/order/1" && r.payload == nil)
        a = flow.handle(.response(ca.respond(r)))   // ready
        r = try #require(a.request)
        #expect(r.purpose == .finalize && r.url == "https://ca.test/finalize/1")
        let csr = try #require(Self.json(r.payload)?["csr"] as? String)
        #expect(Base64URL.decode(csr) == flow.configuration.order?.csr)
        a = flow.handle(.response(ca.respond(r)))   // processing, Retry-After: 3
        #expect(a == .wait(.seconds(3)))
        a = flow.handle(.waited)
        r = try #require(a.request)
        #expect(r.purpose == .order)
        a = flow.handle(.response(ca.respond(r)))   // valid
        r = try #require(a.request)
        #expect(r.purpose == .certificate && r.url == "https://ca.test/cert/1" && r.accept == "application/pem-certificate-chain" && r.payload == nil)
        a = flow.handle(.response(ca.respond(r)))
        #expect(a == .cleanUp(first))
        a = flow.handle(.cleanedUp)
        #expect(a == .cleanUp(second))
        a = flow.handle(.cleanedUp)
        let outcome = try #require(a.outcome)
        let chain = try #require(outcome.certificate)
        #expect(chain.certificates.count == 2)
        #expect(chain.pem == ScriptedCA.chainPEM)
        #expect(chain.accountURL == "https://ca.test/acct/1" && chain.orderURL == "https://ca.test/order/1")
        #expect(outcome.account.contact.isEmpty)
        #expect(flow.nonce != nil)   // the last response's nonce stays for the next flow
        // Terminal is sticky.
        #expect(flow.handle(.waited) == a)
    }

    @Test func everyPOSTUsesTheNewestNonceOnce() {
        let ca = ScriptedCA()
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.last?.outcome != nil)
        let nonces = trace.compactMap(\.request).filter { $0.method == .post }.map(\.nonce)
        #expect(nonces.allSatisfy { $0 != nil })
        #expect(Set(nonces).count == nonces.count)
        #expect(trace.compactMap(\.request).filter { $0.purpose == .newNonce }.count == 1)
    }

    @Test func cachedDirectoryAndNonceSkipTheirRequests() {
        var configuration = Self.configuration(account: .known("https://ca.test/acct/9"))
        configuration.directory = try! JSONDecoder().decode(ACMEDirectory.self, from: Data(ScriptedCA.directoryJSON.utf8))
        configuration.nonce = "cached"
        var flow = ACMEOrderFlow(configuration)
        let first = flow.handle(.start).request
        #expect(first?.purpose == .newOrder && first?.nonce == "cached" && first?.signer == .kid("https://ca.test/acct/9"))
    }

    @Test func badNonceResendsTheSameRequestWithTheFreshNonce() throws {
        let ca = ScriptedCA()
        var rejected: [ACMEOrderFlow.Request] = []
        ca.override = { request in
            guard request.purpose == .newOrder, rejected.count < 2 else { return nil }
            rejected.append(request)
            return ca.response(ScriptedCA.problem("badNonce", status: 400), status: 400, headers: ["Replay-Nonce": "fresh-\(rejected.count)"])
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.last?.outcome?.certificate != nil)
        let orders = trace.compactMap(\.request).filter { $0.purpose == .newOrder }
        #expect(orders.count == 3)
        #expect(orders.map(\.nonce) == [rejected[0].nonce, "fresh-1", "fresh-2"])
        #expect(Set(orders.map(\.payload)).count == 1)
    }

    @Test func badNonceWithoutAReplayNonceAsksNewNonce() throws {
        let ca = ScriptedCA()
        var once = true
        ca.override = { request in
            guard request.purpose == .newOrder, once else { return nil }
            once = false
            return ACMEHTTPResponse(status: 400, body: Array(ScriptedCA.problem("badNonce", status: 400).utf8))
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca).compactMap(\.request).map(\.purpose)
        #expect(Array(trace.prefix(6)) == [.directory, .newNonce, .newAccount, .newOrder, .newNonce, .newOrder])
    }

    @Test func badNonceGivesUpAfterTheRetryLimit() throws {
        let ca = ScriptedCA()
        ca.override = { request in
            request.purpose == .newOrder ? ca.response(ScriptedCA.problem("badNonce", status: 400), status: 400) : nil
        }
        var configuration = Self.configuration()
        configuration.maxBadNonceRetries = 2
        var flow = ACMEOrderFlow(configuration)
        let trace = drive(&flow, ca)
        #expect(trace.compactMap(\.request).filter { $0.purpose == .newOrder }.count == 3)
        #expect(trace.last?.error?.problem?.kind == .badNonce)
    }

    @Test func rateLimitedCarriesRetryAfterAndSubproblems() throws {
        let ca = ScriptedCA()
        let subproblems = #","subproblems":[{"type":"urn:ietf:params:acme:error:rateLimited","detail":"too many","identifier":{"type":"dns","value":"a.example"}}]"#
        ca.override = { request in
            request.purpose == .newOrder
                ? ca.response(ScriptedCA.problem("rateLimited", status: 429, detail: "slow down", extra: subproblems), status: 429,
                              headers: ["Retry-After": "120", "Content-Type": "application/problem+json"])
                : nil
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let error = try #require(drive(&flow, ca).last?.error)
        #expect(error.isRateLimited)
        #expect(error.retryAfter == .seconds(120))
        let problem = try #require(error.problem)
        #expect(problem.status == 429 && problem.detail == "slow down")
        #expect(problem.subproblems == [.init(type: "urn:ietf:params:acme:error:rateLimited", detail: "too many", identifier: .dns("a.example"))])
        #expect(problem.subproblems?.first?.kind == .rateLimited)
        #expect(error.description.contains("rateLimited: slow down; a.example: rateLimited (too many) (retry after 120 s)"))
    }

    @Test func invalidChallengeCleansUpAndFailsWithTheChallengeError() throws {
        let ca = ScriptedCA()
        ca.override = { request in
            guard request.purpose == .authorization, request.url.hasSuffix("/authz/1"), ca.authorizationPolls[String(request.url.dropFirst(ScriptedCA.base.count))] != nil else { return nil }
            return ca.response(ca.authorizationJSON(1, status: "invalid", challengeError: ScriptedCA.problem("incorrectResponse", status: 403, detail: "wrong key authorization")))
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.compactMap(\.cleanedToken) == ["token-0", "token-1"])
        guard case .authorizationFailed(let identifier, let status, let problem) = try #require(trace.last?.error) else {
            Issue.record("wrong error \(String(describing: trace.last))")
            return
        }
        #expect(identifier == .dns("b.example") && status == .invalid)
        #expect(problem?.kind == .incorrectResponse && problem?.detail == "wrong key authorization")
        #expect(!trace.contains { $0.request?.purpose == .finalize })
    }

    @Test func invalidAuthorizationBeforeAnyChallengeFailsWithoutCleanup() throws {
        let ca = ScriptedCA()
        ca.override = { request in
            request.purpose == .authorization ? ca.response(ca.authorizationJSON(0, status: "invalid")) : nil
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.compactMap(\.cleanedToken).isEmpty)
        #expect(trace.last?.error == .authorizationFailed(.dns("a.example"), status: .invalid, problem: nil))
    }

    @Test func orderInvalidAfterFinalize() throws {
        let ca = ScriptedCA()
        ca.override = { request in
            request.purpose == .finalize
                ? ca.response(ca.orderJSON(status: "invalid", error: ScriptedCA.problem("badCSR", status: 400, detail: "bad key")))
                : nil
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.compactMap(\.cleanedToken) == ["token-0", "token-1"])
        let error = try #require(trace.last?.error)
        guard case .orderInvalid(let problem) = error else { Issue.record("wrong error \(error)"); return }
        #expect(problem?.kind == .badCSR)
    }

    @Test func finalizeProcessingPollsUntilValid() throws {
        let ca = ScriptedCA()
        ca.processingPolls = 3
        ca.retryAfter = nil
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.last?.outcome?.certificate != nil)
        let afterFinalize = trace.drop(while: { $0.request?.purpose != .finalize })
        // processing (finalize) → wait → processing → wait → processing → wait → valid
        #expect(afterFinalize.filter { $0 == .wait(.seconds(2)) }.count == 3)
        #expect(afterFinalize.compactMap(\.request).filter { $0.purpose == .order }.count == 3)
    }

    @Test func retryAfterIsCappedByMaxPollInterval() {
        let ca = ScriptedCA()
        ca.retryAfter = "86400"
        var configuration = Self.configuration()
        configuration.maxPollInterval = .seconds(5)
        var flow = ACMEOrderFlow(configuration)
        let trace = drive(&flow, ca)
        #expect(trace.contains(.wait(.seconds(5))))
        #expect(!trace.contains(.wait(.seconds(86400))))
    }

    @Test func pollingGivesUp() throws {
        let ca = ScriptedCA()
        ca.authorizationPendingPolls = 1000
        var configuration = Self.configuration()
        configuration.maxPollAttempts = 4
        var flow = ACMEOrderFlow(configuration)
        let trace = drive(&flow, ca)
        #expect(trace.filter { if case .wait = $0 { true } else { false } }.count == 4)
        #expect(trace.compactMap(\.cleanedToken) == ["token-0", "token-1"])
        #expect(trace.last?.error == .timedOut("authorization for a.example"))
    }

    @Test func missingLocationOnNewAccount() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .newAccount ? ca.response(#"{"status":"valid"}"#, status: 201) : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        #expect(drive(&flow, ca).last?.error == .missingHeader("Location"))
    }

    @Test func missingLocationOnNewOrder() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .newOrder ? ca.response(ca.orderJSON(status: "pending"), status: 201) : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        #expect(drive(&flow, ca).last?.error == .missingHeader("Location"))
    }

    @Test(arguments: [ACMEOrderFlow.Request.Purpose.directory, .newAccount, .newOrder, .authorization, .order, .finalize])
    func malformedJSON(_ purpose: ACMEOrderFlow.Request.Purpose) {
        let ca = ScriptedCA()
        ca.override = { request in
            request.purpose == purpose
                ? ca.response("{\"status\": oops", status: purpose == .newOrder || purpose == .newAccount ? 201 : 200,
                              headers: ["Location": "https://ca.test/x"])
                : nil
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let error = drive(&flow, ca).last?.error
        guard case .malformedResponse = error else { Issue.record("\(purpose): \(String(describing: error))"); return }
    }

    @Test func certificateThatIsNotPEM() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .certificate ? ca.response("not a chain") : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.compactMap(\.cleanedToken) == ["token-0", "token-1"])
        #expect(trace.last?.error == .malformedResponse("certificate is not a PEM chain"))
    }

    @Test func errorStatusWithoutAProblemDocument() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .directory ? ACMEHTTPResponse(status: 503, body: Array("<html>down</html>".utf8)) : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        #expect(drive(&flow, ca).last?.error == .unexpectedStatus(503, url: "https://ca.test/directory"))
    }

    @Test func externalAccountRequiredWithoutBinding() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .directory ? ca.response(#"{"newNonce":"n","newAccount":"a","newOrder":"o","meta":{"externalAccountRequired":true}}"#) : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.last?.error == .externalAccountRequired)
        #expect(trace.compactMap(\.request).count == 1)
    }

    @Test func externalAccountBindingIsAnHS256JWSOverTheAccountKey() throws {
        let macKey = Array("a-very-secret-hmac-key-0123456789".utf8)
        let binding = ACMEExternalAccountBinding(keyID: "kid-1", macKey: macKey)
        var flow = ACMEOrderFlow(Self.configuration(account: .register(contact: [], termsOfServiceAgreed: true, externalAccountBinding: binding)))
        let ca = ScriptedCA()
        let trace = drive(&flow, ca)
        let request = try #require(trace.compactMap(\.request).first { $0.purpose == .newAccount })
        let payload = try #require(Self.json(request.payload))
        #expect(payload["contact"] == nil)
        let eab = try #require(payload["externalAccountBinding"] as? [String: String])
        let header = try #require(Self.json(Base64URL.decode(eab["protected"]!)) as? [String: String])
        #expect(header == ["alg": "HS256", "kid": "kid-1", "url": "https://ca.test/acct"])
        #expect(Base64URL.decode(eab["payload"]!) == Array(Self.jwk.canonicalJSON.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Array("\(eab["protected"]!).\(eab["payload"]!)".utf8), using: SymmetricKey(data: macKey))
        #expect(Base64URL.decode(eab["signature"]!) == Array(mac))
        #expect(ACMEExternalAccountBinding(keyID: "k", base64URLMacKey: Base64URL.encode(macKey))?.macKey == macKey)
        #expect(ACMEExternalAccountBinding(keyID: "k", base64URLMacKey: "") == nil)
    }

    @Test func lookupSendsOnlyReturnExistingAndSurfacesAccountDoesNotExist() throws {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .newAccount ? ca.response(ScriptedCA.problem("accountDoesNotExist", status: 400), status: 400) : nil }
        var flow = ACMEOrderFlow(Self.configuration(account: .lookup, order: false))
        let trace = drive(&flow, ca)
        let request = try #require(trace.compactMap(\.request).first { $0.purpose == .newAccount })
        #expect(request.payload == Array(#"{"onlyReturnExisting":true}"#.utf8) && request.signer == .jwk)
        #expect(trace.last?.error?.problem?.kind == .accountDoesNotExist)
    }

    @Test func accountOnlyFlowFinishesWithTheAccount() throws {
        let ca = ScriptedCA()
        var flow = ACMEOrderFlow(Self.configuration(order: false))
        let outcome = try #require(drive(&flow, ca).last?.outcome)
        #expect(outcome.certificate == nil)
        #expect(outcome.account == ACMEAccount(url: "https://ca.test/acct/1", status: .valid, contact: ["mailto:ops@a.example"]))
    }

    @Test func deactivatedAccount() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .newAccount ? ca.response(#"{"status":"deactivated"}"#, headers: ["Location": "https://ca.test/acct/1"]) : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        #expect(drive(&flow, ca).last?.error == .accountNotValid(.deactivated))
    }

    @Test func noSupportedChallenge() {
        let ca = ScriptedCA()
        ca.override = { request in
            request.purpose == .authorization
                ? ca.response(#"{"identifier":{"type":"dns","value":"a.example"},"status":"pending","challenges":[{"type":"dns-01","url":"u","status":"pending","token":"t"}]}"#)
                : nil
        }
        var flow = ACMEOrderFlow(Self.configuration())
        #expect(drive(&flow, ca).last?.error == .noSupportedChallenge(.dns("a.example"), offered: [.dns01]))
    }

    @Test func alreadyValidAuthorizationsNeedNoChallenge() {
        let ca = ScriptedCA()
        ca.override = { request in
            request.purpose == .authorization && request.url.hasSuffix("/0") ? ca.response(ca.authorizationJSON(0, status: "valid")) : nil
        }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca)
        #expect(trace.last?.outcome?.certificate != nil)
        #expect(trace.compactMap { if case .present(let c) = $0 { c.token } else { nil } } == ["token-1"])
        #expect(trace.compactMap(\.cleanedToken) == ["token-1"])
    }

    @Test func readyOrderGoesStraightToFinalize() {
        let ca = ScriptedCA()
        ca.override = { $0.purpose == .newOrder ? ca.response(ca.orderJSON(status: "ready"), status: 201, headers: ["Location": "https://ca.test/order/1"]) : nil }
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ca).compactMap(\.request).map(\.purpose)
        #expect(trace == [.directory, .newNonce, .newAccount, .newOrder, .finalize, .order, .certificate])
    }

    @Test func profileIsSentInNewOrder() throws {
        var configuration = Self.configuration()
        configuration.order?.profile = "shortlived"
        var flow = ACMEOrderFlow(configuration)
        let request = try #require(drive(&flow, ScriptedCA()).compactMap(\.request).first { $0.purpose == .newOrder })
        #expect(Self.json(request.payload)?["profile"] as? String == "shortlived")
    }

    @Test func responderFailureCleansUpWhatWasPresented() {
        var flow = ACMEOrderFlow(Self.configuration())
        let trace = drive(&flow, ScriptedCA(), presentFails: 1)
        // The first was presented; the second failed half-way and is cleaned up too.
        #expect(trace.compactMap(\.cleanedToken) == ["token-0", "token-1"])
        #expect(trace.last?.error == .challengeResponder("boom"))
    }

    @Test func transportFailureAfterPresentingCleansUp() {
        let ca = ScriptedCA()
        var flow = ACMEOrderFlow(Self.configuration())
        var action = flow.handle(.start)
        var cleaned: [String] = []
        while true {
            if case .send(let request) = action, request.purpose == .challenge {
                action = flow.handle(.failure(.transport("connection reset")))
                continue
            }
            switch action {
            case .send(let request): action = flow.handle(.response(ca.respond(request)))
            case .present: action = flow.handle(.presented)
            case .cleanUp(let c): cleaned.append(c.token); action = flow.handle(.cleanedUp)
            case .wait: action = flow.handle(.waited)
            case .finished, .failed: break
            }
            if action.error != nil || action.outcome != nil { break }
        }
        #expect(cleaned == ["token-0", "token-1"])
        #expect(action.error == .transport("connection reset"))
    }

    @Test func unexpectedEventsFailInsteadOfCrashing() {
        var flow = ACMEOrderFlow(Self.configuration())
        #expect(flow.handle(.presented).error != nil)
        var other = ACMEOrderFlow(Self.configuration())
        _ = other.handle(.start)
        #expect(other.handle(.start).error != nil)
    }

    @Test func ipIdentifiers() {
        #expect(ACMEIdentifier("192.0.2.7") == ACMEIdentifier(type: "ip", value: "192.0.2.7"))
        #expect(ACMEIdentifier("::1") == ACMEIdentifier(type: "ip", value: "::1"))
        #expect(ACMEIdentifier("example.com") == .dns("example.com"))
    }
}

@Suite struct ACMEProblemTests {
    @Test func kindsFromTypeURNs() {
        #expect(ACMEProblem(type: "urn:ietf:params:acme:error:badNonce").kind == .badNonce)
        #expect(ACMEProblem(type: "urn:ietf:params:acme:error:rateLimited").kind == .rateLimited)
        #expect(ACMEProblem(type: "urn:ietf:params:acme:error:userActionRequired").kind == .userActionRequired)
        #expect(ACMEProblem(type: "urn:ietf:params:acme:error:somethingNew").kind == .other("urn:ietf:params:acme:error:somethingNew"))
        #expect(ACMEProblem(type: "about:blank").kind == .other("about:blank"))
    }

    @Test func decodesCompoundProblems() throws {
        let json = #"{"type":"urn:ietf:params:acme:error:compound","detail":"two failed","status":403,"subproblems":[{"type":"urn:ietf:params:acme:error:caa","detail":"CAA forbids","identifier":{"type":"dns","value":"a.example"}},{"type":"urn:ietf:params:acme:error:dns","identifier":{"type":"dns","value":"b.example"}}]}"#
        let response = ACMEHTTPResponse(status: 403, headers: ["Content-Type": "application/problem+json"], body: Array(json.utf8))
        let problem = try #require(ACMEOrderFlow.problem(in: response))
        #expect(problem.kind == .compound && problem.retryAfter == nil)
        #expect(problem.subproblems?.map(\.kind) == [.caa, .dns])
        #expect(problem.subproblems?.map(\.identifier?.value) == ["a.example", "b.example"])
    }

    @Test func retryAfterForms() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)   // Tue, 14 Nov 2023 22:13:20 GMT
        #expect(RetryAfter.parse("120", now: now) == .seconds(120))
        #expect(RetryAfter.parse(" 0 ", now: now) == .seconds(0))
        #expect(RetryAfter.parse("-5", now: now) == nil)
        #expect(RetryAfter.parse("Tue, 14 Nov 2023 22:14:20 GMT", now: now) == .seconds(60))
        #expect(RetryAfter.parse("Tue, 14 Nov 2023 22:00:00 GMT", now: now) == .seconds(0))
        #expect(RetryAfter.parse("soon", now: now) == nil)
        let response = ACMEHTTPResponse(status: 429, headers: ["RETRY-AFTER": "7"], receivedAt: now)
        #expect(response.retryAfter == .seconds(7))
    }

    @Test func directoryPresets() {
        #expect(ACMEDirectoryURL.letsEncrypt.url == "https://acme-v02.api.letsencrypt.org/directory")
        #expect(ACMEDirectoryURL.letsEncryptStaging.url == "https://acme-staging-v02.api.letsencrypt.org/directory")
        #expect(ACMEDirectoryURL("https://127.0.0.1:14000/dir").url == "https://127.0.0.1:14000/dir")
    }
}
