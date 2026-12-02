@testable import ACME
import Foundation
import HTTP1
import HTTPCore
import HTTPTestSupport
import NetworkTransport
import Synchronization
import Testing

/// The terminal handler of the test chains: `418`, so a request that got past the ACME
/// components is easy to tell apart.
struct Teapot: HTTPHandler {
    func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
        HTTPResponse(status: HTTPStatus(code: 418))
    }
}

/// A response as read off the wire.
struct WireResponse {
    var status: Int
    var headers: [(String, String)]
    var body: String

    func header(_ name: String) -> String? {
        headers.first { $0.0.lowercased() == name.lowercased() }?.1
    }

    init(_ text: String) {
        let parts = text.split(separator: "\r\n\r\n", maxSplits: 1, omittingEmptySubsequences: false)
        let head = parts.first.map(String.init) ?? ""
        body = parts.count > 1 ? String(parts[1]) : ""
        var lines = head.split(separator: "\r\n").map(String.init)
        let statusLine = lines.isEmpty ? "" : lines.removeFirst()
        status = Int(statusLine.split(separator: " ").dropFirst().first ?? "") ?? 0
        headers = lines.compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces))
        }
    }
}

/// Runs one raw HTTP/1.1 exchange through `handler` over an in-memory transport.
func exchange(_ handler: some HTTPHandler, _ raw: String, secure: Bool = false) async -> WireResponse {
    var info = InMemoryTransport.Configuration().info
    info.isSecure = secure
    let transport = InMemoryTransport.scripted(ByteBuffer(bytes: raw.utf8), configuration: .init(info: info))
    await HTTP1().run(transport, handler: handler, context: ConnectionContext(info: transport.info))
    let sent = transport.sentBytes
    return WireResponse(sent.withSpan(of: sent.readableView) { span in
        var bytes: [UInt8] = []
        for i in span.indices { bytes.append(span[i]) }
        return String(decoding: bytes, as: UTF8.self)
    })
}

func get(_ path: String, host: String? = "example.com", method: String = "GET", version: String = "1.1") -> String {
    var raw = "\(method) \(path) HTTP/\(version)\r\n"
    if let host { raw += "Host: \(host)\r\n" }
    return raw + "Connection: close\r\n\r\n"
}

@Suite struct HTTP01ChallengePathTests {
    func offset(_ path: String) -> Int? {
        Array(path.utf8).withUnsafeBufferPointer { HTTP01ChallengePath.tokenOffset(in: $0.span) }
    }

    @Test func matchesTheDirectoryAndBelow() {
        #expect(offset("/.well-known/acme-challenge/abc") == 28)
        #expect(offset("/.well-known/acme-challenge/") == 28)
        #expect(offset("/.well-known/acme-challenge") == 27)
        #expect(offset("/.well-known/acme-challengeX") == nil)
        #expect(offset("/.well-known/ACME-challenge/abc") == nil)
        #expect(offset("/.well-known/security.txt") == nil)
        #expect(offset("/") == nil)
        #expect(offset("/index.html") == nil)
        #expect(offset("") == nil)
    }

    @Test func tokensAreBase64URL() {
        func valid(_ token: String) -> Bool {
            Array(token.utf8).withUnsafeBufferPointer { HTTP01ChallengePath.isValidToken($0.span) }
        }
        #expect(valid("LoqXcYV8q5ONbJQxbmR7SCTNo3tiAXDfowyjxAjEuX0"))
        #expect(valid("a-b_C9"))
        #expect(!valid(""))
        #expect(!valid("a/b"))
        #expect(!valid("a%2Fb"))
        #expect(!valid("a.b"))
        #expect(!valid("a=b"))
    }
}

@Suite struct ACMEChallengeMiddlewareTests {
    static let token = "LoqXcYV8q5ONbJQxbmR7SCTNo3tiAXDfowyjxAjEuX0"
    static let keyAuthorization = "LoqXcYV8q5ONbJQxbmR7SCTNo3tiAXDfowyjxAjEuX0.9jg46WB3rR_AHD-EBXdN7cBkH1WOu0tA3M9fm21mqTI"

    let store = HTTP01ChallengeStore()

    init() throws {
        try store.add(token: Self.token, keyAuthorization: Self.keyAuthorization)
    }

    var chain: some HTTPHandler { ACMEChallengeMiddleware(store: store).chain }

    @Test(.timeLimit(.minutes(1))) func servesTheExactKeyAuthorization() async {
        let response = await exchange(chain, get("/.well-known/acme-challenge/\(Self.token)"))
        #expect(response.status == 200)
        #expect(response.body == Self.keyAuthorization)
        #expect(response.header("Content-Length") == "\(Self.keyAuthorization.utf8.count)")
        #expect(response.header("Content-Type") == "text/plain")
        // Any host: the token is not tied to a site.
        let other = await exchange(chain, get("/.well-known/acme-challenge/\(Self.token)", host: "other.test:80"))
        #expect(other.body == Self.keyAuthorization)
    }

