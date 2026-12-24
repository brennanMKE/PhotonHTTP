public import Auth
public import HTTPCore

/// Someone signed in again to approve one action (``SignIn/requestApproval(of:in:returnTo:)``).
///
/// It is handed over once, in the request that completes it, and is never a cookie: a
/// ``Session`` can't be turned into one. Record ``id`` and accept it once.
public struct Approval: Sendable, Hashable {
    /// Random, different for every request for approval.
    public let id: String
    /// The text the app passed for the action.
    public let action: String
    /// The same person as in ``session``.
    public let identity: Identity
    /// The session that asked.
    public let session: Session
    /// When the provider says the person signed in, seconds since 1970.
    public let authenticatedAt: Int64
}

/// Signs people in with an OpenID Connect provider, for everything after it in the chain (M22).
///
/// ```swift
/// let signIn = try SignIn(origin: "https://mail.example", providers: [provider], keys: keys) { token, _ in
///     members.contains(token.identity)      // who may join is the app's decision
/// }
/// Server(…) { signIn; app }                 // app reads context.session
/// ```
///
/// - `GET /sign-in` starts, `GET /sign-in/NAME/callback` receives the provider's answer (register
///   that address there), and `POST /sign-out` ends the session.
/// - The authorization code flow with PKCE, `state` and `nonce`. An unfinished sign-in is in a
///   signed cookie; nothing is kept on the server.
/// - Requests that could change something are refused when another site sent them.
/// - Without a session, a page is redirected to sign in and anything else gets `401`.
public struct SignIn: HTTPMiddleware {
    /// Which requests need a session.
    public enum Access: Sendable {
        /// Every request, except these exact paths. The comparison is byte for byte, so another
        /// spelling of a path is never let through by mistake.
        case required(except: Set<String> = [])
        /// None: handlers look at ``HTTPCore/RequestContext/session`` themselves.
        case optional
    }

    /// Seconds an unfinished sign-in stays valid.
    static let attemptLifetime: Int64 = 600
    static let maximumReturnLength = 1024
    static let maximumActionLength = 256

    public let origin: String
    public let access: Access
    /// Seconds a session lasts.
    public let sessionLifetime: Int64
    public let signInPath: String
    public let signOutPath: String

    let providers: [ProviderClient]
    let keys: CookieKeys
    let clock: AuthClock
    let sessionCookie: String
    let attemptCookie: String
    let admits: @Sendable (IDToken, String) async throws -> Bool
    let accepts: @Sendable (Session) -> Bool
    let approved: (@Sendable (Approval) async throws -> HTTPResponse)?
    let log: @Sendable (String) -> Void

    /// - Parameters:
    ///   - origin: this site's address as browsers see it, for example `https://mail.example` or
    ///     `https://host.ts.net:8443`. It is not taken from the request, which can lie.
    ///   - keys: secrets that sign the cookies.
    ///   - cookieSuffix: tells apart two apps on one host name: browsers share cookies between
    ///     ports.
    ///   - accepts: called for every request with a session; `false` treats the person as signed
    ///     out. It runs on the request path, so it must not wait or take a shared lock.
    ///   - approved: answers when a requested approval is complete.
    ///   - log: receives one line when a sign-in fails, without secrets.
    ///   - admits: whether this person may use the app, given the token and the provider's name.
    ///     Having an account at the provider is never enough by itself.
    public init(origin: String, providers: [ProviderConfiguration], keys: CookieKeys,
                access: Access = .required(), sessionLifetime: Int64 = 8 * 3600,
                signInPath: String = "/sign-in", signOutPath: String = "/sign-out", cookieSuffix: String = "",
                transport: any ProviderTransport = URLSessionProviderTransport(), clock: AuthClock = .system,
                accepts: @escaping @Sendable (Session) -> Bool = { _ in true },
                approved: (@Sendable (Approval) async throws -> HTTPResponse)? = nil,
                log: @escaping @Sendable (String) -> Void = { _ in },
                admits: @escaping @Sendable (IDToken, String) async throws -> Bool) throws(SignInConfigurationError) {
        guard EndpointURL.isAllowed(origin, insecureLoopback: true),
              !origin.drop(while: { $0 != ":" }).dropFirst(3).contains(where: { $0 == "/" || $0 == "?" }),
              origin == origin.lowercased() else {
            throw SignInConfigurationError("the origin must be like https://mail.example, in lowercase and without a path")
        }
        guard !providers.isEmpty else { throw SignInConfigurationError("sign-in needs a provider") }
        guard Set(providers.map(\.name)).count == providers.count else { throw SignInConfigurationError("two providers have the same name") }
        for path in [signInPath, signOutPath] {
            guard path.count > 1, !path.hasSuffix("/"), Self.isLocalPath(path), !path.contains("?") else {
                throw SignInConfigurationError("\"\(path)\" can't be used as a sign-in or sign-out path")
            }
        }
        guard signInPath != signOutPath, !signOutPath.hasPrefix(signInPath + "/") else {
            throw SignInConfigurationError("the sign-out path must not be the sign-in path or inside it")
        }
        guard cookieSuffix.utf8.allSatisfy({ (0x61...0x7A).contains($0) || (0x30...0x39).contains($0) || $0 == 0x2D }) else {
            throw SignInConfigurationError("the cookie suffix must be lowercase letters, digits and \"-\"")
        }
        guard sessionLifetime > 0, sessionLifetime <= 400 * 86_400 else {
            throw SignInConfigurationError("a session must last between 1 second and 400 days")
        }
        self.origin = origin
        self.access = access
        self.sessionLifetime = sessionLifetime
        self.signInPath = signInPath
        self.signOutPath = signOutPath
        self.providers = providers.map { ProviderClient($0, transport: transport, clock: clock) }
        self.keys = keys
        self.clock = clock
        let suffix = cookieSuffix.isEmpty ? "" : "-" + cookieSuffix
        sessionCookie = Session.cookieName + suffix
        attemptCookie = "__Host-photon-sign-in" + suffix
        self.admits = admits
        self.accepts = accepts
        self.approved = approved
        self.log = log
    }

