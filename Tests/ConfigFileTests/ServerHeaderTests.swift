import Foundation
import HTTPCore
import Testing
@testable import ConfigFile

/// #0245: `serverHeader` puts `server: Photon` (by default) on every response the configured
/// chain makes; `false` turns it off, a string replaces it, and a response's own `server` wins.
@Suite struct ServerHeaderTests {
    typealias Directory = ConfigFileTests.Directory

    func settings(_ json: String, in directory: Directory) throws -> ServerSettings {
        var defaults = ServerSettings()
        defaults.baseDirectory = directory.path
        return try ConfigFile.parse(Data(json.utf8), source: "test.json", defaults: defaults).settings
    }

    func parse(_ json: String) throws -> ServerSettings {
        try ConfigFile.parse(Data(json.utf8), source: "test.json").settings
    }

    /// The response's `server` values for GET `path` on `handler`.
    func servers(_ handler: some HTTPHandler, _ path: String = "/index.html") async throws -> [String] {
        let storage = HTTPRequestStorage(bufferCapacity: 256, fieldCapacity: 2)
        let start = storage.buffer.writerIndex
        storage.buffer.append(contentsOf: Array(path.utf8))
        let request = HTTPRequest(method: .get, path: ByteView(offset: start, length: path.utf8.count),
                                  headers: storage.fieldsView)
        let response = try await handler.handle(request, context: RequestContext())
        return response.headers.values(for: .server).map { response.headers.string(of: $0) }
    }

    @Test func parsesTheKey() throws {
        #expect(ServerSettings().serverHeader == "Photon")
        #expect(try parse("{}").serverHeader == "Photon")
        #expect(try parse(#"{"serverHeader": true}"#).serverHeader == "Photon")
        #expect(try parse(#"{"serverHeader": false}"#).serverHeader == nil)
        #expect(try parse(#"{"serverHeader": null}"#).serverHeader == nil)
        #expect(try parse(#"{"serverHeader": "Photon/0.0.7 (lumen)"}"#).serverHeader == "Photon/0.0.7 (lumen)")
    }

    @Test func rejectsValuesThatCannotBeSent() {
        for json in [#""""#, #"" Photon""#, #""Photon ""#, #""a\r\nb""#, #""Phötön""#, "1", "[]"] {
            #expect(throws: ConfigFileError.self, "\(json)") { _ = try parse(#"{"serverHeader": \#(json)}"#) }
        }
    }

    @Test func validity() {
        #expect(ServerHeader.isValid("Photon"))
        #expect(ServerHeader.isValid("Photon/0.0.7 (Ubuntu)"))
        #expect(!ServerHeader.isValid(""))
        #expect(!ServerHeader.isValid("\tPhoton"))
        #expect(!ServerHeader.isValid("Pho\u{7F}ton"))
        #expect(!ServerHeader.isValid("Pho\0ton"))
    }

    @Test(.timeLimit(.minutes(1))) func everyChainResponseCarriesIt() async throws {
        let directory = try Directory()
        try directory.write("hi\n", to: "Public/index.html")
        let handler = try settings("{}", in: directory).makeHandler()
        #expect(try await servers(handler) == ["Photon"])
        // Error pages are made inside the chain, so they carry it too.
        #expect(try await servers(handler, "/missing.html") == ["Photon"])
    }

    @Test(.timeLimit(.minutes(1))) func offAndCustom() async throws {
        let directory = try Directory()
        try directory.write("hi\n", to: "Public/index.html")
        let off = try settings(#"{"serverHeader": false}"#, in: directory).makeHandler()
        #expect(try await servers(off) == [])
        let custom = try settings(#"{"serverHeader": "Photon/0.0.7"}"#, in: directory).makeHandler()
        #expect(try await servers(custom) == ["Photon/0.0.7"])
    }

    /// Sets its own `server`, as a handler or a proxied upstream would.
    struct OwnServer: HTTPMiddleware {
        func handle<Next: HTTPHandler>(_ request: HTTPRequest, context: RequestContext,
                                       next: Next) async throws -> HTTPResponse {
            var response = try await next.handle(request, context: context)
            response.headers.append(.server, "upstream/1.0")
            return response
        }
    }

    @Test(.timeLimit(.minutes(1))) func aResponsesOwnValueWins() async throws {
        let directory = try Directory()
        try directory.write("hi\n", to: "Public/index.html")
        let handler = try settings("{}", in: directory).makeHandler(front: OwnServer())
        #expect(try await servers(handler) == ["upstream/1.0"])
    }
}