    @Test(.timeLimit(.minutes(1))) func headHasTheLengthAndNoBody() async {
        let response = await exchange(chain, get("/.well-known/acme-challenge/\(Self.token)", method: "HEAD"))
        #expect(response.status == 200)
        #expect(response.header("Content-Length") == "\(Self.keyAuthorization.utf8.count)")
        #expect(response.body.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "/.well-known/acme-challenge/unknownToken",
        "/.well-known/acme-challenge/",
        "/.well-known/acme-challenge",
        "/.well-known/acme-challenge/\(token)/x",
        "/.well-known/acme-challenge/\(token)x",
        "/.well-known/acme-challenge/%2e%2e",
        "/.well-known/acme-challenge/../../etc/passwd",
    ])
    func anythingElseUnderThePrefixIs404(path: String) async {
        let response = await exchange(chain, get(path))
        #expect(response.status == 404, "\(path)")
        #expect(response.body.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func otherMethodsAre404() async {
        let response = await exchange(chain, get("/.well-known/acme-challenge/\(Self.token)", method: "DELETE"))
        #expect(response.status == 404)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["/", "/index.html", "/.well-known/acme-challengeX", "/.well-known/other"])
    func otherPathsPassThrough(path: String) async {
        #expect(await exchange(chain, get(path)).status == 418)
    }

    @Test(.timeLimit(.minutes(1))) func queryIsIgnored() async {
        let response = await exchange(chain, get("/.well-known/acme-challenge/\(Self.token)?x=1"))
        #expect(response.body == Self.keyAuthorization)
    }

    /// The middleware is the ``ACMEChallengeResponder`` the client calls, sharing the store.
    @Test(.timeLimit(.minutes(1))) func presentAndCleanUpThroughTheResponder() async throws {
        let store = HTTP01ChallengeStore()
        let middleware = ACMEChallengeMiddleware(store: store)
        let responder: any ACMEChallengeResponder = middleware
        #expect(responder.challengeType == .http01)
        try await responder.present(token: "tok-1", keyAuthorization: "tok-1.thumb")
        #expect(store.tokens == ["tok-1"])
        #expect(await exchange(middleware.chain, get("/.well-known/acme-challenge/tok-1")).body == "tok-1.thumb")
        // Presenting again replaces the value.
        try await responder.present(token: "tok-1", keyAuthorization: "tok-1.other")
        #expect(store.keyAuthorization(for: "tok-1") == "tok-1.other")
        await responder.cleanUp(token: "tok-1")
        #expect(store.tokens.isEmpty)
        #expect(await exchange(middleware.chain, get("/.well-known/acme-challenge/tok-1")).status == 404)
        // A token no path could carry is refused.
        await #expect(throws: ACMEError.self) { try await responder.present(token: "a/b", keyAuthorization: "x") }
        await responder.cleanUp(token: "never-presented")
    }
}

extension ACMEChallengeMiddleware {
    var chain: some HTTPHandler { MiddlewareBuilder.build { self; Teapot() } }
}

@Suite struct HTTPSRedirectTests {
    let defaultPort = MiddlewareBuilder.build { HTTPSRedirect(); Teapot() }
    let customPort = MiddlewareBuilder.build { HTTPSRedirect(port: 8443); Teapot() }

    @Test(.timeLimit(.minutes(1))) func redirectsToTheSameHostOn443() async {
        let response = await exchange(defaultPort, get("/a/b%20c?x=1&y=%2F", host: "Example.com:80"))
        #expect(response.status == 308)
        #expect(response.header("Location") == "https://Example.com/a/b%20c?x=1&y=%2F")
        #expect(response.header("Content-Length") == "0")
    }

    @Test(.timeLimit(.minutes(1))) func customTLSPortIsKept() async {
        let response = await exchange(customPort, get("/path?q", host: "example.com"))
        #expect(response.status == 308)
        #expect(response.header("Location") == "https://example.com:8443/path?q")
    }

    @Test(.timeLimit(.minutes(1))) func hostForms() async {
        #expect(await exchange(defaultPort, get("/", host: "[::1]:8080")).header("Location") == "https://[::1]/")
        #expect(await exchange(customPort, get("/", host: "127.0.0.1")).header("Location") == "https://127.0.0.1:8443/")
        #expect(await exchange(defaultPort, get("/x", host: "xn--bcher-kva.example")).header("Location") == "https://xn--bcher-kva.example/x")
        // Absolute-form target: the authority wins over Host.
        let absolute = await exchange(defaultPort, get("http://a.example:80/p?q=1", host: "b.example"))
        #expect(absolute.header("Location") == "https://a.example/p?q=1")
        // POST is redirected too; 308 keeps the method.
        #expect(await exchange(defaultPort, get("/form", method: "POST")).status == 308)
    }

