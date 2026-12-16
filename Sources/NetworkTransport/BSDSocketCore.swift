#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif
import HTTPCore
import Synchronization

/// A non-blocking socket's descriptor, its kqueue waits and its close, shared by
/// ``BSDSocketTransport`` and ``BSDSocketListener`` (#0113).
///
/// ## Descriptor lifetime
///
/// A task making a system call first ``acquire()``s the descriptor and ``release()``s it
/// afterwards. ``requestClose(abortive:)`` stops new acquisitions at once, but the descriptor
/// is closed only when no call is using it, so a concurrent `read` can never hit a descriptor
/// number that was closed and reused by another connection.
///
/// ## Waits
///
/// ``wait(_:)`` parks the calling task until the descriptor is readable or writable (one-shot
/// kqueue event), the wait is cancelled, or the socket is closed. At most one wait per
/// direction. The caller always retries its system call after `.ready`, so a spurious wake-up
/// is harmless.
final class SocketCore: KQueueTarget, @unchecked Sendable {
    enum WaitOutcome: Sendable {
        case ready
        case cancelled
        case closed
    }

    enum Direction {
        case read
        case write

        var filter: Int16 { self == .read ? EventFilter.read : EventFilter.write }
    }

    struct State {
        var fd: Int32
        /// System calls (or kqueue arms) using `fd` right now.
        var users = 0
        /// No new system calls; `fd` is closed when `users` reaches 0.
        var closing = false
        var closed = false
        var abortive = false
        var readWaiter: UnsafeContinuation<WaitOutcome, Never>?
        var writeWaiter: UnsafeContinuation<WaitOutcome, Never>?
        /// A wait was armed in this direction at some point; close then removes any left over.
        var everArmedRead = false
        var everArmedWrite = false
        /// A readiness edge arrived while nothing waited in that direction (Linux `EPOLLET`;
        /// on Apple platforms only after a cancelled wait). The next wait returns `.ready` at
        /// once and its caller retries.
        var pendingRead = false
        var pendingWrite = false

        // Transport state (unused by the listener).
        /// `close(_:)` was called, or a cancelled receive/send closed the connection.
        var closedLocally = false
        var closeCalled = false
        var receiving = false
        var sending = false
        /// The peer finished sending; sticky.
        var inputEnded = false
        /// A receive error; sticky.
        var inputError: TransportError?
        var outputShutdown = false
    }

    let state: Mutex<State>
    let loop: BSDEventLoop
    /// Whether cancelling a wait closes the socket (connections: the read or write position is
    /// undefined afterwards) or only ends the wait (the listener).
    let closesOnCancel: Bool

    /// Linux: registered with `EPOLLEXCLUSIVE`, so a readiness change wakes one of the event
    /// loops that wait on this socket rather than all of them (a listening socket shared by
    /// every loop's acceptor, #0209). Reads only; ignored on Apple platforms.
    private let exclusiveWakeUp: Bool

    init(fd: Int32, loop: BSDEventLoop, closesOnCancel: Bool, exclusiveWakeUp: Bool = false) {
        state = Mutex(State(fd: fd))
        self.loop = loop
        self.closesOnCancel = closesOnCancel
        self.exclusiveWakeUp = exclusiveWakeUp
    }

    override var wakesExclusively: Bool { exclusiveWakeUp }

    // MARK: Descriptor

    /// The descriptor for one system call, or `nil` once closing.
    func acquire() -> Int32? {
        state.withLock { state in
            guard !state.closing else { return nil }
            state.users += 1
            return state.fd
        }
    }

    func release() {
        let finish = state.withLock { state -> (Int32, Bool, Bool, Bool)? in
            state.users -= 1
            return Self.takeFinish(&state)
        }
        if let finish { finishClose(finish) }
    }

    /// Stops new system calls, fails pending waits with `.closed`, and closes the descriptor
    /// once no call is using it. Idempotent.
    func requestClose(abortive: Bool) {
        let taken = state.withLock { state -> (UnsafeContinuation<WaitOutcome, Never>?, UnsafeContinuation<WaitOutcome, Never>?, (Int32, Bool, Bool, Bool)?)? in
            guard !state.closing else { return nil }
            state.closing = true
            state.abortive = abortive
            defer { state.readWaiter = nil; state.writeWaiter = nil }
            return (state.readWaiter, state.writeWaiter, Self.takeFinish(&state))
        }
        guard let taken else { return }
        taken.0?.resume(returning: .closed)
        taken.1?.resume(returning: .closed)
        if let finish = taken.2 { finishClose(finish) }
    }

    private static func takeFinish(_ state: inout State) -> (Int32, Bool, Bool, Bool)? {
        guard state.closing, !state.closed, state.users == 0 else { return nil }
        state.closed = true
        return (state.fd, state.abortive, state.everArmedRead, state.everArmedWrite)
    }

