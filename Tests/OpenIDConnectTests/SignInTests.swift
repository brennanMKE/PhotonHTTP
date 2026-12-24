import Auth
import HTTPCore
import Synchronization
import Testing
@testable import OpenIDConnect

final class Box<Value: Sendable>: Sendable {
    let value: Mutex<Value>
    init(_ value: Value) { self.value = Mutex(value) }
}

/// #0288 and #0289: the whole flow between a browser, this site and a provider, all in memory.
@Suite struct SignInTests {
    static let origin = "https://mail.example"
    static let fromHere = [("Origin", origin), ("Sec-Fetch-Site", "same-origin")]
    let clock = TestClock()

    func make(_ providers: [(String, FakeProvider)], secret: String? = "s3cret/ä", access: SignIn.Access = .required(),
              accepts: @escaping @Sendable (Session) -> Bool = { _ in true },
              approved: (@Sendable (Approval) async throws -> HTTPResponse)? = nil,
              admits: @escaping @Sendable (IDToken, String) async throws -> Bool = { _, _ in true }) throws -> SignIn {
        try SignIn(origin: Self.origin,
                   providers: providers.map { try ProviderConfiguration(name: $0, displayName: "<\($0)>", issuer: $1.issuer, clientID: "app", clientSecret: secret) },
                   keys: SessionTests.keys, access: access, transport: Providers(all: providers.map(\.1)), clock: clock.clock,
                   accepts: accepts, approved: approved, admits: admits)
    }

    @Test func personSignsInAndOut() async throws {
        let provider = try FakeProvider(clock: clock)
        let browser = Browser(try make([("home", provider)]))

        let first = try await browser.send(.get, "/inbox?page=2")
        #expect(first.status == 303 && first.location == "/sign-in?return_to=%2Finbox%3Fpage%3D2" && first.cacheControl == "no-store")
        let start = try await browser.send(.get, first.location)
        #expect(start.status == 303 && start.location.hasPrefix("https://id.example/authorize?response_type=code&client_id=app&"))
        #expect(!start.location.contains("prompt=") && start.location.contains("scope=openid&"))
        // The verifier and nonce are not in the browser's cookie.
        let query = try #require(FormEncoding.decode(String(start.location.split(separator: "?")[1])))
        #expect(!browser.cookies.values.contains { $0.contains(query["nonce"]!) || $0.contains(query["code_challenge"]!) })

        let back = try await browser.send(.get, provider.authorize(start.location))
        #expect(back.status == 303 && back.location == "/inbox?page=2")
        #expect(Array(browser.cookies.keys) == ["__Host-photon-session"])
        let inbox = try await browser.send(.get, back.location)
        #expect(inbox.status == 200 && inbox.text == "https://id.example user-1" && inbox.cacheControl == "private")

        // The client proved itself with Basic, form-encoded first.
        let token = try #require(provider.requests("/token").first)
        #expect(token.authorization == "Basic " + Base64.encode(Array("app:s3cret%2F%C3%A4".utf8), alphabet: .standard, padded: true))

        #expect(try await browser.send(.get, "/sign-out").status == 405)
        #expect(try await browser.send(.post, "/sign-out", [("Origin", "https://evil.example")]).status == 403)
        #expect(!browser.cookies.isEmpty)
        #expect(try await browser.send(.post, "/sign-out", Self.fromHere).status == 200)
        #expect(browser.cookies.isEmpty)
        #expect(try await browser.send(.get, "/inbox").status == 303)
    }

    @Test func requestsWithoutASession() async throws {
        let provider = try FakeProvider(clock: clock)
        let browser = Browser(try make([("home", provider)], access: .required(except: ["/healthz"])))
        #expect(try await browser.send(.get, "/api", [("Accept", "application/json")]).status == 401)
        #expect(try await browser.send(.get, "/api", [("Sec-Fetch-Mode", "cors"), ("Accept", "text/html")]).status == 401)
        #expect(try await browser.send(.post, "/api").status == 401)
        #expect(try await browser.send(.get, "/healthz").text == "nobody")
        for path in ["/healthz/", "/%68ealthz", "/healthz/../inbox", "/Healthz", "//healthz"] {
            #expect(try await browser.send(.get, path).status == 303, "\(path)")
        }
        let optional = Browser(try make([("home", provider)], access: .optional))
        #expect(try await optional.send(.get, "/inbox").text == "nobody")
    }