    @Test(.timeLimit(.minutes(1))) func missingHostIs400() async {
        // HTTP/1.1 without Host is rejected by the parser; HTTP/1.0 reaches the redirect.
        let response = await exchange(defaultPort, get("/", host: nil, version: "1.0"))
        #expect(response.status == 400)
        #expect(response.header("Location") == nil)
        #expect(await exchange(defaultPort, get("/", host: nil)).status == 400)
    }

    @Test(.timeLimit(.minutes(1)), arguments: ["user@evil.example", "a/b", "", ":443", "[::1", "[]", "example.com:44x", "exa mple.com"])
    func unusableHostIs400(host: String) async {
        let response = await exchange(defaultPort, get("/", host: host, version: "1.0"))
        #expect(response.status == 400, "\(host)")
        #expect(response.header("Location") == nil)
    }

    @Test(.timeLimit(.minutes(1))) func asteriskTargetIs400() async {
        #expect(await exchange(defaultPort, get("*", method: "OPTIONS")).status == 400)
    }

    @Test(.timeLimit(.minutes(1))) func secureConnectionsPassThrough() async {
        #expect(await exchange(defaultPort, get("/a"), secure: true).status == 418)
    }

    @Test(.timeLimit(.minutes(1))) func challengePathsAreNotRedirected() async {
        // Alone: the challenge path goes on (to an external client's webroot, say).
        #expect(await exchange(defaultPort, get("/.well-known/acme-challenge/abc")).status == 418)
        #expect(await exchange(defaultPort, get("/.well-known/acme-challenge")).status == 418)
        #expect(await exchange(defaultPort, get("/.well-known/other")).status == 308)
    }

    /// The order #0152 registers: challenges first, then the redirect, then the sites.
    @Test(.timeLimit(.minutes(1))) func challengeMiddlewareThenRedirect() async throws {
        let store = HTTP01ChallengeStore()
        try store.add(token: "tok", keyAuthorization: "tok.thumb")
        let chain = MiddlewareBuilder.build {
            ACMEChallengeMiddleware(store: store)
            HTTPSRedirect(port: 8443)
            Teapot()
        }
        let known = await exchange(chain, get("/.well-known/acme-challenge/tok"))
        #expect(known.status == 200 && known.body == "tok.thumb")
        #expect(await exchange(chain, get("/.well-known/acme-challenge/nope")).status == 404)
        let other = await exchange(chain, get("/page?a=b"))
        #expect(other.status == 308 && other.header("Location") == "https://example.com:8443/page?a=b")
        #expect(await exchange(chain, get("/page"), secure: true).status == 418)
    }

    @Test func locationHelper() {
        let storage = HTTPRequestStorage(bufferCapacity: 128, fieldCapacity: 2)
        func add(_ text: String) -> ByteView {
            let start = storage.buffer.writerIndex
            storage.buffer.append(contentsOf: Array(text.utf8))
            return ByteView(offset: start, length: text.utf8.count)
        }
        let path = add("/p")
        let query = add("q=1")
        let authority = add("h2.example:443")
        let request = HTTPRequest(method: .get, authority: authority, path: path, query: query, headers: storage.fieldsView)
        #expect(HTTPSRedirect().location(for: request) == "https://h2.example/p?q=1")
        let noHost = HTTPRequest(method: .get, path: path, headers: storage.fieldsView)
        #expect(HTTPSRedirect().location(for: noHost) == nil)
    }
}

final class FetchLog: Sendable {
    let lines = Mutex<[String]>([])
}

/// #0150 end to end: ``ACMEClient`` orders a certificate from ``FakeACMEServer``, which
/// validates HTTP-01 the way a CA does, with a real `GET /.well-known/acme-challenge/<token>`
/// (`Host:` the identifier) to an HTTP/1.1 server on 127.0.0.1 (port 0) whose chain is the
/// challenge middleware, the HTTPS redirect and a site. Pebble (#0148) is not installed.
@Suite struct HTTP01EndToEndTests {
    /// One `GET` over a loopback TCP connection; the body when the status is 200.
    static func fetch(port: UInt16, host: String, path: String, log: FetchLog) async -> String? {
        do {
            let connection = try await TCPTransport.connect(host: "127.0.0.1", port: port)
            try await connection.send(ByteBuffer(bytes: get(path, host: host).utf8), endOfStream: false)
            var received = ByteBuffer()
            while try await connection.receive(into: &received, maxLength: 4096) > 0 {}
            await connection.close(.normal)
            let response = WireResponse(received.withSpan(of: received.readableView) { span in
                var bytes: [UInt8] = []
                for i in span.indices { bytes.append(span[i]) }
                return String(decoding: bytes, as: UTF8.self)
            })
            log.lines.withLock { $0.append("\(response.status) \(host) \(path)") }
            return response.status == 200 ? response.body : nil
        } catch {
            log.lines.withLock { $0.append("error \(error)") }
            return nil
        }
    }

