import HTTP1Wire
import HTTPWire
import Testing

// The parser, decoder and state machine are covered by HTTP1Tests, which see them through HTTP1.
@Suite struct HTTP1WireTests {
    /// The portable modules are enough to parse a request and decide what to do with it.
    @Test func parsesAndDecidesWithoutHTTPCore() {
        var buffer = ByteBuffer("GET /a?b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        var parser = HTTP1Parser()
        #expect(parser.parseHead(&buffer) == .complete)
        #expect(buffer.withSpan(of: parser.head.path) { ASCII.equals($0, "/a") })
        var connection = HTTP1Connection()
        let summary = HTTP1Connection.RequestSummary(method: parser.head.method, connectionClose: true)
        #expect(connection.handle(.head(summary)) == .callHandler)
        #expect(connection.handle(.response(.delimited))
            == .writeResponse(HTTP1ResponseContext(requestMethod: .get, persistence: .close)))
        #expect(connection.handle(.responseWritten) == .close(.normal))
    }
}
