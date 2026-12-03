/// A byte stream whose connection setup (a TLS handshake) runs in the connection's own task
/// rather than in the listener, so one slow client cannot hold up accepting others (#0159).
///
/// The server calls ``handshake()`` once, before it reads ``ByteStreamTransport/info`` to pick a
/// protocol: `info.negotiatedALPN` and `info.tlsVersion` are valid only after it returns. A
/// failed handshake (including its own timeout) throws, and the server closes the connection.
public protocol HandshakingTransport: ByteStreamTransport {
    func handshake() async throws
}
