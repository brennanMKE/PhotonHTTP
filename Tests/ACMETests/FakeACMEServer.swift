@testable import ACME
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import Synchronization

/// An in-memory RFC 8555 server behind ``ACMETransport``. It checks what a real CA checks:
/// every POST is a flattened JWS whose ES256 signature verifies with the account key (`jwk` for
/// newAccount, `kid` = a known account URL otherwise), whose `url` matches the request and whose
/// nonce it issued and has not seen (else `badNonce`). HTTP-01 validation asks `fetch` for what
/// the responder serves at the token: a closure over an in-memory responder, or (#0150) a real
/// HTTP GET against a server on 127.0.0.1, as a CA's validation does.
final class FakeACMEServer: ACMETransport {
    struct Faults {
        /// newOrder requests to reject with `badNonce` before accepting one.
        var badNonceOnNewOrder = 0
        /// When set, every newOrder is `rateLimited` with this Retry-After.
        var rateLimitNewOrder: Int?
        /// Authorization polls that see `pending` after the challenge was answered.
        var pendingPolls = 1
        /// Order polls that see `processing` after finalize.
        var processingPolls = 1
        /// Required external account binding (key ID, HMAC key).
        var externalAccount: ACMEExternalAccountBinding?
        /// #0151: issue a real leaf for the CSR's key and the order's names (signed by the
        /// fake intermediate, with an authorityKeyIdentifier) instead of the fixed chain.
        var issueForCSR = false
        /// Lifetime of issued leaves, from `now()` at finalize.
        var validity: TimeInterval = 9 * 86_400
        /// When set, the directory offers renewalInfo (RFC 9773): the suggested window is this
        /// fraction range of each issued certificate's lifetime.
        var renewalWindow: ClosedRange<Double>?
        /// `Retry-After` seconds on renewalInfo responses.
        var renewalInfoRetryAfter: Int?
        /// newOrder requests to fail with `serverInternal` (500).
        var failNewOrder = 0
    }

    struct IssuedCertificate {
        var notBefore: Date
        var notAfter: Date
    }

    struct Account {
        var key: P256.Signing.PublicKey
        var contact: [String]
    }

    struct Authorization {
        var identifier: ACMEIdentifier
        var token: String
        var answered = false
        var polls = 0
        var status = "pending"
        var error: String?
    }

    struct Order {
        var identifiers: [ACMEIdentifier]
        var authorizations: [Int]
        var account: String
        var finalized = false
        var csr: [UInt8]?
        var polls = 0
        var leaf: [UInt8]?
    }

    struct State {
        var faults: Faults
        var issued: Set<String> = []
        var counter = 0
        var accounts: [String: Account] = [:]
        var orders: [Int: Order] = [:]
        var authorizations: [Int: Authorization] = [:]
        var log: [String] = []
        var rejectedSignatures = 0
        /// Certificates issued for CSRs, by RFC 9773 certificate ID.
        var certificates: [String: IssuedCertificate] = [:]
        /// newOrder payloads as JSON text, in order.
        var newOrders: [String] = []
        /// Certificate IDs asked at renewalInfo.
        var renewalInfoRequests: [String] = []
    }

    static let base = "https://fake-acme.test"
    /// The URLs it hands out start with this (#0152: a real loopback URL when served over HTTPS).
    let baseURL: String
    let state: Mutex<State>
    let fetch: @Sendable (ACMEIdentifier, String) async -> String?
    let chain: [[UInt8]]
    /// The clock certificates are issued by (the tests' manual clock).
    let now: @Sendable () -> Date
    let intermediateKey = P256.Signing.PrivateKey()
    let intermediate: [UInt8]
    /// SHA-1 of the intermediate's public key: the AKI of issued leaves.
    let intermediateKeyID: [UInt8]

    /// The newOrder requests so far.
    var newOrderCount: Int { state.withLock { $0.newOrders.count } }

    /// - Parameter lookup: what the responder serves for a token (HTTP-01 validation).
    convenience init(faults: Faults = Faults(), lookup: @escaping @Sendable (String) -> String?) throws {
        try self.init(faults: faults, fetch: { _, token in lookup(token) })
    }

