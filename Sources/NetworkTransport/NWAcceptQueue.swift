#if canImport(Network) // Network.framework transports: Apple platforms only (Linux uses BSDSocket*, #0154)
public import HTTPCore
import Dispatch
import Network

/// The accept side of a Network.framework listener (``TCPListener``, ``QUICListener``), confined
/// to the listener's serial `DispatchQueue` (#0208).
///
/// Network.framework already delivers every new connection on that queue, so the queue is the
/// one owner of the accept state: the admission check, the connections still in their
/// handshake, the ready queue and the waiting consumer. Nothing takes a lock: a connection's
/// own queue reports its handshake result by an `async` onto the listener queue, and the
/// acceptor's `next()` does the same. No state here is touched by any other thread.
///
/// It can also end the current consumer's iteration without closing the listener
/// (``detach()``, the ``DetachableListener`` hand-over of a graceful restart, #0144), so a
/// server needs no ``AcceptRelay`` task between it and its accept loop.
final class NWAcceptQueue<Element: AnyObject & Sendable>: @unchecked Sendable {
    // @unchecked: every `var` below is touched only on `queue`.
    enum Phase {
        case setup
        case ready
        case failed(TransportError)
        case closed
    }

    /// A waiting `next()`. Touched only on the queue.
    final class Consumer: @unchecked Sendable {   // touched only on the queue
        var continuation: UnsafeContinuation<Element?, any Error>?
        var cancelled = false
        init() {}
    }

    let queue: DispatchQueue
    let limit: Int

    private var phase: Phase = .setup
    private var started = false
    private(set) var port: UInt16 = 0
    private var readyWaiters: [UnsafeContinuation<UInt16, any Error>] = []
    /// Accepted connections still in the handshake, keyed by identity (holding them keeps
    /// them alive).
    private var preparing: [ObjectIdentifier: Element] = [:]
    /// Ready connections not yet taken; `ready[readyHead...]` is the queue.
    private var ready: [Element] = []
    private var readyHead = 0
    private var consumer: Consumer?
    private(set) var rejected = 0
    private(set) var closeCalled = false
    private var didCancel = false
    private var cancelWaiters: [UnsafeContinuation<Void, Never>] = []
    /// Bumped by ``detach()``: an iterator made before it ends.
    private var epoch: UInt64 = 0

    init(queue: DispatchQueue, limit: Int) {
        self.queue = queue
        self.limit = limit
    }

    @inline(__always)
    private func assertOnQueue() {
        #if DEBUG
        dispatchPrecondition(condition: .onQueue(queue))
        #endif
    }

    var pendingCount: Int { preparing.count + ready.count - readyHead }

    /// Reads accept state from off the queue (statistics and tests; not per connection).
    func read<T>(_ body: (NWAcceptQueue) -> T) -> T {
        queue.sync { body(self) }
    }

    // MARK: Start