    @Test func answersFromElsewhereAreRefused() async throws {
        let provider = try FakeProvider(clock: clock)
        let signIn = try make([("home", provider)])
        // Another browser's answer: signing someone in as the attacker.
        let attacker = Browser(signIn), victim = Browser(signIn)
        let stolen = try provider.authorize(try await attacker.send(.get, "/sign-in").location)
        #expect(try await victim.send(.get, stolen).status == 400)
        _ = try await victim.send(.get, "/sign-in")
        #expect(try await victim.send(.get, stolen).status == 400)
        #expect(victim.cookies.isEmpty && provider.requests("/token").isEmpty)

        // Used twice, too late, changed, or without its parts.
        let browser = Browser(signIn)
        let answer = try provider.authorize(try await browser.send(.get, "/sign-in").location)
        let attempt = browser.cookies
        #expect(try await browser.send(.get, answer).status == 303)
        browser.cookies = attempt
        #expect(try await browser.send(.get, answer).status == 502)      // the provider refuses the code
        for change in [("state=", "state=x"), ("code=", "code2="), ("&iss=", "&iss2="), ("id.example", "evil.example"), ("code=", "error=access_denied&code2="), ("state=", "state=a&state=")] {
            let start = try await browser.send(.get, "/sign-in")
            let changed = try provider.authorize(start.location).replacing(change.0, with: change.1, maxReplacements: 1)
            #expect(try await browser.send(.get, changed).status == 400, "\(change)")
            #expect(browser.cookies["__Host-photon-session"] == nil)
        }
        let late = try provider.authorize(try await browser.send(.get, "/sign-in").location)
        clock.advance(600)
        #expect(try await browser.send(.get, late).status == 400)
    }

    @Test func providersCannotStandInForEachOther() async throws {
        let home = try FakeProvider(clock: clock), work = try FakeProvider(issuer: "https://work.example/id", clock: clock)
        let browser = Browser(try make([("home", home), ("work", work)]))
        let choice = try await browser.send(.get, "/sign-in?return_to=/a%22b")
        #expect(choice.status == 200 && choice.text.contains("&lt;work&gt;") && choice.text.contains("href=\"/sign-in/work?return_to=%2Fa%22b\""))
        #expect(try await browser.signIn(at: work, path: "/sign-in/work").status == 303)
        #expect(try await browser.send(.get, "/").text == "https://work.example/id user-1")

        // The answer to a sign-in at one arrives at the other's address.
        let other = Browser(browser.signIn)
        let answer = try work.authorize(try await other.send(.get, "/sign-in/work").location)
        #expect(try await other.send(.get, answer.replacing("/sign-in/work/", with: "/sign-in/home/")).status == 400)
        #expect(home.requests("/token").isEmpty)
        #expect(try await other.send(.get, "/sign-in/nobody").status == 404)
    }

