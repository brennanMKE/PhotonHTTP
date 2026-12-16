@testable import HTTP3
import HTTPCore
import HTTPTestSupport
import Testing

/// #0188: every request stream's ``H3Timeouts`` deadline is checked by one task per
/// connection; a stream starts no task and no timer sleep of its own.
@Suite(.timeLimit(.minutes(1)))
struct H3StreamDeadlineTests {
    @Test func manyConcurrentStreamsOnOneConnectionEachTimeOut() async throws {
        let configuration = H3Configuration(
            maxConcurrentRequestStreams: 64,
            timeouts: H3Timeouts(header: .milliseconds(150), body: .milliseconds(150)))
        let transport = InMemoryMultiplexedTransport.Configuration(maxStreamsBidirectional: 64)
        let tracker = H3ConnectionTracker()
        try await withH3Server(handler: EchoHandler(), configuration: configuration, serverTransport: transport,
                               tracker: tracker) { client, _ in
            let h3 = H3TestClient(transport: client)
            // Half a HEADERS frame each, then nothing: H3_REQUEST_REJECTED.
            var heads: [MuxStream] = []
            for _ in 0..<16 {
                heads.append(try await h3.openRequest(Array(H3Wire.headers(H3Wire.request()).prefix(3)), fin: false))
            }
            // A body that stalls after half of it: 408, then STOP_SENDING H3_NO_ERROR.
            var bodies: [MuxStream] = []
            for _ in 0..<16 {
                bodies.append(try await h3.openRequest(
                    H3Wire.headers(H3Wire.request(method: "POST", extra: [("content-length", "10")])) + H3Wire.data([1, 2, 3, 4, 5]),
                    fin: false))
            }
            // Complete requests on the same connection are not affected.
            try await withThrowingTaskGroup(of: String?.self) { group in
                for _ in 0..<16 {
                    group.addTask { try await h3.send(H3Wire.request(method: "POST"), body: [7, 7]).status }
                }
                for try await status in group { #expect(status == "200") }
            }
            for stream in heads {
                let response = await H3TestResponse.read(stream)
                #expect(response.resetCode == HTTP3Error.requestRejected.rawValue)
            }
            for stream in bodies {
                let response = await H3TestResponse.read(stream)
                #expect(response.status == "408")
                #expect(response.finished)
                try await waitUntil { stream.receivedStopSendingCode != nil }
                #expect(stream.receivedStopSendingCode == HTTP3Error.noError.rawValue)
            }
            // One task per timed-out stream, started only once its deadline passed.
            #expect(tracker.timeoutTasks == 32)
            try await waitUntil { tracker.liveRequestStreams == 0 }
            #expect(!client.isClosed)
            // The connection still serves.
            #expect(try await h3.send().status == "200")
        }
    }

    @Test func staggeredStreamsTimeOutFromTheirOwnArrival() async throws {
        let configuration = H3Configuration(timeouts: H3Timeouts(header: .milliseconds(400)))
        try await withH3Server(handler: PathHandler(), configuration: configuration) { client, _ in
            let h3 = H3TestClient(transport: client)
            let partial = Array(H3Wire.headers(H3Wire.request()).prefix(3))
            let clock = ContinuousClock()
            let start = clock.now
            let early = try await h3.openRequest(partial, fin: false)
            try await Task.sleep(for: .milliseconds(200))
            let late = try await h3.openRequest(partial, fin: false)
            let lateOpened = clock.now
            #expect(await H3TestResponse.read(early).resetCode == HTTP3Error.requestRejected.rawValue)
            #expect(clock.now - start >= .milliseconds(400))
            #expect(await H3TestResponse.read(late).resetCode == HTTP3Error.requestRejected.rawValue)
            // The later stream got its own full header timeout.
            #expect(clock.now - lateOpened >= .milliseconds(400))
        }
    }

    @Test func streamsStartNoTaskOrTimerOfTheirOwn() async throws {
        // The default limits: header, body, unread-body and send all set.
        let configuration = H3Configuration(maxConcurrentRequestStreams: 64)
        let transport = InMemoryMultiplexedTransport.Configuration(maxStreamsBidirectional: 64)
        let tracker = H3ConnectionTracker()
        let clock = ContinuousClock()
        let start = clock.now
        let requests = 256
        try await withH3Server(handler: EchoHandler(), configuration: configuration, serverTransport: transport,
                               tracker: tracker) { client, _ in
            let h3 = H3TestClient(transport: client)
            for _ in 0..<(requests / 64) {
                try await withThrowingTaskGroup(of: String?.self) { group in
                    for _ in 0..<64 {
                        group.addTask { try await h3.send(H3Wire.request(method: "POST"), body: [1, 2, 3]).status }
                    }
                    for try await status in group { #expect(status == "200") }
                }
            }
            let elapsed = clock.now - start
            #expect(tracker.timeoutTasks == 0)
            // The checker sleeps at most one tick (the shortest limit) at a time while a
            // deadline is armed, whatever the number of streams; a sleep per stream would be
            // at least `requests`.
            let tick = try #require(configuration.timeouts.streamTick)
            let bound = Int((elapsed / tick).rounded(.up)) + 2
            #expect(tracker.deadlineSleeps <= bound)
            #expect(tracker.deadlineSleeps < requests)
        }
    }
}