    /// - Parameter fetch: what the server for an identifier answers at the token's HTTP-01 path,
    ///   or `nil` when it does not answer `200`.
    init(faults: Faults = Faults(), base: String = FakeACMEServer.base, now: @escaping @Sendable () -> Date = { Date() },
         fetch: @escaping @Sendable (ACMEIdentifier, String) async -> String?) throws {
        state = Mutex(State(faults: faults))
        baseURL = base
        self.fetch = fetch
        self.now = now
        chain = try Fixtures.issuedChain().1
        let start = now()
        intermediate = try CertificateBuilder.make(
            subjectKey: intermediateKey.publicKey, names: [], commonName: "Fake ACME Intermediate",
            notBefore: start.addingTimeInterval(-86_400), notAfter: start.addingTimeInterval(400 * 86_400),
            isCA: true, issuerName: "Fake ACME Root", issuerKey: P256.Signing.PrivateKey())
        intermediateKeyID = Array(Insecure.SHA1.hash(data: intermediateKey.publicKey.x963Representation))
    }

    /// A leaf for the CSR's key and `identifiers`, valid `validity` from now.
    func issueLeaf(csr: [UInt8], identifiers: [ACMEIdentifier]) throws -> [UInt8] {
        var reader = DERReader(csr)
        let info = try reader.read().children()[0].children()
        let key = try P256.Signing.PublicKey(derRepresentation: info[2].encoded)
        let start = now()
        let validity = state.withLock { $0.faults.validity }
        let leaf = try CertificateBuilder.make(
            subjectKey: key, names: identifiers.map { SubjectAlternativeName($0.value) },
            notBefore: start, notAfter: start.addingTimeInterval(validity),
            issuerName: "Fake ACME Intermediate", issuerKey: intermediateKey, authorityKeyIdentifier: intermediateKeyID)
        if let id = ACMERenewalInfo.certificateID(of: leaf) {
            state.withLock { $0.certificates[id] = IssuedCertificate(notBefore: start, notAfter: start.addingTimeInterval(validity)) }
        }
        return leaf
    }