    // MARK: Requests

    public func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext, next: Next) async throws -> HTTPResponse {
        let path = request.string(of: request.path)
        if path == signOutPath { return signOut(request) }
        if path == signInPath || path.hasPrefix(signInPath + "/") {
            guard request.method == .get || request.method == .head else { return Self.methodNotAllowed("GET, HEAD") }
            return await signInRoute(String(path.dropFirst(signInPath.count)), request)
        }

        guard let session = session(of: request) else {
            switch access {
            case .optional: return try await next.handle(request, context: context)
            case .required(let open) where open.contains(path): return try await next.handle(request, context: context)
            case .required: return signInNeeded(request, path: path)
            }
        }
        // The cookie came along by itself, so make sure that this site's own page sent the request.
        guard !Self.canChangeSomething(request) || isFromThisSite(request) else { return Self.page(.forbidden, "This request came from another site.") }
        var context = context
        context[SessionKey.self] = session
        return Self.privatelyCached(try await next.handle(request, context: context))
    }

    /// The session of a request, if there is one and the app accepts it.
    public func session(of request: HTTPRequest) -> Session? {
        guard let session = Session(headers: request.headers, cookie: sessionCookie, keys: keys, now: clock.now()),
              accepts(session) else { return nil }
        return session
    }

    /// Sends the person to the provider to sign in again, for `action` alone. When they are back,
    /// `approved` is called with an ``Approval`` that names it.
    ///
    /// Pass text that identifies exactly what is approved, for example a hash of the message
    /// (up to 256 bytes). Return the response from a handler; it must answer a request that
    /// changes something, so that another site can't start it.
    ///
    /// This trusts the provider to ask again and to tell the truth about when it did. One that
    /// doesn't send `auth_time` can't be used for approvals.
    public func requestApproval(of action: String, in session: Session, returnTo path: String = "/") async -> HTTPResponse {
        guard approved != nil, !action.isEmpty, action.utf8.count <= Self.maximumActionLength,
              let provider = providers.first(where: { $0.configuration.issuer == session.identity.issuer }) else {
            log("sign-in: an approval was requested that can't be given")
            return Self.page(.internalServerError, "This can't be approved.")
        }
        return await start(provider, returnTo: path, approval: (action, session))
    }

    // MARK: Sign-in

    private func signInRoute(_ rest: String, _ request: HTTPRequest) async -> HTTPResponse {
        guard let query = FormEncoding.decode(request.string(of: request.query)) else {
            return Self.page(.badRequest, "This address is not valid.")
        }
        if rest.isEmpty {
            if providers.count == 1 { return await start(providers[0], returnTo: query["return_to"], approval: nil) }
            return choices(returnTo: query["return_to"])
        }
        for provider in providers {
            let name = "/" + provider.configuration.name
            if rest == name { return await start(provider, returnTo: query["return_to"], approval: nil) }
            if rest == name + "/callback" { return await finish(provider, query: query, request) }
        }
        return Self.page(.notFound, "There is no such page.")
    }

    /// An unfinished sign-in, kept in a signed cookie. `state` is random; the nonce and the PKCE
    /// verifier are computed from it with the server's secret, so the browser never has them.
    struct Attempt: Equatable {
        var provider: String
        var state: String
        var returnTo: String
        var startedAt: Int64
        /// For an approval: the action and the session that asked. Empty for a sign-in.
        var action = ""
        var sessionID = ""

        var fields: [String] { [provider, state, returnTo, String(startedAt), action, sessionID] }

        init(provider: String, state: String, returnTo: String, startedAt: Int64) {
            (self.provider, self.state, self.returnTo, self.startedAt) = (provider, state, returnTo, startedAt)
        }

        init?(cookie: String, keys: CookieKeys) {
            guard let fields = SignedValue.open(cookie, count: 6, for: .signIn, keys: keys), let startedAt = Int64(fields[3]) else { return nil }
            self.init(provider: fields[0], state: fields[1], returnTo: fields[2], startedAt: startedAt)
            (action, sessionID) = (fields[4], fields[5])
        }

        /// Bound to everything in the attempt, so a token for one action fits no other.
        func secret(_ use: String, keys: CookieKeys) -> String {
            let text = fields.map { Base64.encode(Array($0.utf8), alphabet: .url, padded: false) }.joined(separator: ".")
            return Base64.encode(CookieKeys.hmac(keys.secrets[0], "photon-oidc-1-\(use):\(text)"), alphabet: .url, padded: false)
        }
    }

    private func redirectURI(_ provider: ProviderClient) -> String {
        "\(origin)\(signInPath)/\(provider.configuration.name)/callback"
    }

    private func start(_ provider: ProviderClient, returnTo: String?, approval: (action: String, session: Session)?) async -> HTTPResponse {
        let settings: ProviderSettings
        do {
            settings = try await provider.settings()
        } catch {
            log("sign-in: \(provider.configuration.name): \(error)")
            return Self.page(.badGateway, "The sign-in service can't be reached. Try again in a moment.")
        }
        var attempt = Attempt(provider: provider.configuration.name, state: Session.randomID(), returnTo: localReturn(returnTo), startedAt: clock.now())
        if let approval { (attempt.action, attempt.sessionID) = (approval.action, approval.session.id) }
        guard let cookie = SignedValue.seal(attempt.fields, for: .signIn, keys: keys) else {
            return Self.page(.badRequest, "This address is too long.")
        }

        var fields = [
            ("response_type", "code"), ("client_id", provider.configuration.clientID), ("redirect_uri", redirectURI(provider)),
            ("scope", provider.configuration.scopes.joined(separator: " ")), ("state", attempt.state),
            ("nonce", attempt.secret("nonce", keys: keys)),
            ("code_challenge", Self.challenge(attempt.secret("pkce", keys: keys))), ("code_challenge_method", "S256"),
        ]
        if approval != nil { fields += [("prompt", "login"), ("max_age", "0")] }
        let endpoint = settings.authorizationEndpoint
        let location = endpoint + (endpoint.contains("?") ? "&" : "?") + FormEncoding.encode(fields)
        return Self.redirect(location, cookies: [HostCookie.set(attemptCookie, cookie, maxAge: Self.attemptLifetime)])
    }

    /// The PKCE `S256` challenge (RFC 7636 §4.2).
    static func challenge(_ verifier: String) -> String {
        Base64.encode(Digest.sha256(Array(verifier.utf8)), alphabet: .url, padded: false)
    }

    /// The provider's answer. Whatever happens, the attempt is over: its cookie is removed.
    private func finish(_ provider: ProviderClient, query: [String: String], _ request: HTTPRequest) async -> HTTPResponse {
        let name = provider.configuration.name
        func fail(_ reason: String, _ status: HTTPStatus = .badRequest,
                  _ text: String = "The sign-in didn't work, or it took too long. Please start again.") -> HTTPResponse {
            log("sign-in: \(name): \(reason)")
            return Self.page(status, text, link: signInPath, cookies: [HostCookie.clear(attemptCookie)])
        }
        // Started in this browser, at this provider, and not long ago.
        let now = clock.now()
        guard let cookie = HostCookie.value(attemptCookie, in: request.headers), let attempt = Attempt(cookie: cookie, keys: keys) else {
            return fail("an answer without a sign-in in progress")
        }
        guard attempt.provider == name, let state = query["state"], ConstantTime.equals(Array(state.utf8), Array(attempt.state.utf8)) else {
            return fail("the answer belongs to another sign-in")
        }
        guard now >= attempt.startedAt - 60, now < attempt.startedAt + Self.attemptLifetime else { return fail("the sign-in took too long") }

        let token: IDToken
        do throws(ProviderError) {
            let settings = try await provider.settings()
            // RFC 9207: an answer from one provider must not pass for another's.
            guard query["iss"] == nil ? !settings.sendsIssuer : query["iss"] == provider.configuration.issuer else {
                return fail("the answer names another issuer")
            }
            if let error = query["error"] {
                return fail("the provider answered \(ProviderClient.isPlainCode(error) ? error : "with an error")")
            }
            guard let code = query["code"], !code.isEmpty else { return fail("an answer without a code") }
            token = try await provider.redeem(code: code, verifier: attempt.secret("pkce", keys: keys), redirectURI: redirectURI(provider),
                                              nonce: attempt.secret("nonce", keys: keys),
                                              maximumAge: attempt.action.isEmpty ? nil : now - attempt.startedAt)
        } catch {
            return fail("\(error)", .badGateway)
        }
        do {
            return attempt.action.isEmpty
                ? try await open(token, attempt, now: now, fail)
                : try await approve(token, attempt, request, fail)
        } catch {
            return fail("the app's decision failed: \(error)", .internalServerError)
        }
    }

    private typealias Failure = (String, HTTPStatus, String) -> HTTPResponse

    private func open(_ token: IDToken, _ attempt: Attempt, now: Int64, _ fail: Failure) async throws -> HTTPResponse {
        guard try await admits(token, attempt.provider) else {
            return fail("someone without access signed in", .forbidden, "You signed in, but this account has no access here.")
        }
        let session = Session(identity: token.identity, signedInAt: now, expiresAt: now + sessionLifetime)
        guard let cookie = session.cookie(sessionCookie, keys: keys) else {
            return fail("the identity is too long for a cookie", .internalServerError, "The sign-in didn't work.")
        }
        return Self.redirect(attempt.returnTo, cookies: [cookie, HostCookie.clear(attemptCookie)])
    }

    private func approve(_ token: IDToken, _ attempt: Attempt, _ request: HTTPRequest, _ fail: Failure) async throws -> HTTPResponse {
        guard let session = session(of: request), session.id == attempt.sessionID else {
            return fail("an approval outside the session that asked", .forbidden, "You were signed out. Nothing was approved.")
        }
        guard session.identity == token.identity else {
            return fail("someone else signed in for an approval", .forbidden, "You signed in with another account. Nothing was approved.")
        }
        guard let approved, let authenticatedAt = token.authenticatedAt else {
            return fail("an approval that can't be given", .forbidden, "Nothing was approved.")
        }
        var response = Self.privatelyCached(try await approved(
            Approval(id: attempt.state, action: attempt.action, identity: token.identity, session: session, authenticatedAt: authenticatedAt)))
        response.headers.append(.setCookie, string: HostCookie.clear(attemptCookie))
        return response
    }

    // MARK: Sign-out

    private func signOut(_ request: HTTPRequest) -> HTTPResponse {
        guard request.method == .post else { return Self.methodNotAllowed("POST") }
        guard isFromThisSite(request) else { return Self.page(.forbidden, "This request came from another site.") }
        return Self.page(.ok, "You are signed out.", link: signInPath, linkText: "Sign in",
                         cookies: [HostCookie.clear(sessionCookie), HostCookie.clear(attemptCookie)])
    }

    // MARK: Forged requests

    /// Anything but a plain read. A WebSocket starts as a `GET` (or an extended `CONNECT`) and is
    /// not covered by the browser's same-origin policy, so it counts.
    static func canChangeSomething(_ request: HTTPRequest) -> Bool {
        switch request.method {
        case .get, .head, .options: !request.connectProtocol.isEmpty || request.headers.contains(.upgrade)
        default: true
        }
    }

    /// Browsers say where a request comes from, and a page can't change it. A request with a
    /// session cookie that doesn't say is refused too.
    func isFromThisSite(_ request: HTTPRequest) -> Bool {
        let headers = request.headers
        let origins = headers.count(of: .origin)
        if origins > 0 { return origins == 1 && headers.firstValueString(for: .origin) == origin }
        guard let site = headers.firstValue(named: "sec-fetch-site") else { return false }
        return headers.string(of: site) == "same-origin"
    }

    // MARK: Return addresses

    /// A path on this site and nothing else: `//host`, `/\host` and control characters are ways
    /// to make a browser leave it.
    static func isLocalPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        guard bytes.first == UInt8(ascii: "/"), bytes.count <= maximumReturnLength else { return false }
        if bytes.count > 1, bytes[1] == UInt8(ascii: "/") { return false }
        return bytes.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != UInt8(ascii: "\\") && $0 != UInt8(ascii: "#") }
    }

    private func localReturn(_ path: String?) -> String {
        guard let path, Self.isLocalPath(path), !path.hasPrefix(signInPath), !path.hasPrefix(signOutPath) else { return "/" }
        return path
    }

    // MARK: Responses

    /// A person's browser opening a page is sent to sign in; a script or an API client is told.
    private func signInNeeded(_ request: HTTPRequest, path: String) -> HTTPResponse {
        let headers = request.headers
        let reads = !Self.canChangeSomething(request) && request.method != .options
        let isPage: Bool
        if let mode = headers.firstValue(named: "sec-fetch-mode") {
            isPage = headers.string(of: mode) == "navigate"
        } else {
            isPage = headers.firstValueString(for: .accept)?.contains("text/html") ?? false
        }
        guard reads, isPage else {
            var response = Self.page(.unauthorized, "Sign in first.")
            response.headers.append(.wwwAuthenticate, string: "Session realm=\"\(origin)\"")
            return response
        }
        let query = request.string(of: request.query)
        let target = query.isEmpty ? path : path + "?" + query
        return Self.redirect(signInPath + "?" + FormEncoding.encode([("return_to", localReturn(target))]))
    }

    private func choices(returnTo: String?) -> HTTPResponse {
        let query = FormEncoding.encode([("return_to", localReturn(returnTo))])
        let items = providers.map { provider in
            "<li><a href=\"\(Self.escape("\(signInPath)/\(provider.configuration.name)?\(query)"))\">\(Self.escape(provider.configuration.displayName))</a></li>"
        }
        return Self.html(.ok, title: "Sign in", body: "<h1>Sign in with</h1><ul>\(items.joined())</ul>")
    }

    static func redirect(_ location: String, cookies: [String] = []) -> HTTPResponse {
        var response = HTTPResponse(status: .seeOther)
        response.headers.append(.location, string: location)
        response.headers.append(.cacheControl, "no-store")
        for cookie in cookies { response.headers.append(.setCookie, string: cookie) }
        return response
    }

    static func page(_ status: HTTPStatus, _ text: String, link: String? = nil, linkText: String = "Start again", cookies: [String] = []) -> HTTPResponse {
        let link = link.map { "<p><a href=\"\(escape($0))\">\(escape(linkText))</a></p>" } ?? ""
        return html(status, title: text, body: "<p>\(escape(text))</p>\(link)", cookies: cookies)
    }

    private static func html(_ status: HTTPStatus, title: String, body: String, cookies: [String] = []) -> HTTPResponse {
        let text = "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width\"><title>\(escape(title))</title>\(body)</html>\n"
        var buffer = ByteBuffer(capacity: text.utf8.count)
        buffer.append(contentsOf: Array(text.utf8))
        var response = HTTPResponse(status: status, body: .bytes(buffer))
        response.headers.append(.contentType, "text/html; charset=utf-8")
        response.headers.append(.cacheControl, "no-store")
        response.headers.append(name: "Content-Security-Policy", value: "default-src 'none'; frame-ancestors 'none'")
        for cookie in cookies { response.headers.append(.setCookie, string: cookie) }
        return response
    }

    private static func methodNotAllowed(_ allowed: String) -> HTTPResponse {
        var response = page(.methodNotAllowed, "This page can't be used that way.")
        response.headers.append(.allow, string: allowed)
        return response
    }

    /// Only for this person's browser. Caches know that `Authorization` makes a response
    /// personal, but not that a cookie does, so say it even when the handler says nothing.
    private static func privatelyCached(_ response: HTTPResponse) -> HTTPResponse {
        guard response.headers.contains(.cacheControl) else {
            var response = response
            response.headers.append(.cacheControl, "private")
            return response
        }
        return CredentialedResponse.privatelyCached(response)
    }

    static func escape(_ text: String) -> String {
        text.reduce(into: "") { output, character in
            switch character {
            case "&": output += "&amp;"
            case "<": output += "&lt;"
            case ">": output += "&gt;"
            case "\"": output += "&quot;"
            case "'": output += "&#39;"
            default: output.append(character)
            }
        }
    }
}
