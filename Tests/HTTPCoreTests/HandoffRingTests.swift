import Foundation
@testable import HTTPCore
import Synchronization
import Testing

/// #0209: the single-producer, single-consumer hand-off rings behind the loops' run queues and
/// the QUIC engines' forwarded datagrams.
@Suite struct HandoffRingTests {
    final class Box: @unchecked Sendable {
        // @unchecked: each test hands it to exactly one other thread and joins it.
        var values: [Int] = []
    }

    @Test func pushesAndPopsInOrderUntilFull() {
        let ring = HandoffRing<Int>(capacity: 4)
        for value in 0..<4 { #expect(ring.push(value) == nil) }
        #expect(ring.push(4) == 4, "a full ring hands the item back")
        #expect(ring.hasItems)
        var popped: [Int] = []
        ring.popAll { popped.append($0) }
        #expect(popped == [0, 1, 2, 3])
        #expect(!ring.hasItems)
        #expect(ring.push(5) == nil)
        ring.popAll { popped.append($0) }
        #expect(popped == [0, 1, 2, 3, 5])
    }

    @Test func releasesItemsLeftInTheRing() {
        let deinits = Counter()
        do {
            let ring = HandoffRing<Token>(capacity: 8)
            for _ in 0..<5 { #expect(ring.push(Token(deinits)) == nil) }
            var first: Token?
            ring.popAll { if first == nil { first = $0 } }
            #expect(deinits.value.load(ordering: .relaxed) == 4)
            _ = first
        }
        #expect(deinits.value.load(ordering: .relaxed) == 5)
    }

    final class Counter: Sendable {
        let value = Atomic<Int>(0)
    }

    final class Token: Sendable {
        let counter: Counter
        init(_ counter: Counter) { self.counter = counter }
        deinit { counter.value.add(1, ordering: .relaxed) }
    }

    /// One producer thread and one consumer thread pass 200,000 items through a small ring:
    /// all arrive, in order, none twice.
    @Test(.timeLimit(.minutes(1)))
    func producerAndConsumerThreadsPassEveryItemInOrder() async {
        let ring = HandoffRing<Int>(capacity: 64)
        let total = 200_000
        let received = Box()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let consumer = Thread {
                while received.values.count < total {
                    ring.popAll { received.values.append($0) }
                }
                done.resume()
            }
            let producer = Thread {
                var next = 0
                while next < total {
                    if ring.push(next) == nil { next += 1 }
                }
            }
            consumer.start()
            producer.start()
        }
        #expect(received.values.count == total)
        #expect(received.values == Array(0..<total))
    }

    /// Several producers, each with its own ring in one consumer: every item arrives once, in
    /// each producer's order, and the consumer finds rings made after it started looking.
    @Test(.timeLimit(.minutes(1)))
    func inboundRingsCollectEveryProducer() async {
        let producers = 4
        let perProducer = 50_000
        let rings = InboundRings<Int>(producers: producers, ringCapacity: 32)
        let received = Box()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let consumer = Thread {
                while received.values.count < producers * perProducer {
                    rings.popAll { received.values.append($0) }
                }
                done.resume()
            }
            consumer.start()
            for producer in 0..<producers {
                Thread {
                    let ring = rings.ring(for: producer)
                    var next = 0
                    while next < perProducer {
                        if ring.push(producer * perProducer + next) == nil { next += 1 }
                    }
                }.start()
            }
        }
        #expect(!rings.hasItems)
        for producer in 0..<producers {
            let mine = received.values.filter { $0 / perProducer == producer }
            #expect(mine == Array(producer * perProducer..<(producer + 1) * perProducer))
        }
    }

    @Test func drainAfterStopTakesWhatIsLeftOnce() {
        let rings = InboundRings<Int>(producers: 2, ringCapacity: 8)
        #expect(rings.ring(for: 0).push(1) == nil)
        #expect(rings.ring(for: 1).push(2) == nil)
        var consumerTook: [Int] = []
        rings.drainAfterStop { consumerTook.append($0) }
        #expect(consumerTook.sorted() == [1, 2])
        // A producer that pushed after the consumer stopped drains its own ring.
        let ring = rings.ring(for: 0)
        #expect(ring.push(3) == nil)
        var producerTook: [Int] = []
        ring.drainAfterStop { producerTook.append($0) }
        #expect(producerTook == [3])
        ring.drainAfterStop { producerTook.append($0) }
        #expect(producerTook == [3])
    }

