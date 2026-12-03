#if canImport(COpenSSL) && !canImport(Security)
import COpenSSL
import Foundation
import HTTPCore
import NetworkTransport
#if canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// ``ACMETransport`` for a private CA on Linux (#0165): HTTP/1.1 over TLS with OpenSSL, trusting
/// only `anchors` (DER), checked in process. FoundationNetworking's `URLSession` (libcurl) never
/// hands server trust to its delegate and has no per-session CA setting, so
/// ``URLSessionACMETransport`` uses this when it is given anchors (Pebble in tests, a private
/// ACME CA); with none it stays on `URLSession` and the system roots (Let's Encrypt).
///
/// One connection per request (`Connection: close`): ACME sends a handful of requests per
/// certificate. TLS runs over memory BIOs on a ``BSDSocketTransport`` (the epoll loop), so no
/// thread blocks on the socket. Host names are resolved with `getaddrinfo`, which blocks its
/// thread for the lookup; private CAs are usually on the local network or loopback.
struct OpenSSLAnchoredACMETransport: Sendable {
    let anchors: [[UInt8]]
    let timeout: Duration
    /// Largest response accepted (ACME responses are a few KiB; a chain is well under this).
    static let maxResponse = 4 << 20

    func send(_ request: ACMEHTTPRequest) async throws -> ACMEHTTPResponse {
        guard let url = URL(string: request.url), let scheme = url.scheme, let host = url.host, !host.isEmpty else {
            throw ACMEError.transport("bad URL \(request.url)")
        }
        guard scheme == "https" else {
            throw ACMEError.transport("\(request.url): only https is used with custom trust anchors")
        }
        let port = UInt16(url.port ?? 443)
        var target = url.path.isEmpty ? "/" : url.path
        if let query = url.query { target += "?" + query }
        let timeout = self.timeout
        let transport = self
        let path = target
        return try await withThrowingTaskGroup(of: ACMEHTTPResponse?.self) { group in
            group.addTask {
                try await transport.exchange(request, host: host, port: port, target: path)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let response = first else {
                throw ACMEError.transport("\(request.url): no response within \(timeout)")
            }
            return response
        }
    }

    func exchange(_ request: ACMEHTTPRequest, host: String, port: UInt16, target: String) async throws -> ACMEHTTPResponse {
        let session = try TLSClientSession(anchors: anchors, host: host)
        let address = try Self.resolve(host)
        let connection = try await BSDSocketTransport.connect(host: address, port: port)
        do {
            try await session.handshake(over: connection)
            try await session.write(Self.serialize(request, host: host, port: port, target: target), over: connection)
            let response = try await session.readResponse(over: connection, isHead: request.method == .head)
            await connection.close(.normal)
            return response
        } catch {
            await connection.close(.protocolError)
            if let error = error as? ACMEError { throw error }
            if error is CancellationError { throw error }
            throw ACMEError.transport("\(host):\(port): \(error)")
        }
    }

    static func serialize(_ request: ACMEHTTPRequest, host: String, port: UInt16, target: String) -> [UInt8] {
        let authority = (host.contains(":") ? "[\(host)]" : host) + (port == 443 ? "" : ":\(port)")
        var head = "\(request.method.rawValue) \(target) HTTP/1.1\r\nHost: \(authority)\r\nConnection: close\r\n"
        for (name, value) in request.headers where !["host", "connection", "content-length"].contains(name.lowercased()) {
            head += "\(name): \(value)\r\n"
        }
        if request.method == .post || !request.body.isEmpty { head += "Content-Length: \(request.body.count)\r\n" }
        head += "\r\n"
        return Array(head.utf8) + request.body
    }

    /// A numeric address as is; a name through `getaddrinfo` (IPv4 first, then IPv6).
    static func resolve(_ host: String) throws -> String {
        var probe4 = in_addr(), probe6 = in6_addr()
        if inet_pton(AF_INET, host, &probe4) == 1 || inet_pton(AF_INET6, host, &probe6) == 1 { return host }
        var hints = addrinfo()
        hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &list)
        guard status == 0, let list else {
            throw ACMEError.transport("cannot resolve \(host): \(String(cString: gai_strerror(status)))")
        }
        defer { freeaddrinfo(list) }
        var candidates: [(family: Int32, text: String)] = []
        var entry: UnsafeMutablePointer<addrinfo>? = list
        while let current = entry {
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let family = current.pointee.ai_family
            if family == AF_INET, let address = current.pointee.ai_addr {
                address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                    var raw = pointer.pointee.sin_addr
                    _ = inet_ntop(AF_INET, &raw, &buffer, socklen_t(buffer.count))
                }
                candidates.append((family, String(cString: buffer)))
            } else if family == AF_INET6, let address = current.pointee.ai_addr {
                address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                    var raw = pointer.pointee.sin6_addr
                    _ = inet_ntop(AF_INET6, &raw, &buffer, socklen_t(buffer.count))
                }
                candidates.append((family, String(cString: buffer)))
            }
            entry = current.pointee.ai_next
        }
        guard let best = candidates.first(where: { $0.family == AF_INET }) ?? candidates.first else {
            throw ACMEError.transport("cannot resolve \(host): no addresses")
        }
        return best.text
    }
}

