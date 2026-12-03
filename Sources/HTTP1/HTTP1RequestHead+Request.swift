public import HTTPCore
public import HTTP1Wire

extension HTTP1RequestHead {
    /// The request a handler sees, borrowing `storage` (whose buffer this head was parsed
    /// from and whose field index holds its fields, see ``HTTP1Parser/parseHead(into:)``).
    @inlinable
    public func request(in storage: HTTPRequestStorage) -> HTTPRequest {
        HTTPRequest(method: method, scheme: scheme, authority: authority, path: path,
                    query: query, headers: storage.fieldsView,
                    version: version == .http1_1 ? .http1_1 : .http1_0)
    }
}
