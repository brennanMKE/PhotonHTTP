public import HTTPCore

/// Adds `server: <value>` (RFC 9110 §10.2.4) to every response that has no `server` field
/// (#0245). A handler's own value wins, and so does an upstream's through the reverse proxy.
///
/// The value is rendered once, at init. Per response: a scan of the response's field index
/// for `server` and a copy of the bytes into its arena. Nothing is shared between connections.
///
/// ```swift
/// MiddlewareBuilder.build {
///     ServerHeader("Photon")
///     StaticFiles(root: root)
/// }
/// ```
public struct ServerHeader: HTTPMiddleware {
    /// The default value: the name only. A version lets a scanner match known bugs, so it
    /// is opt-in (`"serverHeader": "Photon/0.0.7"`).
    public static let defaultValue = "Photon"

    let bytes: [UInt8]

    /// Sends `value`, which must satisfy ``isValid(_:)``.
    public init(_ value: String) {
        precondition(Self.isValid(value), "not a valid server field value: \(value)")
        bytes = Array(value.utf8)
    }

    /// The value sent.
    public var value: String { String(decoding: bytes, as: UTF8.self) }

    /// True when `value` can be sent as the field value: not empty, visible ASCII with spaces
    /// or tabs only inside (RFC 9110 §5.5 and the `product` grammar of §10.2.4 use ASCII).
    public static func isValid(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard let first = utf8.first, let last = utf8.last else { return false }
        func visible(_ byte: UInt8) -> Bool { byte > 0x20 && byte < 0x7F }
        guard visible(first), visible(last) else { return false }
        return utf8.allSatisfy { visible($0) || $0 == 0x20 || $0 == 0x09 }
    }

    public func handle<Next: HTTPHandler>(
        _ request: HTTPRequest, context: RequestContext, next: Next
    ) async throws -> HTTPResponse {
        var response = try await next.handle(request, context: context)
        if !response.headers.contains(.server) {
            bytes.withUnsafeBufferPointer { response.headers.append(.server, value: $0.span) }
        }
        return response
    }
}