    private func finishClose(_ finish: (fd: Int32, abortive: Bool, read: Bool, write: Bool)) {
        // Remove waits that have not fired, so their retains are released before the
        // descriptor number can be reused.
        if finish.read { loop.disarm(fd: finish.fd, filter: EventFilter.read, target: self) }
        if finish.write { loop.disarm(fd: finish.fd, filter: EventFilter.write, target: self) }
        loop.unregister(fd: finish.fd, target: self)
        if finish.abortive {
            // SO_LINGER 0: discard unsent bytes and send RST.
            var linger = Libc.linger(seconds: 0)
            setsockopt(finish.fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout.size(ofValue: linger)))
        }
        Libc.close(finish.fd)
    }

    // MARK: Waits

    /// With `arming` false the wait arms nothing: it parks until someone else arms this core
    /// (``armRead()``, a listener passing its accept turn on, #0206) and the event fires.
    ///
    /// `ended`, checked under the lock before parking, ends the wait with `.closed` when true: a
    /// detached acceptor (#0209) sets its flag and then calls ``endReadWait()``, so it either
    /// sees the flag here or finds the parked wait there.
    func wait(_ direction: Direction, arming: Bool = true, ended: (@Sendable () -> Bool)? = nil) async -> WaitOutcome {
        await withTaskCancellationHandler {
            await withUnsafeContinuation { (continuation: UnsafeContinuation<WaitOutcome, Never>) in
                enum Arm { case arm(Int32), ready, stop, parked }
                let arm: Arm = state.withLock { state in
                    if Task.isCancelled || state.closing || ended?() == true { return .stop }
                    switch direction {
                    case .read:
                        precondition(state.readWaiter == nil, "SocketCore: concurrent read waits")
                        if state.pendingRead { state.pendingRead = false; return .ready }
                        state.readWaiter = continuation
                        guard arming else { return .parked }
                        state.everArmedRead = true
                    case .write:
                        precondition(state.writeWaiter == nil, "SocketCore: concurrent write waits")
                        if state.pendingWrite { state.pendingWrite = false; return .ready }
                        state.writeWaiter = continuation
                        guard arming else { return .parked }
                        state.everArmedWrite = true
                    }
                    state.users += 1
                    return .arm(state.fd)
                }
                let armFD: Int32
                switch arm {
                case .stop:
                    continuation.resume(returning: Task.isCancelled ? .cancelled : .closed)
                    return
                case .ready:
                    continuation.resume(returning: .ready)
                    return
                case .parked:
                    return
                case .arm(let fd):
                    armFD = fd
                }
                if loop.arm(fd: armFD, filter: direction.filter, target: self) != 0 {
                    // Could not wait: wake at once; the retried system call reports the error.
                    take(direction)?.resume(returning: .ready)
                }
                release()
            }
        } onCancel: {
            cancelWait(direction)
        }
    }

    /// Arms a one-shot read wait from any thread, for a task that waits (or will wait) with
    /// `arming: false` (#0206: the kqueue listener hands its accept turn to the next loop's
    /// acceptor this way). Does nothing once closing. Arm it only when no read wait is armed.
    func armRead() {
        let fd = state.withLock { state -> Int32? in
            guard !state.closing else { return nil }
            state.users += 1
            state.everArmedRead = true
            return state.fd
        }
        guard let fd else { return }
        if loop.arm(fd: fd, filter: EventFilter.read, target: self) != 0 {
            // Could not arm: wake the waiter at once; its accept reports the error.
            eventFired(filter: EventFilter.read)
        }
        release()
    }

    /// Ends a parked read wait with `.closed` without closing the socket, and records no
    /// readiness (a listener's acceptor detached for a restart, #0209). Does nothing when no
    /// read wait is parked.
    func endReadWait() {
        guard let waiter = take(.read) else { return }
        waiter.resume(returning: .closed)
        #if !canImport(Darwin)
        // The wait armed itself: remove it so the next wait arms afresh (as `cancelWait`). On
        // Apple platforms the arm is the listener's accept turn and stays, so the turn is kept.
        if let fd = acquire() {
            loop.disarm(fd: fd, filter: EventFilter.read, target: self)
            release()
        }
        #endif
    }

    private func take(_ direction: Direction) -> UnsafeContinuation<WaitOutcome, Never>? {
        state.withLock { state in
            switch direction {
            case .read:
                defer { state.readWaiter = nil }
                return state.readWaiter
            case .write:
                defer { state.writeWaiter = nil }
                return state.writeWaiter
            }
        }
    }

    private func cancelWait(_ direction: Direction) {
        guard let waiter = take(direction) else { return }
        waiter.resume(returning: .cancelled)
        if closesOnCancel {
            state.withLock { $0.closedLocally = true }
            requestClose(abortive: false)
        } else if let fd = acquire() {
            // Remove the wait so the next one arms afresh. If it already fired, the loop
            // delivers it to whoever waits next, which just retries. (If that next wait arms
            // before the delivery, `EV_ADD` updates the new wait in place and one retain of
            // this long-lived listener core is never released: a bounded, rare leak.)
            loop.disarm(fd: fd, filter: direction.filter, target: self)
            release()
        }
    }

    override func eventFired(filter: Int16) {
        let read = filter == EventFilter.read
        let waiter = state.withLock { state -> UnsafeContinuation<WaitOutcome, Never>? in
            if read {
                guard let waiter = state.readWaiter else { state.pendingRead = true; return nil }
                state.readWaiter = nil
                return waiter
            } else {
                guard let waiter = state.writeWaiter else { state.pendingWrite = true; return nil }
                state.writeWaiter = nil
                return waiter
            }
        }
        waiter?.resume(returning: .ready)
    }
}
