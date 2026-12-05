import Foundation
import HTTPWire
import MCUServer
import Testing

private let page: StaticString = "<h1>Hello, World!</h1>"
private let hello = """
    HTTP/1.1 200 OK\r\ncontent-type: text/html; charset=utf-8\r\ncontent-length: 22\r\n\
    connection: keep-alive\r\n\r\n<h1>Hello, World!</h1>
    """

private func site(_ request: MCURequest) -> MCUResponse {
    request.isPath("/") ? .html(page) : MCUResponse(status: .notFound)
}

private func makeServer(_ fake: FakeNetwork, _ configuration: MCUServerConfiguration = MCUServerConfiguration(),
                        handler: @escaping (MCURequest) -> MCUResponse = site) -> MCUServer<FakeNetworkAdapter> {
    MCUServer(network: FakeNetworkAdapter(fake: fake), configuration: configuration, handler: handler)
}

private func serve(_ server: inout MCUServer<FakeNetworkAdapter>, polls: Int = 6) {
    for _ in 0..<polls { server.poll(timeoutMilliseconds: 0) }
}

@Suite struct MCUServerResponseTests {
    /// The whole answer to `request` on a fresh connection.
    private func answer(_ request: String, handler: @escaping (MCURequest) -> MCUResponse = site) -> FakeNetwork.Peer {
        let fake = FakeNetwork()
        var server = makeServer(fake, handler: handler)
        let id = fake.connect(request)
        serve(&server)
        return fake.peers[id]!
    }

    @Test func servesAPage() {
        let peer = answer("GET / HTTP/1.1\r\nHost: a\r\n\r\n")
        #expect(peer.text == hello)
        #expect(!peer.sawEnd)
    }

    @Test func headHasTheLengthButNoContent() {
        let text = answer("HEAD / HTTP/1.1\r\nHost: a\r\n\r\n").text
        #expect(text.contains("content-length: 22\r\n"))
        #expect(text.hasSuffix("\r\n\r\n"))
    }

    @Test func unknownPathIs404() {
        #expect(answer("GET /nope HTTP/1.1\r\nHost: a\r\n\r\n").text
            == "HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: keep-alive\r\n\r\n")
    }

    @Test func handlerSeesMethodPathQueryAndHeaders() {
        let text = answer("DELETE /led?on=1 HTTP/1.1\r\nHost: a\r\nX-Test: yes\r\n\r\n") { request in
            var body = ByteBuffer()
            request.method.append(to: &body)
            request.withPath { body.append(contentsOf: $0) }
            request.withQuery { body.append(contentsOf: $0) }
            for i in 0..<request.count { request.withValue(at: i) { body.append(contentsOf: $0) } }
            return MCUResponse(body: .bytes(body))
        }.text
        #expect(text.hasSuffix("\r\n\r\nDELETE/ledon=1ayes"))
    }

    @Test func closesWhenTheClientAsks() {
        let peer = answer("GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
        #expect(peer.text.contains("connection: close\r\n"))
        #expect(peer.sawEnd)
    }

    @Test func closesWhenTheHandlerAsks() {
        let peer = answer("GET / HTTP/1.1\r\nHost: a\r\n\r\n") { _ in
            var response = MCUResponse.html(page)
            response.headers.append(.connection, "close")
            return response
        }
        #expect(peer.text.components(separatedBy: "connection: ").count == 2)
        #expect(peer.sawEnd)
    }

    private static let long = String(repeating: "x", count: 4_000)
    private static let manyFields = String(repeating: "X: y\r\n", count: 40)
    static let badRequests: [(String, Int)] = [
        ("GET / HTTP/1.1\r\n\r\n", 400),
        ("GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n", 400),
        ("GET / HTTP/1.1\r\nHost: a\r\nExpect: magic\r\n\r\n", 417),
        ("GET / HTTP/1.1\r\nHost: a\r\nX: \(long)\r\n\r\n", 431),
        ("GET /\(long) HTTP/1.1\r\nHost: a\r\n\r\n", 414),
        ("GET / HTTP/1.1\r\nHost: a\r\n\(manyFields)\r\n", 431),
    ]

    @Test(arguments: badRequests)
    func rejectsBadRequests(request: String, status: Int) {
        let peer = answer(request)
        #expect(peer.text.hasPrefix("HTTP/1.1 \(status) "))
        #expect(peer.text.contains("connection: close\r\n"))
        #expect(peer.sawEnd)
    }

    /// A body is not read, so whatever follows the head must never be parsed as a request.
    @Test func aRequestBodyIsNotParsedAsARequest() {
        let smuggled = "GET /nope HTTP/1.1\r\nHost: a\r\n\r\n"
        let peer = answer("POST / HTTP/1.1\r\nHost: a\r\nContent-Length: \(smuggled.utf8.count)\r\n\r\n" + smuggled)
        #expect(peer.text.components(separatedBy: "HTTP/1.1 ").count == 2)
        #expect(peer.text.contains("connection: close\r\n"))
        #expect(peer.sawEnd)
    }

    @Test func aHeaderThatWouldSplitTheResponseIs500() {
        let text = answer("GET / HTTP/1.1\r\nHost: a\r\n\r\n") { _ in
            var response = MCUResponse.html(page)
            response.headers.append(name: "x-bad", value: "a\r\nset-cookie: b")
            return response
        }.text
        #expect(text.hasPrefix("HTTP/1.1 500 "))
        #expect(!text.contains("set-cookie"))
    }

    @Test func noContentHasNoLength() {
        let text = answer("GET / HTTP/1.1\r\nHost: a\r\n\r\n") { _ in
            MCUResponse(status: .noContent, body: .literal(page))
        }.text
        #expect(text == "HTTP/1.1 204 No Content\r\nconnection: keep-alive\r\n\r\n")
    }
}