/// One client TLS session over memory BIOs: OpenSSL never touches the socket; ``flush(to:)``
/// sends what it wrote and ``fill(from:)`` feeds it what arrived. Owned by one task.
final class TLSClientSession {
    let context: OpaquePointer
    let ssl: OpaquePointer
    let input: OpaquePointer    // network → OpenSSL
    let output: OpaquePointer   // OpenSSL → network

    init(anchors: [[UInt8]], host: String) throws {
        ERR_clear_error()
        guard let context = SSL_CTX_new(TLS_client_method()) else { throw Self.error("SSL_CTX_new") }
        guard let ssl = SSL_new(context) else {
            SSL_CTX_free(context)
            throw Self.error("SSL_new")
        }
        guard let input = BIO_new(BIO_s_mem()), let output = BIO_new(BIO_s_mem()) else {
            SSL_free(ssl)
            SSL_CTX_free(context)
            throw Self.error("BIO_new")
        }
        SSL_set_bio(ssl, input, output)   // the SSL owns both BIOs from here
        self.context = context
        self.ssl = ssl
        self.input = input
        self.output = output
        // Trust exactly the anchors: an empty store plus each root (no default paths).
        let store = SSL_CTX_get_cert_store(context)
        for der in anchors {
            let certificate: OpaquePointer? = der.withUnsafeBufferPointer { buffer in
                var cursor: UnsafePointer<UInt8>? = buffer.baseAddress
                return d2i_X509(nil, &cursor, buffer.count)
            }
            guard let certificate else { throw Self.error("a trust anchor is not a DER certificate") }
            defer { X509_free(certificate) }
            guard X509_STORE_add_cert(store, certificate) == 1 else { throw Self.error("X509_STORE_add_cert") }
        }
        SSL_set_verify(ssl, SSL_VERIFY_PEER, nil)
        guard photon_ssl_set_min_version(ssl, photon_tls12()) == 1 else { throw Self.error("TLS 1.2 minimum") }
        var probe4 = in_addr(), probe6 = in6_addr()
        if inet_pton(AF_INET, host, &probe4) == 1 || inet_pton(AF_INET6, host, &probe6) == 1 {
            guard X509_VERIFY_PARAM_set1_ip_asc(SSL_get0_param(ssl), host) == 1 else { throw Self.error("IP check") }
        } else {
            guard SSL_set1_host(ssl, host) == 1 else { throw Self.error("host name check") }
            // SNI: SSL_set_tlsext_host_name is a macro over SSL_ctrl.
            let sni = host.withCString { name in
                SSL_ctrl(ssl, SSL_CTRL_SET_TLSEXT_HOSTNAME, Int(TLSEXT_NAMETYPE_host_name), UnsafeMutableRawPointer(mutating: name))
            }
            guard sni == 1 else { throw Self.error("SNI") }
        }
        let alpn: [UInt8] = [8] + Array("http/1.1".utf8)
        _ = SSL_set_alpn_protos(ssl, alpn, UInt32(alpn.count))
        SSL_set_connect_state(ssl)
    }