    @Test func registeredThreadsGetTheirOwnSlot() async {
        let slots = Box()
        let lock = NSLock()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let remaining = Counter()
            remaining.value.store(3, ordering: .relaxed)
            for _ in 0..<3 {
                Thread {
                    HandoffProducer.registerThread()
                    HandoffProducer.registerThread()   // once per thread
                    let slot = HandoffProducer.current ?? -1
                    lock.lock()
                    slots.values.append(slot)
                    lock.unlock()
                    if remaining.value.subtract(1, ordering: .acquiringAndReleasing).newValue == 0 { done.resume() }
                }.start()
            }
        }
        #expect(Set(slots.values).count == 3)
        #expect(slots.values.allSatisfy { $0 >= WorkerThread.capacity && $0 < HandoffProducer.capacity })
        #expect(HandoffProducer.current == nil || WorkerThread.current != nil, "an unregistered thread has no slot")
    }

    /// #0226: bytes pushed with `push(copying:)` live in the slot's own buffer, which later laps
    /// reuse (same address, no allocation) and only a larger item grows.
    @Test func copiedBytesReuseTheSlotBuffers() {
        struct Item { let tag: Int; let bytes: UnsafeRawBufferPointer }
        let ring = HandoffRing<Item>(capacity: 4)
        #expect(ring.slotStorageForTesting.isEmpty, "no storage before the first copy")
        var firstLap: [UnsafeMutableRawBufferPointer] = []
        for lap in 0..<50 {
            for slot in 0..<4 {
                let tag = lap * 4 + slot
                let payload = [UInt8](repeating: UInt8(truncatingIfNeeded: tag), count: 1_200 + slot)
                let pushed = payload.withUnsafeBytes { ring.push(copying: $0) { Item(tag: tag, bytes: $0) } }
                #expect(pushed)
            }
            let full = [UInt8](repeating: 0, count: 8).withUnsafeBytes { ring.push(copying: $0) { Item(tag: -1, bytes: $0) } }
            #expect(!full, "a full ring takes nothing")
            var seen: [Int] = []
            ring.popAll { item in
                #expect(item.bytes.count == 1_200 + item.tag % 4)
                #expect(item.bytes.allSatisfy { $0 == UInt8(truncatingIfNeeded: item.tag) })
                seen.append(item.tag)
            }
            #expect(seen == Array(lap * 4..<lap * 4 + 4))
            if lap == 0 { firstLap = ring.slotStorageForTesting }
            let now = ring.slotStorageForTesting
            #expect(now.map(\.baseAddress) == firstLap.map(\.baseAddress), "later laps reuse every slot's buffer")
        }
        #expect(firstLap.allSatisfy { $0.count == HandoffRing<Item>.slotBytesMinimum })
        // A datagram larger than the slot's buffer grows that slot only, once.
        let big = [UInt8](repeating: 7, count: 9_000)
        #expect(big.withUnsafeBytes { ring.push(copying: $0) { Item(tag: 7, bytes: $0) } })
        ring.popAll { item in #expect(item.bytes.count == 9_000 && item.bytes.allSatisfy { $0 == 7 }) }
        let grown = ring.slotStorageForTesting
        #expect(grown.filter { $0.count >= 9_000 }.count == 1)
        #expect(Array(grown.map(\.baseAddress).dropFirst()) == Array(firstLap.map(\.baseAddress).dropFirst()))
        // An empty item needs no bytes.
        #expect([UInt8]().withUnsafeBytes { ring.push(copying: $0) { Item(tag: 0, bytes: $0) } })
        ring.popAll { item in #expect(item.bytes.count == 0) }
    }

    /// #0226: a producer thread and a consumer thread pass 40,000 copied datagrams through a
    /// small ring; each arrives intact although the producer rewrites the slots lap after lap.
    @Test(.timeLimit(.minutes(1)))
    func copiedBytesSurviveConcurrentLaps() async {
        struct Item { let tag: Int; let bytes: UnsafeRawBufferPointer }
        let ring = HandoffRing<Item>(capacity: 8)
        let total = 40_000
        let received = Box()
        let corrupt = Counter()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let consumer = Thread {
                while received.values.count < total {
                    ring.popAll { item in
                        let expected = UInt8(truncatingIfNeeded: item.tag)
                        if item.bytes.count != 64 + item.tag % 1_400 || !item.bytes.allSatisfy({ $0 == expected }) {
                            corrupt.value.add(1, ordering: .relaxed)
                        }
                        received.values.append(item.tag)
                    }
                }
                done.resume()
            }
            let producer = Thread {
                var payload = [UInt8](repeating: 0, count: 1_464)
                var next = 0
                while next < total {
                    let count = 64 + next % 1_400
                    for index in 0..<count { payload[index] = UInt8(truncatingIfNeeded: next) }
                    let tag = next
                    let pushed = payload.withUnsafeBytes { raw in
                        ring.push(copying: UnsafeRawBufferPointer(rebasing: raw[0..<count])) { Item(tag: tag, bytes: $0) }
                    }
                    if pushed { next += 1 }
                }
            }
            consumer.start()
            producer.start()
        }
        #expect(received.values == Array(0..<total))
        #expect(corrupt.value.load(ordering: .relaxed) == 0)
    }
}
