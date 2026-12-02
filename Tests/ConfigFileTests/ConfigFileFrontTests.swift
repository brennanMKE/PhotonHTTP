import Foundation
import HTTPCore
import Testing
@testable import ConfigFile

/// #0150: `makeHandler(environment:front:)` runs `front` before auth, the reverse proxy,
/// error pages and `VirtualHosts`/`StaticFiles`, so the ACME challenge responder can answer for
/// every site whatever they are configured to do. (ConfigFile does not depend on `ACME`; the
/// stand-in below answers the challenge prefix the way `ACMEChallengeMiddleware` does.)
@Suite struct ConfigFileFrontTests {
    typealias Directory = ConfigFileTests.Directory

    /// Answers `/.well-known/acme-challenge/...` with `299`, passes everything else on.
    struct ChallengeStandIn: HTTPMiddleware {
        func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext,
                                       next: Next) async throws -> HTTPResponse {
            if request.string(of: request.path).hasPrefix("/.well-known/acme-challenge/") {
                return HTTPResponse(status: HTTPStatus(code: 299))
            }
            return try await next.handle(request, context: context)
        }
    }

    @Test(.timeLimit(.minutes(1))) func frontRunsBeforeAuthProxyAndHosts() async throws {
        let directory = try Directory()
        try directory.write("a\n", to: "sites/a/.well-known/acme-challenge/tok")
        let hash = ConfigFileAuthTests.hash
        var defaults = ServerSettings()
        defaults.baseDirectory = directory.path
        let file = try ConfigFile.parse(Data("""
            {"auth": [{"paths": ["/"], "basic": {"users": ["alice:\(hash)"]}}],
             "proxy": [{"path": "/.well-known", "upstream": "http://127.0.0.1:1", "retries": 0}],
             "hosts": [{"names": ["a.test"], "root": "sites/a"}]}
            """.utf8), source: "test.json", defaults: defaults)
        func status(_ handler: some HTTPHandler, _ host: String, _ path: String) async throws -> Int {
            try await ConfigFileHostsTests.status(handler, host, path)
        }

        let plain = try file.settings.makeHandler()
        #expect(try await status(plain, "a.test", "/.well-known/acme-challenge/tok") == 401)

        let fronted = try file.settings.makeHandler(front: ChallengeStandIn())
        // Before auth (401), the proxy mount (502), the site's files (200) and unknown hosts (421).
        #expect(try await status(fronted, "a.test", "/.well-known/acme-challenge/tok") == 299)
        #expect(try await status(fronted, "unknown.test", "/.well-known/acme-challenge/tok") == 299)
        // Everything else still goes through the chain.
        #expect(try await status(fronted, "a.test", "/index.html") == 401)
    }
}