    deinit {
        SSL_free(ssl)   // frees the BIOs
        SSL_CTX_free(context)
    }

    func handshake(over connection: BSDSocketTransport) async throws {
        while true {
            ERR_clear_error()
            let result = SSL_do_handshake(ssl)
            try await flush(to: connection)
            if result == 1 { return }
            switch SSL_get_error(ssl, result) {
            case SSL_ERROR_WANT_READ:
                guard try await fill(from: connection) else { throw ACMEError.transport("the server closed the connection during the TLS handshake") }
            case SSL_ERROR_WANT_WRITE:
                continue
            default:
                let verify = SSL_get_verify_result(ssl)
                if verify != X509_V_OK {
                    throw ACMEError.transport("TLS: the server certificate is not trusted: \(String(cString: X509_verify_cert_error_string(verify)))")
                }
                throw Self.error("TLS handshake")
            }
        }
    }

    func write(_ bytes: [UInt8], over connection: BSDSocketTransport) async throws {
        var offset = 0
        while offset < bytes.count {
            ERR_clear_error()
            let written = bytes.withUnsafeBufferPointer { buffer in
                SSL_write(ssl, buffer.baseAddress! + offset, Int32(min(buffer.count - offset, 1 << 14)))
            }
            guard written > 0 else { throw Self.error("SSL_write") }
            offset += Int(written)
            try await flush(to: connection)
        }
    }

    /// Reads until the response is complete by its framing (or the server closes).
    func readResponse(over connection: BSDSocketTransport, isHead: Bool) async throws -> ACMEHTTPResponse {
        var received: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 1 << 14)
        var parser = HTTP1ResponseReader(isHead: isHead)
        while true {
            if let response = try parser.response(received, atEnd: false) { return response }
            guard received.count <= OpenSSLAnchoredACMETransport.maxResponse else {
                throw ACMEError.transport("response larger than \(OpenSSLAnchoredACMETransport.maxResponse) bytes")
            }
            ERR_clear_error()
            let count = chunk.withUnsafeMutableBufferPointer { SSL_read(ssl, $0.baseAddress, Int32($0.count)) }
            if count > 0 {
                received += chunk.prefix(Int(count))
                continue
            }
            switch SSL_get_error(ssl, count) {
            case SSL_ERROR_WANT_READ:
                try await flush(to: connection)
                if try await fill(from: connection) { continue }
                fallthrough   // TCP end of stream without close_notify
            case SSL_ERROR_ZERO_RETURN:
                guard let response = try parser.response(received, atEnd: true) else {
                    throw ACMEError.transport("the server closed the connection before the response was complete")
                }
                return response
            case SSL_ERROR_WANT_WRITE:
                try await flush(to: connection)
            default:
                throw Self.error("SSL_read")
            }
        }
    }

    /// Sends everything OpenSSL has written.
    func flush(to connection: BSDSocketTransport) async throws {
        while BIO_ctrl_pending(output) > 0 {
            var bytes = [UInt8](repeating: 0, count: Int(BIO_ctrl_pending(output)))
            let count = bytes.withUnsafeMutableBufferPointer { BIO_read(output, $0.baseAddress, Int32($0.count)) }
            guard count > 0 else { return }
            try await connection.send(ByteBuffer(bytes: bytes.prefix(Int(count))), endOfStream: false)
        }
    }

    /// Feeds OpenSSL what arrived; false at end of stream.
    func fill(from connection: BSDSocketTransport) async throws -> Bool {
        var buffer = ByteBuffer(capacity: 1 << 14)
        let count = try await connection.receive(into: &buffer, maxLength: 1 << 14)
        guard count > 0 else { return false }
        let written = buffer.withUnsafeReadableBytes { raw in
            BIO_write(input, raw.baseAddress, Int32(raw.count))
        }
        guard written == Int32(count) else { throw Self.error("BIO_write") }
        return true
    }

    static func error(_ what: String) -> ACMEError {
        .transport("TLS: \(OpenSSLACMECrypto.lastError("\(what) failed"))")
    }
}