@Suite struct MCUServerConnectionTests {
    @Test func oneByteAtATime() {
        let fake = FakeNetwork()
        fake.maxReceive = 1
        var server = makeServer(fake)
        let request = "GET / HTTP/1.1\r\nHost: a\r\n\r\n"
        let id = fake.connect(request)
        serve(&server, polls: request.utf8.count + 1)
        #expect(fake.peers[id]!.text == hello)
    }

    @Test func pipelinedRequestsAreAnsweredInOrderWithoutWaiting() {
        let fake = FakeNetwork()
        var configuration = MCUServerConfiguration()
        configuration.maxHeadBytes = 64   // the input holds only part of the pipeline
        var server = makeServer(fake, configuration)
        let request = "GET / HTTP/1.1\r\nHost: a\r\n\r\n"
        let id = fake.connect(String(repeating: request, count: 9))
        serve(&server, polls: 30)
        #expect(fake.peers[id]!.text == String(repeating: hello, count: 9))
        // With a request already buffered the server must not sleep on the socket.
        let two = fake.connect(request + request)
        serve(&server, polls: 2)
        fake.waits = []
        server.poll(timeoutMilliseconds: 1_000)
        #expect(fake.waits.first?.timeout == 0)
        #expect(fake.peers[two]!.text == hello + hello)
    }

    @Test func aSlowReaderGetsEverythingAndBlocksNobody() {
        let fake = FakeNetwork()
        var server = makeServer(fake)
        let request = "GET / HTTP/1.1\r\nHost: a\r\n\r\n"
        let slow = fake.connect(request)
        fake.peers[slow]!.window = 0
        let fast = fake.connect(request)
        serve(&server)
        #expect(fake.peers[fast]!.text == hello)
        #expect(fake.peers[slow]!.text == "")
        for _ in 0..<hello.utf8.count {
            fake.peers[slow]!.window = 1
            server.poll(timeoutMilliseconds: 0)
        }
        #expect(fake.peers[slow]!.text == hello)
    }

