public import HTTPCore
import HTTPClient

/// Limits for parsing an upstream response head.
public struct UpstreamResponseParserLimits: Sendable, Hashable {
    public var maxHeadBytes: Int
    public var maxFields: Int
    public init(maxHeadBytes: Int = 64 * 1024, maxFields: Int = 128) {
        self.maxHeadBytes = maxHeadBytes
        self.maxFields = maxFields
    }
}

/// How the response body is delimited (RFC 9112 §6.3).
public enum UpstreamBodyFraming: Sendable, Hashable {
    case none
    case length(Int)
    case chunked
    case close
}

/// A parsed upstream response head.
public struct UpstreamResponseHead: Sendable {
    public var status: HTTPStatus
    public var headers: HTTPFields
    public var framing: UpstreamBodyFraming
    /// The upstream asked to close (`Connection: close`) or spoke HTTP/1.0 without keep-alive.
    public var closeAfter: Bool
}

/// Parses an HTTP/1.1 response head from accumulated bytes. Split-invariant: it only
/// looks for a complete head (terminated by CRLF CRLF), so any split of input yields the
/// same result. Interim 1xx responses are skipped by the caller calling again.
///
/// The parsing is HTTPClient's ``HTTPResponseHeadParser`` (#0179), shared with the public
/// client; this type keeps the proxy's names and error type.
public struct UpstreamResponseParser: Sendable {
    public var limits: UpstreamResponseParserLimits

    public init(limits: UpstreamResponseParserLimits = UpstreamResponseParserLimits()) {
        self.limits = limits
    }

    /// Returns the head and the number of bytes it occupied, or nil when more bytes are
    /// needed. Throws `UpstreamError.malformedResponse` on invalid input or exceeded limits.
    ///
    /// Works on the bytes in place: the only allocation is the returned fields' storage.
    public func parseHead(_ bytes: [UInt8], requestMethod: HTTPMethod? = nil) throws(UpstreamError) -> (UpstreamResponseHead, Int)? {
        let parser = HTTPResponseHeadParser(maxHeadBytes: limits.maxHeadBytes, maxFields: limits.maxFields)
        let parsed: (HTTPResponseHead, Int)?
        do throws(HTTPClientError) {
            parsed = try parser.parseHead(bytes, requestMethod: requestMethod)
        } catch {
            if case .malformedResponse(let reason) = error { throw .malformedResponse(reason) }
            throw .malformedResponse("\(error)")
        }
        guard let (head, used) = parsed else { return nil }
        let framing: UpstreamBodyFraming = switch head.framing {
        case .none: .none
        case .length(let n): .length(n)
        case .chunked: .chunked
        case .close: .close
        }
        return (UpstreamResponseHead(status: head.status, headers: head.headers, framing: framing,
                                     closeAfter: head.closeAfter), used)
    }

    /// Index just past the first CRLF CRLF, or nil.
    static func findHeadEnd(_ bytes: [UInt8]) -> Int? {
        HTTPResponseHeadParser.findHeadEnd(bytes)
    }

    static func isTokenByte(_ b: UInt8) -> Bool {
        HTTPResponseHeadParser.isTokenByte(b)
    }
}

extension Substring {
    var trimmedOfSpaceAndTab: String {
        var s = self[...]
        while let f = s.first, f == " " || f == "\t" { s = s.dropFirst() }
        while let l = s.last, l == " " || l == "\t" { s = s.dropLast() }
        return String(s)
    }
}
