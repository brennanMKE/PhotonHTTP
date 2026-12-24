import Auth
import HTTPCore
import Synchronization
@testable import OpenIDConnect

/// A clock the test moves.
final class TestClock: Sendable {
    private let seconds = Mutex<Int64>(1_800_000_000)
    func advance(_ by: Int64) { seconds.withLock { $0 += by } }
    var now: Int64 { seconds.withLock { $0 } }
    var clock: AuthClock { AuthClock { [self] in self.now } }
}

/// An identity provider in memory. ``authorize(_:)`` is its sign-in page: it signs `subject` in
/// and returns the address it sends the browser back to.
final class FakeProvider: ProviderTransport {
    struct State {
        var signer: FakeSigner
        var subject = "user-1"
        /// Replaces or removes (`nil`) claims of the next tokens; raw JSON.
        var claims: [String: String?] = [:]
        var settings: [String: String?] = [:]
        var codes: [String: [String: String]] = [:]
        /// `nil`: works. Otherwise every request fails.
        var isDown = false
        var requests: [ProviderRequest] = []
    }

    let issuer: String
    let clock: TestClock
    let state: Mutex<State>

    init(issuer: String = "https://id.example", clock: TestClock) throws {
        self.issuer = issuer
        self.clock = clock
        state = Mutex(State(signer: try FakeSigner()))
    }

    func change(_ body: (inout sending State) -> Void) { state.withLock { body(&$0) } }
    func requests(_ part: String) -> [ProviderRequest] { state.withLock { $0.requests.filter { $0.url.contains(part) } } }

    func authorize(_ location: String, extra: [(String, String)]? = nil) throws -> String {
        let parts = location.split(separator: "?", maxSplits: 1)
        let query = FormEncoding.decode(String(parts[1]))!
        let code = Session.randomID()
        state.withLock { $0.codes[code] = query }
        return query["redirect_uri"]! + "?" + FormEncoding.encode([("code", code), ("state", query["state"]!)] + (extra ?? [("iss", issuer)]))
    }