/// Splits an HTTP/1.1 response: status line, headers, then a body framed by
/// `Transfer-Encoding: chunked`, `Content-Length` or the end of the connection. Interim (1xx)
/// responses are skipped.
struct HTTP1ResponseReader {
    let isHead: Bool

    /// The response once `bytes` holds all of it; `nil` while more is needed.
    func response(_ bytes: [UInt8], atEnd: Bool) throws -> ACMEHTTPResponse? {
        var start = 0
        while true {
            guard let headEnd = Self.find([13, 10, 13, 10], in: bytes, from: start) else {
                if atEnd { throw ACMEError.transport("truncated HTTP response head") }
                return nil
            }
            let lines = String(decoding: bytes[start..<headEnd], as: UTF8.self).components(separatedBy: "\r\n")
            let statusParts = lines[0].split(separator: " ", maxSplits: 2)
            guard statusParts.count >= 2, statusParts[0].hasPrefix("HTTP/1."), let status = Int(statusParts[1]) else {
                throw ACMEError.transport("bad HTTP status line \(lines[0].prefix(80))")
            }
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = headers[name].map { "\($0), \(value)" } ?? value
            }
            let bodyStart = headEnd + 4
            if (100..<200).contains(status) {
                start = bodyStart
                continue
            }
            if isHead || status == 204 || status == 304 {
                return ACMEHTTPResponse(status: status, headers: headers)
            }
            if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
                guard let body = try Self.dechunk(bytes, from: bodyStart) else {
                    if atEnd { throw ACMEError.transport("truncated chunked body") }
                    return nil
                }
                return ACMEHTTPResponse(status: status, headers: headers, body: body)
            }
            if let lengthText = headers["content-length"] {
                guard let length = Int(lengthText), length >= 0 else { throw ACMEError.transport("bad Content-Length") }
                guard bytes.count - bodyStart >= length else {
                    if atEnd { throw ACMEError.transport("truncated body") }
                    return nil
                }
                return ACMEHTTPResponse(status: status, headers: headers, body: Array(bytes[bodyStart..<(bodyStart + length)]))
            }
            guard atEnd else { return nil }
            return ACMEHTTPResponse(status: status, headers: headers, body: Array(bytes[bodyStart...]))
        }
    }

    /// The decoded body, or `nil` until the last chunk and the trailers have arrived.
    static func dechunk(_ bytes: [UInt8], from start: Int) throws -> [UInt8]? {
        var body: [UInt8] = []
        var index = start
        while true {
            guard let lineEnd = find([13, 10], in: bytes, from: index) else { return nil }
            let sizeText = String(decoding: bytes[index..<lineEnd], as: UTF8.self).split(separator: ";").first ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else {
                throw ACMEError.transport("bad chunk size")
            }
            index = lineEnd + 2
            if size == 0 {
                // Trailers end with an empty line.
                var cursor = index
                while true {
                    guard let end = find([13, 10], in: bytes, from: cursor) else { return nil }
                    if end == cursor { return body }
                    cursor = end + 2
                }
            }
            guard bytes.count >= index + size + 2 else { return nil }
            body += bytes[index..<(index + size)]
            index += size + 2
        }
    }

    static func find(_ needle: [UInt8], in bytes: [UInt8], from start: Int) -> Int? {
        guard bytes.count >= needle.count, start <= bytes.count - needle.count else { return nil }
        for index in start...(bytes.count - needle.count) where bytes[index] == needle[0] {
            if Array(bytes[index..<(index + needle.count)]) == needle { return index }
        }
        return nil
    }
}
#endif