    @Test func timeouts() {
        let fake = FakeNetwork()
        var server = makeServer(fake)
        let idle = fake.connect()
        let partial = fake.connect("GET / HT")
        let stalled = fake.connect("GET / HTTP/1.1\r\nHost: a\r\n\r\n")
        fake.peers[stalled]!.window = 5
        serve(&server)
        fake.now += 4_000
        fake.write("TP/1.1\r\n", to: partial)   // more bytes do not extend the head deadline
        serve(&server)
        #expect(server.connectionCount == 3)
        fake.now += 1_000
        serve(&server)
        #expect(fake.peers[idle]!.isClosed)
        #expect(fake.peers[partial]!.isClosed)
        #expect(!fake.peers[stalled]!.isClosed)
        fake.now += 5_000
        serve(&server)
        #expect(fake.peers[stalled]!.isClosed)
        #expect(server.connectionCount == 0)
    }

    @Test func lingersUntilTheClientCloses() {
        let fake = FakeNetwork()
        var server = makeServer(fake)
        let polite = fake.connect("GET / HTTP/1.0\r\n\r\n")
        let rude = fake.connect("GET / HTTP/1.0\r\n\r\n")
        serve(&server)
        #expect(fake.peers[polite]!.sawEnd && !fake.peers[polite]!.isClosed)
        fake.peers[polite]!.finished = true
        serve(&server)
        #expect(fake.peers[polite]!.isClosed && !fake.peers[rude]!.isClosed)
        fake.now += 1_000
        serve(&server)
        #expect(fake.peers[rude]!.isClosed)
    }

    @Test func anIdleConnectionMakesRoomOnlyWhenAnotherIsWaiting() {
        let fake = FakeNetwork()
        var configuration = MCUServerConfiguration()
        configuration.maxConnections = 2
        var server = makeServer(fake, configuration)
        let request = "GET / HTTP/1.1\r\nHost: a\r\n\r\n"
        let first = fake.connect(request)
        serve(&server)
        fake.now += 10
        let second = fake.connect(request)
        serve(&server)
        // Full, but nobody is waiting.
        #expect(!fake.peers[first]!.isClosed && !fake.peers[second]!.isClosed)
        fake.now += 10
        let third = fake.connect(request)
        serve(&server)
        #expect(fake.peers[first]!.isClosed && !fake.peers[second]!.isClosed)
        #expect(fake.peers[third]!.text == hello)
    }

    @Test func aFullServerBacksOffAndRecovers() {
        let fake = FakeNetwork()
        var configuration = MCUServerConfiguration()
        configuration.maxConnections = 1
        var server = makeServer(fake, configuration)
        let busy = fake.connect("GET / HT")
        serve(&server)
        let waiting = fake.connect("GET / HTTP/1.1\r\nHost: a\r\n\r\n")
        server.poll(timeoutMilliseconds: 1_000)
        fake.waits = []
        server.poll(timeoutMilliseconds: 1_000)
        // Not woken again at once by the same waiting client.
        #expect(fake.waits.first?.accepting == false)
        #expect(fake.waits.first?.timeout == 100)
        #expect(!fake.peers[busy]!.isClosed)
        fake.write("TP/1.1\r\nHost: a\r\n\r\n", to: busy)
        serve(&server)
        #expect(fake.peers[busy]!.text == hello)
        #expect(fake.peers[waiting]!.text == hello)
    }

    @Test func aHandlerMayKeepARequest() {
        let fake = FakeNetwork()
        var kept: [MCURequest] = []
        var server = makeServer(fake) { request in
            kept.append(request)
            return MCUResponse(status: .noContent)
        }
        _ = fake.connect("GET /one HTTP/1.1\r\nHost: a\r\n\r\nGET /two HTTP/1.1\r\nHost: b\r\n\r\n")
        serve(&server)
        #expect(kept.count == 2)
        #expect(kept[0].isPath("/one") && kept[1].isPath("/two"))
        #expect(kept[0].withValue(at: 0) { ASCII.equals($0, "a") })
    }
}
