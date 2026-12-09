import HTTP1
import HTTPCore
import NetworkTransport

/// HTTP/1.1 client over TCP, TLS and Unix-domain sockets (#0179): ``HTTPClient``,
/// ``HTTPClientConnection`` and the response head parser shared with the reverse proxy.
public enum HTTPClientModule {
    /// The module name.
    public static let name = "HTTPClient"

    /// Direct dependencies; referencing them checks the target graph at compile time.
    public static let dependencies: [String] = [HTTPCoreModule.name, HTTP1Module.name, NetworkTransportModule.name]
}