    func send(_ request: ProviderRequest) async throws -> ProviderResponse {
        try state.withLock { state in
            state.requests.append(request)
            struct Down: Error {}
            if state.isDown { throw Down() }
            func json(_ members: [String: String?]) -> ProviderResponse {
                let text = members.compactMap { name, value in value.map { "\"\(name)\":\($0)" } }.joined(separator: ",")
                return ProviderResponse(status: 200, body: Array("{\(text)}".utf8))
            }
            switch request.url {
            case issuer + "/.well-known/openid-configuration":
                var members: [String: String?] = [
                    "issuer": "\"\(issuer)\"", "authorization_endpoint": "\"\(issuer)/authorize\"",
                    "token_endpoint": "\"\(issuer)/token\"", "jwks_uri": "\"\(issuer)/keys\"",
                    "authorization_response_iss_parameter_supported": "true",
                ]
                members.merge(state.settings) { $1 }
                return json(members)
            case issuer + "/keys":
                return ProviderResponse(status: 200, body: Array(state.signer.keySetJSON.utf8))
            case issuer + "/token":
                let form = FormEncoding.decode(request.form ?? "") ?? [:]
                // A code works once, for the client, address and PKCE verifier it was made for.
                guard let query = state.codes.removeValue(forKey: form["code"] ?? ""), form["grant_type"] == "authorization_code",
                      form["redirect_uri"] == query["redirect_uri"], query["code_challenge_method"] == "S256",
                      SignIn.challenge(form["code_verifier"] ?? "") == query["code_challenge"] else {
                    return ProviderResponse(status: 400, body: Array(#"{"error":"invalid_grant"}"#.utf8))
                }
                var claims: [String: String?] = [
                    "iss": "\"\(issuer)\"", "sub": "\"\(state.subject)\"", "aud": "\"\(query["client_id"]!)\"", "nonce": "\"\(query["nonce"]!)\"",
                    "iat": "\(clock.now)", "exp": "\(clock.now + 300)", "auth_time": "\(clock.now)",
                ]
                claims.merge(state.claims) { $1 }
                let text = claims.compactMap { name, value in value.map { "\"\(name)\":\($0)" } }.joined(separator: ",")
                return json(["id_token": "\"\(try state.signer.token("{\(text)}"))\"", "token_type": "\"Bearer\""])
            default:
                return ProviderResponse(status: 404, body: [])
            }
        }
    }
}

/// Sends each request to the provider whose address it has.
struct Providers: ProviderTransport {
    let all: [FakeProvider]
    func send(_ request: ProviderRequest) async throws -> ProviderResponse {
        try await all.first { request.url.hasPrefix($0.issuer + "/") }!.send(request)
    }
}

/// A browser: keeps cookies, says where its requests come from.
final class Browser {
    struct Reply {
        let response: HTTPResponse
        var status: Int { response.status.code }
        var location: String { response.headers.firstValueString(for: .location) ?? "" }
        var cacheControl: String { response.headers.firstValueString(for: .cacheControl) ?? "" }
        var text: String {
            guard case .bytes(let buffer) = response.body else { return "" }
            return buffer.withUnsafeReadableBytes { String(decoding: $0, as: UTF8.self) }
        }
    }

    static let page = [("Accept", "text/html"), ("Sec-Fetch-Mode", "navigate")]
    let signIn: SignIn
    let app: App
    var cookies: [String: String] = [:]

    init(_ signIn: SignIn, app: App = App()) {
        self.signIn = signIn
        self.app = app
    }

    func send(_ method: HTTPMethod = .get, _ address: String, _ headers: [(String, String)] = Browser.page) async throws -> Reply {
        let local = address.hasPrefix(signIn.origin) ? String(address.dropFirst(signIn.origin.count)) : address
        let parts = local.split(separator: "?", maxSplits: 1).map(String.init)
        let storage = HTTPRequestStorage()
        func add(_ text: String) -> ByteView {
            let start = storage.buffer.writerIndex
            storage.buffer.append(contentsOf: Array(text.utf8))
            return ByteView(offset: start, length: text.utf8.count)
        }
        let path = add(parts[0]), query = parts.count > 1 ? add(parts[1]) : .empty
        appendFields(headers + cookies.sorted { $0.key < $1.key }.map { ("Cookie", "\($0.key)=\($0.value)") }, to: storage)
        let request = HTTPRequest(method: method, path: path, query: query, headers: storage.fieldsView)
        let response = try await signIn.handle(request, context: RequestContext(connection: ConnectionInfo()), next: app)
        for value in response.headers.allValues(.setCookie) {
            let pair = value.prefix { $0 != ";" }.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            cookies[pair[0]] = value.contains("Max-Age=0") ? nil : pair[1]
        }
        return Reply(response: response)
    }

    /// The whole flow: to the provider and back.
    @discardableResult
    func signIn(at provider: FakeProvider, path: String = "/sign-in") async throws -> Reply {
        try await send(.get, provider.authorize(send(.get, path).location))
    }
}

extension HTTPFields {
    func allValues(_ name: HTTPFieldName) -> [String] {
        (0..<count).filter { self[$0].name == name }.map { valueString(at: $0) }
    }
}

/// Answers with who is signed in. `/approve` asks for an approval.
struct App: HTTPHandler {
    var signIn: SignIn?
    var cacheControl: String?

    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        if let signIn, let session = context.session, request.string(of: request.path) == "/approve" {
            return await signIn.requestApproval(of: "message-1", in: session, returnTo: "/outbox")
        }
        let text = context.session.map { "\($0.identity.issuer) \($0.identity.subject)" } ?? "nobody"
        var response = HTTPResponse(body: .bytes(ByteBuffer(bytes: Array(text.utf8))))
        if let cacheControl { response.headers.append(.cacheControl, string: cacheControl) }
        return response
    }
}