    func renewalInfo(_ id: String) -> ACMEHTTPResponse {
        let (certificate, window, retryAfter) = state.withLock { state in
            state.renewalInfoRequests.append(id)
            return (state.certificates[id], state.faults.renewalWindow, state.faults.renewalInfoRetryAfter)
        }
        guard let certificate, let window else { return problem("malformed", 404, "unknown certificate \(id)") }
        let lifetime = certificate.notAfter.timeIntervalSince(certificate.notBefore)
        let formatter = ISO8601DateFormatter()
        let start = formatter.string(from: certificate.notBefore.addingTimeInterval(lifetime * window.lowerBound))
        let end = formatter.string(from: certificate.notBefore.addingTimeInterval(lifetime * window.upperBound))
        var headers: [String: String] = [:]
        if let retryAfter { headers["Retry-After"] = "\(retryAfter)" }
        return json(#"{"suggestedWindow":{"start":"\#(start)","end":"\#(end)"}}"#, headers: headers, nonce: false)
    }

    var log: [String] { state.withLock { $0.log } }

    func send(_ request: ACMEHTTPRequest) async throws -> ACMEHTTPResponse {
        state.withLock { $0.log.append("\(request.method.rawValue) \(request.url.replacingOccurrences(of: baseURL, with: ""))") }
        guard request.headers["User-Agent"]?.isEmpty == false else { return problem("malformed", 400, "no User-Agent") }
        let path = String(request.url.dropFirst(baseURL.count))
        switch (request.method, path) {
        case (.get, "/directory"):
            let (eab, ari) = state.withLock { ($0.faults.externalAccount != nil, $0.faults.renewalWindow != nil) }
            var meta = eab ? #","meta":{"externalAccountRequired":true}"# : ""
            if ari { meta += #","renewalInfo":"\#(baseURL)/renewal-info""# }
            return json(#"{"newNonce":"\#(baseURL)/nonce","newAccount":"\#(baseURL)/account","newOrder":"\#(baseURL)/order","revokeCert":"\#(baseURL)/revoke"\#(meta)}"#, nonce: false)
        case (.get, let path) where path.hasPrefix("/renewal-info/"):
            return renewalInfo(String(path.dropFirst("/renewal-info/".count)))
        case (.head, "/nonce"), (.get, "/nonce"):
            return ACMEHTTPResponse(status: request.method == .head ? 200 : 204, headers: ["Replay-Nonce": newNonce(), "Cache-Control": "no-store"])
        case (.post, _):
            return await post(request, path: path)
        default:
            return problem("malformed", 405, "\(request.method.rawValue) \(path)")
        }
    }

    // MARK: - JWS

    struct Verified {
        var payload: [UInt8]?   // nil: POST-as-GET
        var accountURL: String?
        var jwk: [String: String]?
        var key: P256.Signing.PublicKey
    }

    enum Rejection: Error { case response(ACMEHTTPResponse) }

    func verify(_ request: ACMEHTTPRequest) throws(Rejection) -> Verified {
        func reject(_ type: String, _ status: Int, _ detail: String) -> Rejection {
            state.withLock { $0.rejectedSignatures += 1 }
            return .response(problem(type, status, detail))
        }
        guard request.headers["Content-Type"] == "application/jose+json" else { throw reject("malformed", 415, "content type") }
        guard let object = try? JSONSerialization.jsonObject(with: Data(request.body)) as? [String: String],
              let protected64 = object["protected"], let payload64 = object["payload"], let signature64 = object["signature"],
              let protectedBytes = Base64URL.decode(protected64),
              let header = try? JSONSerialization.jsonObject(with: Data(protectedBytes)) as? [String: Any],
              let signature = Base64URL.decode(signature64) else { throw reject("malformed", 400, "not a flattened JWS") }
        guard header["alg"] as? String == "ES256" else { throw reject("badSignatureAlgorithm", 400, "alg") }
        guard header["url"] as? String == request.url else { throw reject("unauthorized", 401, "url mismatch") }
        let key: P256.Signing.PublicKey
        var accountURL: String?
        var jwkObject: [String: String]?
        switch (header["jwk"] as? [String: String], header["kid"] as? String) {
        case (let jwk?, nil):
            guard jwk["kty"] == "EC", jwk["crv"] == "P-256", let x = jwk["x"].flatMap(Base64URL.decode), let y = jwk["y"].flatMap(Base64URL.decode),
                  let parsed = try? P256.Signing.PublicKey(x963Representation: [0x04] + x + y) else { throw reject("badPublicKey", 400, "jwk") }
            key = parsed
            jwkObject = jwk
        case (nil, let kid?):
            guard let account = state.withLock({ $0.accounts[kid] }) else { throw reject("accountDoesNotExist", 400, "kid") }
            key = account.key
            accountURL = kid
        default:
            throw reject("malformed", 400, "exactly one of jwk and kid")
        }
        guard JWS.verifyES256(signature, signingInput: Array("\(protected64).\(payload64)".utf8), key: key) else {
            throw reject("unauthorized", 401, "bad signature")
        }
        // The nonce is checked after the signature, as a CA does, and consumed even on badNonce.
        guard let nonce = header["nonce"] as? String, state.withLock({ $0.issued.remove(nonce) != nil }) else {
            throw .response(problem("badNonce", 400, "unknown nonce"))
        }
        let payload = payload64.isEmpty ? nil : Base64URL.decode(payload64)
        if !payload64.isEmpty, payload == nil { throw reject("malformed", 400, "payload") }
        return Verified(payload: payload, accountURL: accountURL, jwk: jwkObject, key: key)
    }

    func post(_ request: ACMEHTTPRequest, path: String) async -> ACMEHTTPResponse {
        let verified: Verified
        do {
            verified = try verify(request)
        } catch {
            switch error { case .response(let response): return response }
        }
        let parts = path.split(separator: "/").map(String.init)
        let id = parts.count == 2 ? Int(parts[1]) : nil
        let payload = verified.payload.flatMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }

        switch (parts.first, id) {
        case ("account", nil):
            guard verified.jwk != nil, let payload else { return problem("malformed", 400, "newAccount needs jwk and payload") }
            let existing = state.withLock { state in
                state.accounts.first { $0.value.key.rawRepresentation == verified.key.rawRepresentation }?.key
            }
            if payload["onlyReturnExisting"] as? Bool == true {
                guard let existing else { return problem("accountDoesNotExist", 400, "no account for this key") }
                return json(accountJSON(existing), headers: ["Location": existing])
            }
            if let existing { return json(accountJSON(existing), headers: ["Location": existing]) }
            guard payload["termsOfServiceAgreed"] as? Bool == true else { return problem("userActionRequired", 403, "agree to the terms") }
            if let binding = state.withLock({ $0.faults.externalAccount }) {
                guard let eab = payload["externalAccountBinding"] as? [String: String],
                      let protected = eab["protected"], let eabPayload = eab["payload"], let mac = eab["signature"].flatMap(Base64URL.decode),
                      let header = Base64URL.decode(protected).flatMap({ try? JSONSerialization.jsonObject(with: Data($0)) as? [String: String] }),
                      header["alg"] == "HS256", header["kid"] == binding.keyID, header["url"] == request.url,
                      HMAC<SHA256>.isValidAuthenticationCode(mac, authenticating: Array("\(protected).\(eabPayload)".utf8), using: SymmetricKey(data: binding.macKey)),
                      Base64URL.decode(eabPayload) == Array(JWK(verified.key).canonicalJSON.utf8)
                else { return problem("unauthorized", 401, "external account binding") }
            }
            let url = state.withLock { state in
                state.counter += 1
                let url = "\(baseURL)/acct/\(state.counter)"
                state.accounts[url] = Account(key: verified.key, contact: payload["contact"] as? [String] ?? [])
                return url
            }
            return json(accountJSON(url), status: 201, headers: ["Location": url])

        case ("order", nil):
            guard let account = verified.accountURL, let payload, let raw = payload["identifiers"] as? [[String: String]], !raw.isEmpty else {
                return problem("malformed", 400, "newOrder")
            }
            let identifiers = raw.compactMap { entry in entry["type"].flatMap { type in entry["value"].map { ACMEIdentifier(type: type, value: $0) } } }
            enum Fault { case rateLimited(Int), badNonce, serverInternal }
            let fault: Fault? = state.withLock { state in
                state.newOrders.append(String(decoding: verified.payload ?? [], as: UTF8.self))
                if let seconds = state.faults.rateLimitNewOrder { return .rateLimited(seconds) }
                if state.faults.failNewOrder > 0 {
                    state.faults.failNewOrder -= 1
                    return .serverInternal
                }
                if state.faults.badNonceOnNewOrder > 0 {
                    state.faults.badNonceOnNewOrder -= 1
                    return .badNonce
                }
                return nil
            }
            switch fault {
            case .rateLimited(let seconds):
                return problem("rateLimited", 429, "too many new orders", headers: ["Retry-After": "\(seconds)"],
                               extra: #","subproblems":[{"type":"urn:ietf:params:acme:error:rateLimited","identifier":{"type":"dns","value":"\#(identifiers[0].value)"}}]"#)
            case .badNonce:
                return problem("badNonce", 400, "injected")
            case .serverInternal:
                return problem("serverInternal", 500, "injected failure")
            case nil:
                break
            }
            let orderID = state.withLock { state in
                var authorizations: [Int] = []
                for identifier in identifiers {
                    state.counter += 1
                    state.authorizations[state.counter] = Authorization(identifier: identifier, token: "tok\(state.counter)_\(UUID().uuidString.prefix(8))")
                    authorizations.append(state.counter)
                }
                state.counter += 1
                state.orders[state.counter] = Order(identifiers: identifiers, authorizations: authorizations, account: account)
                return state.counter
            }
            return json(orderJSON(orderID), status: 201, headers: ["Location": "\(baseURL)/order/\(orderID)"])

        case ("authz", let id?):
            guard verified.payload == nil else { return problem("malformed", 400, "POST-as-GET expected") }
            let thumbprint = JWK(verified.key).thumbprint
            // Validation fetches outside the lock (it may be a real HTTP request), then applies.
            let due: (ACMEIdentifier, String)?? = state.withLock { state in
                guard var authorization = state.authorizations[id] else { return .none }
                defer { state.authorizations[id] = authorization }
                guard authorization.answered, authorization.status == "pending" else { return .some(nil) }
                authorization.polls += 1
                return authorization.polls > state.faults.pendingPolls ? (authorization.identifier, authorization.token) : .some(nil)
            }
            guard let due else { return problem("malformed", 404, "no authz") }
            var served: String?
            if let (identifier, token) = due { served = await fetch(identifier, token) }
            let (body, headers): (String, [String: String]) = state.withLock { state in
                var authorization = state.authorizations[id]!
                var headers: [String: String] = [:]
                if let (_, token) = due, authorization.status == "pending" {
                    let expected = token + "." + thumbprint
                    if served == expected {
                        authorization.status = "valid"
                    } else {
                        authorization.status = "invalid"
                        authorization.error = Self.problemJSON("incorrectResponse", 403, "key authorization mismatch for \(authorization.identifier.value)")
                    }
                } else if authorization.answered, authorization.status == "pending" {
                    headers["Retry-After"] = "0"
                }
                state.authorizations[id] = authorization
                return (self.authorizationJSON(id, authorization), headers)
            }
            return json(body, headers: headers)

        case ("chall", let id?):
            guard let payload, payload.isEmpty else { return problem("malformed", 400, "challenge response must be {}") }
            let token: String? = state.withLock { state in
                state.authorizations[id]?.answered = true
                return state.authorizations[id]?.token
            }
            guard let token else { return problem("malformed", 404, "no challenge") }
            return json(#"{"type":"http-01","url":"\#(baseURL)/chall/\#(id)","status":"processing","token":"\#(token)"}"#)

        case ("finalize", let id?):
            guard let csr = (payload?["csr"] as? String).flatMap(Base64URL.decode), csr.first == 0x30 else { return problem("badCSR", 400, "csr") }
            let ready = state.withLock { state in
                guard let order = state.orders[id] else { return false }
                return order.authorizations.allSatisfy { state.authorizations[$0]?.status == "valid" } && !order.finalized
            }
            guard ready else { return problem("orderNotReady", 403, "order is not ready") }
            var leaf: [UInt8]?
            if state.withLock({ $0.faults.issueForCSR }) {
                let identifiers = state.withLock { $0.orders[id]?.identifiers ?? [] }
                guard let issued = try? issueLeaf(csr: csr, identifiers: identifiers) else { return problem("badCSR", 400, "unreadable CSR") }
                leaf = issued
            }
            state.withLock { state in
                state.orders[id]?.finalized = true
                state.orders[id]?.csr = csr
                state.orders[id]?.leaf = leaf
            }
            return json(orderJSON(id), headers: ["Retry-After": "0"])

        case ("order", let id?):
            guard verified.payload == nil else { return problem("malformed", 400, "POST-as-GET expected") }
            state.withLock { state in
                if state.orders[id]?.finalized == true { state.orders[id]?.polls += 1 }
            }
            return json(orderJSON(id))

        case ("cert", let id?):
            guard state.withLock({ $0.orders[id]?.finalized }) == true else { return problem("malformed", 404, "no certificate") }
            guard request.headers["Accept"] == "application/pem-certificate-chain" else { return problem("malformed", 406, "accept") }
            let issued = state.withLock { $0.orders[id]?.leaf }.map { [$0, intermediate] } ?? chain
            let pem = issued.map { PEM.encode(label: "CERTIFICATE", der: $0) }.joined()
            return ACMEHTTPResponse(status: 200, headers: ["Content-Type": "application/pem-certificate-chain", "Replay-Nonce": newNonce()],
                                    body: Array(pem.utf8))

        default:
            return problem("malformed", 404, "no resource \(path)")
        }
    }

    // MARK: - Bodies

    func accountJSON(_ url: String) -> String {
        let contact = state.withLock { $0.accounts[url]?.contact ?? [] }
        let list = contact.map { #""\#($0)""# }.joined(separator: ",")
        return #"{"status":"valid","contact":[\#(list)],"orders":"\#(url)/orders"}"#
    }

    func orderJSON(_ id: Int) -> String {
        state.withLock { state in
            guard let order = state.orders[id] else { return "{}" }
            let statuses = order.authorizations.compactMap { state.authorizations[$0]?.status }
            let status: String
            if statuses.contains("invalid") { status = "invalid" }
            else if !statuses.allSatisfy({ $0 == "valid" }) { status = "pending" }
            else if !order.finalized { status = "ready" }
            else if order.polls < state.faults.processingPolls { status = "processing" }
            else { status = "valid" }
            let identifiers = order.identifiers.map { #"{"type":"\#($0.type)","value":"\#($0.value)"}"# }.joined(separator: ",")
            let authorizations = order.authorizations.map { #""\#(baseURL)/authz/\#($0)""# }.joined(separator: ",")
            let certificate = status == "valid" ? #","certificate":"\#(baseURL)/cert/\#(id)""# : ""
            let error = status == "invalid" ? #","error":\#(Self.problemJSON("unauthorized", 403, "an authorization failed"))"# : ""
            return #"{"status":"\#(status)","identifiers":[\#(identifiers)],"authorizations":[\#(authorizations)],"finalize":"\#(baseURL)/finalize/\#(id)"\#(certificate)\#(error)}"#
        }
    }

    func authorizationJSON(_ id: Int, _ authorization: Authorization) -> String {
        let challengeStatus = authorization.status == "pending" ? (authorization.answered ? "processing" : "pending") : authorization.status
        let error = authorization.error.map { #","error":\#($0)"# } ?? ""
        return #"{"identifier":{"type":"\#(authorization.identifier.type)","value":"\#(authorization.identifier.value)"},"status":"\#(authorization.status)","challenges":[{"type":"dns-01","url":"\#(baseURL)/chall-dns/\#(id)","status":"pending","token":"dns_\#(id)"},{"type":"http-01","url":"\#(baseURL)/chall/\#(id)","status":"\#(challengeStatus)","token":"\#(authorization.token)"\#(error)}]}"#
    }

    static func problemJSON(_ type: String, _ status: Int, _ detail: String, extra: String = "") -> String {
        #"{"type":"urn:ietf:params:acme:error:\#(type)","detail":"\#(detail)","status":\#(status)\#(extra)}"#
    }

    func newNonce() -> String {
        state.withLock { state in
            state.counter += 1
            let nonce = "n\(state.counter)-\(UUID().uuidString.prefix(6))"
            state.issued.insert(nonce)
            return nonce
        }
    }

    func json(_ body: String, status: Int = 200, headers: [String: String] = [:], nonce: Bool = true) -> ACMEHTTPResponse {
        var all = headers
        all["Content-Type"] = "application/json"
        if nonce { all["Replay-Nonce"] = newNonce() }
        return ACMEHTTPResponse(status: status, headers: all, body: Array(body.utf8))
    }

    func problem(_ type: String, _ status: Int, _ detail: String, headers: [String: String] = [:], extra: String = "") -> ACMEHTTPResponse {
        var all = headers
        all["Content-Type"] = "application/problem+json"
        all["Replay-Nonce"] = newNonce()
        return ACMEHTTPResponse(status: status, headers: all, body: Array(Self.problemJSON(type, status, detail, extra: extra).utf8))
    }
}

/// An HTTP-01-style responder that keeps tokens in memory, as #0150's middleware will.
final class MemoryResponder: ACMEChallengeResponder {
    let served = Mutex<[String: String]>([:])
    let events = Mutex<[String]>([])
    let failPresent: Bool
    let corrupt: Bool

    init(failPresent: Bool = false, corrupt: Bool = false) {
        self.failPresent = failPresent
        self.corrupt = corrupt
    }

    var challengeType: ACMEChallengeType { .http01 }

    func present(token: String, keyAuthorization: String) async throws {
        events.withLock { $0.append("present \(token)") }
        if failPresent { throw CancellationError() }
        served.withLock { $0[token] = corrupt ? keyAuthorization + "x" : keyAuthorization }
    }

    func cleanUp(token: String) async {
        events.withLock { $0.append("cleanUp \(token)") }
        served.withLock { _ = $0.removeValue(forKey: token) }
    }

    func lookup(_ token: String) -> String? { served.withLock { $0[token] } }
}
