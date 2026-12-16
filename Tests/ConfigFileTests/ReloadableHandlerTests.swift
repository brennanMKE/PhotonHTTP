import Foundation
import HTTPCore
import Synchronization
import Testing
@testable import ConfigFile

/// `ReloadableHandler` (#0127): new requests run on the replacement, old connections keep
/// their chain's observers, and a replaced chain's components stop once its connections closed.
@Suite struct ReloadableHandlerTests {
    final class Events: Sendable {
        let list = Mutex<[String]>([])
        func append(_ event: String) { list.withLock { $0.append(event) } }
        var all: [String] { list.withLock { $0 } }
    }

    /// Answers with its status; as a component, records its start and stop.
    struct Probe: HTTPHandler, ServerComponent, ConnectionObserver {
        let tag: String
        let status: HTTPStatus
        let events: Events

        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            HTTPResponse(status: status)
        }

        func run(server: ServerHandle) async throws {
            events.append("start \(tag)")
            while (try? await Task.sleep(for: .seconds(3600))) != nil {}
            events.append("stop \(tag)")
        }

        func connectionWillStart(_ connection: inout ConnectionContext) { events.append("open \(tag)") }
        func connectionDidEnd(_ connection: ConnectionContext) { events.append("close \(tag)") }
    }

    func eventually(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test(.timeLimit(.minutes(1)))
    func swapsForNewRequestsAndRetiresTheOldChainAfterItsConnections() async throws {
        let events = Events()
        let reloadable = ReloadableHandler(Probe(tag: "a", status: .ok, events: events))
        let storage = HTTPRequestStorage(bufferCapacity: 16, fieldCapacity: 1)
        let request = HTTPRequest(method: .get, path: .empty, headers: storage.fieldsView)
        let handle = ServerHandle(localAddresses: [], draining: ShutdownSignal(), requestShutdown: {})

        try await withThrowingTaskGroup { group in
            group.addTask { try await reloadable.run(server: handle) }
            try await eventually { events.all.contains("start a") }

            var connection = ConnectionContext(info: ConnectionInfo())
            reloadable.connectionWillStart(&connection)
            #expect(try await reloadable.handle(request, context: connection.requestContext).status == .ok)

            reloadable.replace(with: Probe(tag: "b", status: .notFound, events: events))
            try await eventually { events.all.contains("start b") }
            // The open connection's next request runs on the new chain; the old chain lives on.
            #expect(try await reloadable.handle(request, context: connection.requestContext).status == .notFound)
            #expect(reloadable.liveHandlers.map(\.tag) == ["a", "b"])
            #expect(!events.all.contains("stop a"))

            reloadable.connectionDidEnd(connection)
            try await eventually { events.all.contains("stop a") }
            #expect(reloadable.liveHandlers.map(\.tag) == ["b"])

            var second = ConnectionContext(info: ConnectionInfo())
            reloadable.connectionWillStart(&second)
            #expect(try await reloadable.handle(request, context: second.requestContext).status == .notFound)
            reloadable.connectionDidEnd(second)

            group.cancelAll()
        }
        #expect(events.all == ["start a", "open a", "start b", "close a", "stop a", "open b", "close b", "stop b"])
    }

    /// #0142: the request path loads the current generation unretained. Requests on open
    /// connections while chains are swapped and retired must always find a live chain.
    @Test(.timeLimit(.minutes(1)))
    func requestsDuringRepeatedSwapsAlwaysRunOnALiveChain() async throws {
        let events = Events()
        let reloadable = ReloadableHandler(Probe(tag: "0", status: .ok, events: events))
        let storage = HTTPRequestStorage(bufferCapacity: 16, fieldCapacity: 1)
        let request = HTTPRequest(method: .get, path: .empty, headers: storage.fieldsView)
        try await withThrowingTaskGroup { group in
            for _ in 0..<4 {
                group.addTask {
                    for _ in 0..<200 {
                        var connection = ConnectionContext(info: ConnectionInfo())
                        reloadable.connectionWillStart(&connection)
                        for _ in 0..<20 {
                            _ = try await reloadable.handle(request, context: connection.requestContext)
                        }
                        reloadable.connectionDidEnd(connection)
                    }
                }
            }
            group.addTask {
                for index in 1...500 {
                    reloadable.replace(with: Probe(tag: "\(index)", status: .ok, events: events))
                    await Task.yield()
                }
            }
            try await group.waitForAll()
        }
        #expect(reloadable.liveHandlers.map(\.tag) == ["500"])
    }

    /// #0190: connection counts are per shard. Connections that open on some threads and
    /// close on others leave per-shard counts that only add up as a sum: the old chain must
    /// retire exactly when its last connection closes, wherever that is.
    @Test(.timeLimit(.minutes(1)))
    func oldChainRetiresWhenItsLastConnectionClosesOnAnotherShard() async throws {
        let events = Events()
        let reloadable = ReloadableHandler(Probe(tag: "a", status: .ok, events: events))
        let handle = ServerHandle(localAddresses: [], draining: ShutdownSignal(), requestShutdown: {})
        func onThread<R: Sendable>(_ body: @escaping @Sendable () -> R) async -> R {
            await withCheckedContinuation { continuation in
                Thread { continuation.resume(returning: body()) }.start()
            }
        }
        try await withThrowingTaskGroup { group in
            group.addTask { try await reloadable.run(server: handle) }
            try await eventually { events.all.contains("start a") }

            // Six connections open on one thread, three on another.
            var connections = await onThread { () -> [ConnectionContext] in
                (0..<6).map { _ in
                    var connection = ConnectionContext(info: ConnectionInfo())
                    reloadable.connectionWillStart(&connection)
                    return connection
                }
            }
            connections += await onThread { () -> [ConnectionContext] in
                (0..<3).map { _ in
                    var connection = ConnectionContext(info: ConnectionInfo())
                    reloadable.connectionWillStart(&connection)
                    return connection
                }
            }
            reloadable.replace(with: Probe(tag: "b", status: .ok, events: events))
            try await eventually { events.all.contains("start b") }

            // All but one close, each on a thread of its own (no shard saw it open).
            let last = connections.removeLast()
            for connection in connections {
                await onThread { reloadable.connectionDidEnd(connection) }
            }
            try await Task.sleep(for: .milliseconds(50))
            #expect(!events.all.contains("stop a"))
            #expect(reloadable.liveHandlers.map(\.tag) == ["a", "b"])

            await onThread { reloadable.connectionDidEnd(last) }
            try await eventually { events.all.contains("stop a") }
            #expect(reloadable.liveHandlers.map(\.tag) == ["b"])
            group.cancelAll()
        }
    }

    /// Serves `websocket` by extended CONNECT, like WebSocketUpgrade or a proxy's websocket mount.
    struct WebSocketLike: HTTPHandler, ExtendedConnectProvider {
        var extendedConnectProtocols: [String] { ["websocket"] }
        func handle(_ request: HTTPRequest, context: RequestContext) async throws -> HTTPResponse {
            HTTPResponse(status: .ok)
        }
    }

    /// #0135: HTTP/2 and HTTP/3 must still find the chain's extended CONNECT protocols through
    /// the wrapper, and a reload changes what new connections see.
    @Test func extendedConnectProtocolsFollowTheCurrentChain() {
        let reloadable = ReloadableHandler(EitherHandler<WebSocketLike, Probe>.first(WebSocketLike()))
        #expect(MiddlewareChainInspector.extendedConnectProtocols(in: reloadable) == ["websocket"])
        reloadable.replace(with: .second(Probe(tag: "b", status: .ok, events: Events())))
        #expect(MiddlewareChainInspector.extendedConnectProtocols(in: reloadable).isEmpty)
        // Still one component and one observer: the wrapper, not the chain inside it too.
        #expect(MiddlewareChainInspector.serverComponents(in: reloadable).count == 1)
        #expect(MiddlewareChainInspector.connectionObservers(in: reloadable).count == 1)
    }

    /// #0207: a connection start reads the protocols from its shard's current generation,
    /// found once per generation, without the handler's lock (held here: taking it again
    /// would trap), on any thread.
    @Test func extendedConnectProtocolsTakeNoSharedLock() async {
        let reloadable = ReloadableHandler(EitherHandler<WebSocketLike, Probe>.first(WebSocketLike()))
        let held = reloadable.state.withLock { _ in reloadable.extendedConnectProtocols }
        #expect(held == ["websocket"])
        reloadable.replace(with: .second(Probe(tag: "b", status: .ok, events: Events())))
        let elsewhere = await withCheckedContinuation { (continuation: CheckedContinuation<[String], Never>) in
            Thread { continuation.resume(returning: reloadable.extendedConnectProtocols) }.start()
        }
        #expect(elsewhere.isEmpty)
        #expect(reloadable.state.withLock { _ in reloadable.extendedConnectProtocols }.isEmpty)
    }

    @Test func reloadOnlyKeysAreNotReportedAsRestartChanges() {
        let old = ServerSettings()
        var next = old
        next.root = "Other"
        next.proxy = []
        next.maxAge = nil
        #expect(next.restartOnlyChanges(comparedTo: old).isEmpty)
        next.port = 9
        next.maxConnections = 3
        #expect(next.restartOnlyChanges(comparedTo: old) == ["port", "maxConnections"])
    }

    /// #0140: the identity file and its password reload on SIGHUP; adding or removing `tls`
    /// and its port need a restart.
    @Test func tlsIdentityReloadsButItsPortNeedsARestart() {
        var old = ServerSettings()
        old.tls = .init(identity: "a.p12", password: .literal("x"), port: 8443)
        var next = old
        next.tls?.identity = "b.p12"
        next.tls?.password = .environment("P12_PASSWORD")
        #expect(next.restartOnlyChanges(comparedTo: old).isEmpty)
        next.tls?.port = 9443
        #expect(next.restartOnlyChanges(comparedTo: old) == ["tls.port"])
        next.tls = nil
        #expect(next.restartOnlyChanges(comparedTo: old) == ["tls"])
        #expect(old.restartOnlyChanges(comparedTo: next) == ["tls"])
    }
}