    @Test(.timeLimit(.minutes(1))) func clientIssuesThroughTheMiddleware() async throws {
        let challenges = HTTP01ChallengeStore()
        let handler = MiddlewareBuilder.build {
            ACMEChallengeMiddleware(store: challenges)
            HTTPSRedirect()
            Teapot()
        }
        let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        let log = FetchLog()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withThrowingDiscardingTaskGroup { connections in
                    for try await connection in listener.connections {
                        connections.addTask {
                            await HTTP1().run(connection, handler: handler, context: ConnectionContext(info: connection.info))
                        }
                    }
                }
            }
            defer { group.cancelAll() }

            let server = try FakeACMEServer(fetch: { identifier, token in
                await Self.fetch(port: port, host: identifier.value, path: "/.well-known/acme-challenge/\(token)", log: log)
            })
            let client = ACMEClient(directory: ACMEDirectoryURL("\(FakeACMEServer.base)/directory"), accountKey: .init(),
                                    transport: server, options: ACMEClientTests.fast)
            _ = try await client.register(termsOfServiceAgreed: true)
            let chain = try await client.issue(names: ["a.example", "b.example"], certificateKey: .init(),
                                               responder: ACMEChallengeMiddleware(store: challenges))
            #expect(chain.certificates == server.chain)
            // Both tokens were fetched over the socket, answered 200, and cleaned up after.
            let fetched = log.lines.withLock { $0 }
            #expect(fetched.count == 2, "\(fetched)")
            #expect(fetched.allSatisfy { $0.hasPrefix("200 ") }, "\(fetched)")
            #expect(Set(fetched.map { $0.split(separator: " ")[1] }) == ["a.example", "b.example"])
            #expect(challenges.tokens.isEmpty)

            // After cleanup the same token is 404, and the rest of port 80 redirects.
            let token = try #require(server.state.withLock { $0.authorizations.values.first?.token })
            #expect(await Self.fetch(port: port, host: "a.example", path: "/.well-known/acme-challenge/\(token)", log: log) == nil)
            #expect(log.lines.withLock { $0.last }?.hasPrefix("404 ") == true)
            await listener.close()
        }
    }

    /// A served value that is not the key authorization fails the order, as at a real CA.
    @Test(.timeLimit(.minutes(1))) func wrongValueFailsValidation() async throws {
        let challenges = HTTP01ChallengeStore()
        let handler = MiddlewareBuilder.build { ACMEChallengeMiddleware(store: challenges); Teapot() }
        let listener = try TCPListener(configuration: .init(host: "127.0.0.1", port: 0))
        let port = try await listener.start()
        let log = FetchLog()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withThrowingDiscardingTaskGroup { connections in
                    for try await connection in listener.connections {
                        connections.addTask {
                            await HTTP1().run(connection, handler: handler, context: ConnectionContext(info: connection.info))
                        }
                    }
                }
            }
            defer { group.cancelAll() }
            let server = try FakeACMEServer(fetch: { identifier, token in
                await Self.fetch(port: port, host: identifier.value, path: "/.well-known/acme-challenge/\(token)", log: log)
            })
            let client = ACMEClient(directory: ACMEDirectoryURL("\(FakeACMEServer.base)/directory"), accountKey: .init(),
                                    transport: server, options: ACMEClientTests.fast)
            _ = try await client.register(termsOfServiceAgreed: true)
            await #expect(throws: ACMEError.self) {
                _ = try await client.issue(names: ["a.example"], certificateKey: .init(), responder: Corrupting(store: challenges))
            }
            #expect(challenges.tokens.isEmpty)
            await listener.close()
        }
    }

    /// Presents a wrong key authorization into a real store.
    struct Corrupting: ACMEChallengeResponder {
        let store: HTTP01ChallengeStore
        var challengeType: ACMEChallengeType { .http01 }
        func present(token: String, keyAuthorization: String) async throws {
            try await store.present(token: token, keyAuthorization: keyAuthorization + "x")
        }
        func cleanUp(token: String) async { await store.cleanUp(token: token) }
    }
}