    @Test func badTokensAndRefusedPeople() async throws {
        let provider = try FakeProvider(clock: clock)
        let signIn = try make([("home", provider)], admits: { token, name in token.identity.subject == "user-1" && name == "home" })
        for claims in [["nonce": #""x""#], ["aud": #""other""#], ["iss": #""https://evil.example""#], ["exp": "1"]] as [[String: String?]] {
            provider.change { $0.claims = claims }
            let browser = Browser(signIn)
            #expect(try await browser.signIn(at: provider).status == 502, "\(claims)")
            #expect(browser.cookies.isEmpty)
        }
        provider.change { $0.claims = [:]; $0.subject = "stranger" }
        let browser = Browser(signIn)
        #expect(try await browser.signIn(at: provider).status == 403)
        #expect(browser.cookies.isEmpty)
    }

    @Test func forgedRequestsAreRefused() async throws {
        let provider = try FakeProvider(clock: clock)
        let browser = Browser(try make([("home", provider)]))
        try await browser.signIn(at: provider)
        #expect(try await browser.send(.post, "/send", Self.fromHere).status == 200)
        #expect(try await browser.send(.post, "/send", [("Sec-Fetch-Site", "same-origin")]).status == 200)
        for headers in [[("Origin", "https://evil.example")], [("Origin", "null")], [("Origin", "http://mail.example")], [("Origin", "https://mail.example:8443")],
                        [("Sec-Fetch-Site", "same-site")], [("Sec-Fetch-Site", "cross-site")], [("Origin", Self.origin), ("Origin", "https://evil.example")], []] {
            #expect(try await browser.send(.post, "/send", headers).status == 403, "\(headers)")
            #expect(try await browser.send(.delete, "/send", headers).status == 403)
            #expect(try await browser.send(.get, "/socket", headers + [("Upgrade", "websocket")]).status == 403)
        }
        // A link from another site still opens a page.
        #expect(try await browser.send(.get, "/inbox", Browser.page + [("Sec-Fetch-Site", "cross-site")]).status == 200)
    }

    @Test(arguments: ["//evil.example", "/\\evil.example", "https://evil.example", "/%0d%0aSet-Cookie:x", "/a%5Cb", "", "evil", "/sign-in/home", "/sign-out"])
    func returnAddressStaysOnThisSite(address: String) async throws {
        let provider = try FakeProvider(clock: clock)
        let browser = Browser(try make([("home", provider)]))
        #expect(try await browser.signIn(at: provider, path: "/sign-in?return_to=\(address)").location == "/")
    }

    @Test func sessionsEndAndCanBeRefused() async throws {
        let provider = try FakeProvider(clock: clock)
        let removed = Box(false)
        let browser = Browser(try make([("home", provider)], accepts: { _ in !removed.value.withLock { $0 } }))
        try await browser.signIn(at: provider)
        removed.value.withLock { $0 = true }
        #expect(try await browser.send(.get, "/").status == 303)
        removed.value.withLock { $0 = false }
        #expect(try await browser.send(.get, "/").status == 200)
        clock.advance(8 * 3600)
        #expect(try await browser.send(.get, "/").status == 303)
    }

    @Test func responsesAreNeverPublic() async throws {
        let provider = try FakeProvider(clock: clock)
        let signIn = try make([("home", provider)])
        for (sent, expected) in [("public, max-age=60", "private, max-age=60"), ("no-store", "no-store")] {
            let browser = Browser(signIn, app: App(cacheControl: sent))
            try await browser.signIn(at: provider)
            #expect(try await browser.send(.get, "/").cacheControl == expected)
        }
    }

    // MARK: The provider's side (#0286)

    @Test func keysAreFetchedAgainWhenTheyChange() async throws {
        let provider = try FakeProvider(clock: clock)
        let signIn = try make([("home", provider)])
        try await Browser(signIn).signIn(at: provider)
        try await Browser(signIn).signIn(at: provider)
        #expect(provider.requests("/keys").count == 1 && provider.requests("openid-configuration").count == 1)
        let signer = try FakeSigner(id: "k2")
        provider.change { $0.signer = signer }
        #expect(try await Browser(signIn).signIn(at: provider).status == 502)   // at most once a minute
        #expect(provider.requests("/keys").count == 1)
        clock.advance(60)
        #expect(try await Browser(signIn).signIn(at: provider).status == 303)
        #expect(provider.requests("/keys").count == 2)
    }

    @Test func providerThatIsDownIsNotAskedForEveryVisitor() async throws {
        let provider = try FakeProvider(clock: clock)
        let signIn = try make([("home", provider)])
        provider.change { $0.isDown = true }
        for _ in 0..<5 { #expect(try await Browser(signIn).send(.get, "/sign-in").status == 502) }
        #expect(provider.requests("id.example").count == 1)
        provider.change { $0.isDown = false }
        clock.advance(5)
        #expect(try await Browser(signIn).signIn(at: provider).status == 303)
    }

    @Test(arguments: [["issuer": #""https://evil.example""#], ["token_endpoint": #""http://id.example/token""#], ["jwks_uri": nil],
                      ["authorization_endpoint": #""https://id.example/a#b""#], ["authorization_endpoint": #""javascript:alert(1)""#]] as [[String: String?]])
    func badSettingsAreRefused(settings: [String: String?]) async throws {
        let provider = try FakeProvider(clock: clock)
        provider.change { $0.settings = settings }
        #expect(try await Browser(try make([("home", provider)])).send(.get, "/sign-in").status == 502)
    }

    @Test func otherWaysToProveTheClient() async throws {
        let provider = try FakeProvider(clock: clock)
        provider.change { $0.settings = ["token_endpoint_auth_methods_supported": #"["client_secret_post"]"#] }
        #expect(try await Browser(try make([("home", provider)])).signIn(at: provider).status == 303)
        #expect(try await Browser(try make([("home", provider)], secret: nil)).signIn(at: provider).status == 303)
        let requests = provider.requests("/token")
        #expect(requests.allSatisfy { $0.authorization == nil && $0.form!.contains("client_id=app") })
        #expect(requests[0].form!.contains("client_secret=s3cret%2F%C3%A4") && !requests[1].form!.contains("client_secret"))
        provider.change { $0.settings = ["token_endpoint_auth_methods_supported": #"["private_key_jwt"]"#] }
        #expect(try await Browser(try make([("home", provider)])).signIn(at: provider).status == 502)
    }

    @Test func settingsThatCannotWork() throws {
        func provider(_ name: String = "a", _ issuer: String = "https://id.example", loopback: Bool = false) throws -> ProviderConfiguration {
            try ProviderConfiguration(name: name, issuer: issuer, clientID: "app", allowsInsecureLoopback: loopback)
        }
        for name in ["", "A", "a/b"] { #expect(throws: SignInConfigurationError.self) { try provider(name) } }
        for issuer in ["http://id.example", "https://", "https://a@b", "https://a?b", "ftp://a", "https://a b", "http://127.0.0.1:1"] {
            #expect(throws: SignInConfigurationError.self, "\(issuer)") { try provider("a", issuer) }
        }
        _ = try provider("a", "http://127.0.0.1:1", loopback: true)
        #expect(throws: SignInConfigurationError.self) { try provider("a", "http://127.0.0.1.evil.example", loopback: true) }
        func signIn(_ origin: String = Self.origin, _ providers: [ProviderConfiguration]) throws {
            _ = try SignIn(origin: origin, providers: providers, keys: SessionTests.keys) { _, _ in true }
        }
        try signIn("https://host.ts.net:8443", [provider()])
        for origin in ["https://mail.example/", "https://Mail.example", "mail.example", "http://mail.example", "https://a/b"] {
            #expect(throws: SignInConfigurationError.self, "\(origin)") { try signIn(origin, [provider()]) }
        }
        #expect(throws: SignInConfigurationError.self) { try signIn(Self.origin, []) }
        #expect(throws: SignInConfigurationError.self) { try signIn(Self.origin, [provider(), provider()]) }
    }

    // MARK: Approvals (#0289)

    @Test func approvalNeedsAFreshSignIn() async throws {
        let provider = try FakeProvider(clock: clock)
        let given = Box<[Approval]>([])
        let signIn = try make([("home", provider)], approved: { approval in
            given.value.withLock { $0.append(approval) }
            return HTTPResponse(status: .noContent)
        })
        let browser = Browser(signIn, app: App(signIn: signIn))
        try await browser.signIn(at: provider)
        clock.advance(1000)
        #expect(try await browser.send(.post, "/approve", [("Origin", "https://evil.example")]).status == 403)

        let ask = try await browser.send(.post, "/approve", Self.fromHere)
        #expect(ask.status == 303 && ask.location.contains("&prompt=login&max_age=0"))
        clock.advance(30)
        #expect(try await browser.send(.get, provider.authorize(ask.location)).status == 204)
        let approval = try #require(given.value.withLock { $0.first })
        #expect(approval.action == "message-1" && approval.identity.subject == "user-1" && approval.authenticatedAt == clock.now)
        #expect(approval.id != approval.session.id && browser.cookies["__Host-photon-sign-in"] == nil)

        // An old sign-in, no time, or someone else.
        for (claims, status) in [(["auth_time": "\(clock.now - 1000)"], 502), (["auth_time": nil], 502), (["sub": #""user-2""#], 403)] as [([String: String?], Int)] {
            provider.change { $0.claims = claims }
            let ask = try await browser.send(.post, "/approve", Self.fromHere)
            #expect(try await browser.send(.get, provider.authorize(ask.location)).status == status, "\(claims)")
        }
        provider.change { $0.claims = [:] }

        // The answer to an ordinary sign-in is no approval, and one for an approval is no sign-in.
        try await browser.signIn(at: provider)
        #expect(given.value.withLock { $0.count } == 1)
        let last = try await browser.send(.post, "/approve", Self.fromHere)
        let answer = try provider.authorize(last.location)
        browser.cookies["__Host-photon-session"] = nil
        #expect(try await browser.send(.get, answer).status == 403)
        #expect(browser.cookies.isEmpty && given.value.withLock { $0.count } == 1)
    }

    @Test func tokenForOneActionFitsNoOther() {
        var a = SignIn.Attempt(provider: "home", state: "s", returnTo: "/", startedAt: 1), b = a
        #expect(a.secret("nonce", keys: SessionTests.keys) == b.secret("nonce", keys: SessionTests.keys))
        #expect(a.secret("nonce", keys: SessionTests.keys) != a.secret("pkce", keys: SessionTests.keys))
        (a.action, b.action) = ("one", "two")
        #expect(a.secret("nonce", keys: SessionTests.keys) != b.secret("nonce", keys: SessionTests.keys))
    }

    @Test func approvalWithoutAHandlerIsNotStarted() async throws {
        let provider = try FakeProvider(clock: clock)
        let signIn = try make([("home", provider)])
        let browser = Browser(signIn, app: App(signIn: signIn))
        try await browser.signIn(at: provider)
        #expect(try await browser.send(.post, "/approve", Self.fromHere).status == 500)
    }
}
