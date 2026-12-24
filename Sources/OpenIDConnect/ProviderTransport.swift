public import Foundation
#if canImport(FoundationNetworking)
public import FoundationNetworking
#endif
import Synchronization

/// One request to an identity provider: a `GET`, or a form `POST` when ``form`` is set.
public struct ProviderRequest: Sendable, Hashable {
    public var url: String
    /// An `application/x-www-form-urlencoded` body.
    public var form: String?
    public var authorization: String?

    public init(url: String, form: String? = nil, authorization: String? = nil) {
        self.url = url
        self.form = form
        self.authorization = authorization
    }
}

public struct ProviderResponse: Sendable, Hashable {
    public var status: Int
    public var body: [UInt8]

    public init(status: Int, body: [UInt8]) {
        self.status = status
        self.body = body
    }
}

/// How requests reach an identity provider. An implementation must check the server's
/// certificate and must not follow redirects.
public protocol ProviderTransport: Sendable {
    func send(_ request: ProviderRequest) async throws -> ProviderResponse
}

/// Why a request to a provider got no usable answer.
public enum ProviderTransportError: Error, Sendable, Equatable {
    case badURL
    /// The body is longer than the transport's limit.
    case tooLarge
    case notHTTP
}

/// ``ProviderTransport`` over `URLSession` on both platforms, trusting the system's roots.
/// `HTTPClient` has no TLS on Linux. No cookies, cache, stored credentials or redirects.
///
/// Each request has a session of its own: there are a few per sign-in at most, and nothing is
/// shared between them.
public struct URLSessionProviderTransport: ProviderTransport {
    public let timeout: Duration
    public let maximumLength: Int

    public init(timeout: Duration = .seconds(10), maximumLength: Int = 1 << 20) {
        self.timeout = timeout
        self.maximumLength = maximumLength
    }

    public func send(_ request: ProviderRequest) async throws -> ProviderResponse {
        guard let url = URL(string: request.url) else { throw ProviderTransportError.badURL }
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = seconds
        configuration.timeoutIntervalForResource = seconds   // the whole answer, however slowly it arrives

        var urlRequest = URLRequest(url: url, timeoutInterval: seconds)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let authorization = request.authorization { urlRequest.setValue(authorization, forHTTPHeaderField: "Authorization") }
        if let form = request.form {
            urlRequest.httpMethod = "POST"
            urlRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = Data(form.utf8)
        }
        let receiver = Receiver(maximumLength: maximumLength)
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: urlRequest)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Collects one answer, stopping when it gets too long.
    private final class Receiver: NSObject, URLSessionDataDelegate, Sendable {
        private struct State {
            var body: [UInt8] = []
            var continuation: CheckedContinuation<ProviderResponse, any Error>?
        }

        private let maximumLength: Int
        private let state = Mutex(State())

        init(maximumLength: Int) { self.maximumLength = maximumLength }

        func start(_ continuation: CheckedContinuation<ProviderResponse, any Error>) {
            state.withLock { $0.continuation = continuation }
        }

        private func finish(_ result: Result<ProviderResponse, any Error>) {
            let continuation = state.withLock { state in
                defer { state.continuation = nil }
                return state.continuation
            }
            continuation?.resume(with: result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let fits = state.withLock { state in
                guard state.body.count + data.count <= maximumLength else { return false }
                state.body.append(contentsOf: data)
                return true
            }
            guard !fits else { return }
            finish(.failure(ProviderTransportError.tooLarge))
            dataTask.cancel()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            if let error { return finish(.failure(error)) }
            guard let response = task.response as? HTTPURLResponse else { return finish(.failure(ProviderTransportError.notHTTP)) }
            finish(.success(ProviderResponse(status: response.statusCode, body: state.withLock { $0.body })))
        }
    }
}