    /// Starts the listener once (`start` runs on the queue) and waits until it is ready.
    func start(_ start: @escaping @Sendable () -> Void, onCancel: @escaping @Sendable () -> Void) async throws -> UInt16 {
        let cancelled = CancelFlag()
        return try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<UInt16, any Error>) in
                queue.async { [self] in
                    if !started {
                        started = true
                        start()
                    }
                    switch phase {
                    case .ready: continuation.resume(returning: port)
                    case .failed(let error): continuation.resume(throwing: error)
                    case .closed: continuation.resume(throwing: TransportError.closed)
                    case .setup:
                        if cancelled.isSet { return continuation.resume(throwing: CancellationError()) }
                        readyWaiters.append(continuation)
                    }
                }
            }
        } onCancel: {
            queue.async { cancelled.isSet = true }
            onCancel()
        }
    }

    /// Set on the queue by a cancellation handler.
    final class CancelFlag: @unchecked Sendable {
        var isSet = false
    }

    // MARK: Accept (on the queue)

    /// Whether a new connection fits: the listener is ready and not closing, and the pending
    /// queue has room. Counts a rejection otherwise.
    func admit() -> Bool {
        assertOnQueue()
        guard case .ready = phase, !closeCalled, pendingCount < limit else {
            rejected += 1
            return false
        }
        return true
    }

    func prepare(_ element: Element) {
        assertOnQueue()
        preparing[ObjectIdentifier(element)] = element
    }

    /// The connection with `id` left its handshake; nil if it is no longer held (closed).
    func removePreparing(_ id: ObjectIdentifier) -> Element? {
        assertOnQueue()
        return preparing.removeValue(forKey: id)
    }

    func preparingElement(_ id: ObjectIdentifier) -> Element? {
        assertOnQueue()
        return preparing[id]
    }

    /// Hands a usable connection to the waiting consumer, or queues it.
    func deliver(_ element: Element) {
        assertOnQueue()
        guard !closeCalled else { return }
        if let consumer, let continuation = consumer.continuation {
            self.consumer = nil
            consumer.continuation = nil
            continuation.resume(returning: element)
        } else {
            ready.append(element)
        }
    }

    private func popReady() -> Element? {
        guard readyHead < ready.count else { return nil }
        let element = ready[readyHead]
        readyHead += 1
        if readyHead == ready.count {
            ready.removeAll(keepingCapacity: true)
            readyHead = 0
        } else if readyHead >= 32 && readyHead * 2 >= ready.count {
            ready.removeFirst(readyHead)
            readyHead = 0
        }
        return element
    }

    // MARK: Consume

    /// The current epoch, for a new iterator (once per accept loop).
    var currentEpoch: UInt64 { queue.sync { epoch } }

    /// Takes the next ready connection, or waits for one. `nil` once the listener closed or
    /// the iterator's epoch ended (``detach()``).
    func next(epoch iteratorEpoch: UInt64) async throws -> Element? {
        let consumer = Consumer()
        return try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { (continuation: UnsafeContinuation<Element?, any Error>) in
                queue.async { [self] in
                    if iteratorEpoch != epoch { return continuation.resume(returning: nil) }
                    if let element = popReady() { return continuation.resume(returning: element) }
                    if closeCalled { return continuation.resume(returning: nil) }
                    switch phase {
                    case .failed(let error): return continuation.resume(throwing: error)
                    case .closed: return continuation.resume(returning: nil)
                    case .setup, .ready: break
                    }
                    if consumer.cancelled { return continuation.resume(throwing: CancellationError()) }
                    precondition(self.consumer == nil, "listener connections: concurrent next() calls")
                    consumer.continuation = continuation
                    self.consumer = consumer
                }
            }
        } onCancel: {
            queue.async { [self] in
                consumer.cancelled = true
                guard self.consumer === consumer, let continuation = consumer.continuation else { return }
                self.consumer = nil
                consumer.continuation = nil
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    /// Ends the current consumer's iteration with `nil` without closing the listener; the
    /// next iterator continues with the connections that follow (#0144).
    func detach() {
        queue.async { [self] in
            epoch &+= 1
            takeConsumer()?.resume(returning: nil)
        }
    }

    private func takeConsumer() -> UnsafeContinuation<Element?, any Error>? {
        guard let consumer else { return nil }
        self.consumer = nil
        defer { consumer.continuation = nil }
        return consumer.continuation
    }

    // MARK: Close

    /// Marks the listener closed: returns the connections not yet taken and whether this was
    /// the first close, and ends the waiting consumer.
    func markClosed() async -> ([Element], Bool) {
        await withUnsafeContinuation { (continuation: UnsafeContinuation<([Element], Bool), Never>) in
            queue.async { [self] in
                let first = !closeCalled
                closeCalled = true
                var pending = Array(preparing.values)
                pending += ready[readyHead...]
                preparing = [:]
                ready = []
                readyHead = 0
                takeConsumer()?.resume(returning: nil)
                continuation.resume(returning: (pending, first))
            }
        }
    }

    /// Waits until the listener reports `.cancelled`; `cancel` runs if it has not yet.
    func waitUntilCancelled(_ cancel: @escaping @Sendable () -> Void) async {
        await withUnsafeContinuation { (continuation: UnsafeContinuation<Void, Never>) in
            queue.async { [self] in
                if didCancel { return continuation.resume() }
                cancelWaiters.append(continuation)
                cancel()
            }
        }
    }

    // MARK: Listener state (on the queue)

    func handle(_ newState: NWListener.State, listener: NWListener?) {
        assertOnQueue()
        switch newState {
        case .ready:
            port = listener?.port?.rawValue ?? 0
            if case .setup = phase { phase = .ready }
            let waiters = readyWaiters
            readyWaiters = []
            for waiter in waiters { waiter.resume(returning: port) }
        case .waiting(let error), .failed(let error):
            // A listener that cannot bind (address in use, not permitted) waits or fails;
            // either way it is not serving, so report the failure and stop.
            let mapped = TransportError(error)
            phase = .failed(mapped)
            let waiters = readyWaiters
            readyWaiters = []
            for waiter in waiters { waiter.resume(throwing: mapped) }
            takeConsumer()?.resume(throwing: mapped)
            listener?.cancel()
        case .cancelled:
            if case .failed = phase {} else { phase = .closed }
            didCancel = true
            let waiters = readyWaiters
            readyWaiters = []
            for waiter in waiters { waiter.resume(throwing: TransportError.closed) }
            takeConsumer()?.resume(returning: nil)
            let cancelled = cancelWaiters
            cancelWaiters = []
            for waiter in cancelled { waiter.resume() }
        case .setup:
            break
        @unknown default:
            break
        }
    }
}

/// Carries a connection's identity into its own settle callback, which is created before the
/// connection exists. Written on the listener queue before the connection starts and read on
/// that queue after the settle hop (#0208): no lock.
final class NWSettleBox: @unchecked Sendable {
    var id: ObjectIdentifier?
    init() {}
}
#endif
