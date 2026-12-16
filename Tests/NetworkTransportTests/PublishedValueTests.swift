@testable import NetworkTransport
import Synchronization
import Testing

/// The lock-free TLS identity slot (#0208): readers never see a torn or freed value while a
/// writer replaces it.
@Suite("PublishedValue (#0208)")
struct PublishedValueTests {
    final class Box: Sendable {
        let number: Int
        let check: Int
        init(_ number: Int) { self.number = number; check = number &* 31 }
    }

    @Test func replaceIsSeenByLaterReads() {
        let value = PublishedValue(Box(1))
        #expect(value.value.number == 1)
        value.replace(with: Box(2))
        #expect(value.value.number == 2)
    }

    @Test(.timeLimit(.minutes(1)))
    func readersRacingAWriterAlwaysSeeAWholeLiveValue() async {
        let value = PublishedValue(Box(0))
        // Readers yield often: busy readers must not starve the writer on a small pool.
        let done = Atomic<Bool>(false)
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    var last = 0
                    var ok = true
                    var reads = 0
                    while !done.load(ordering: .relaxed) {
                        let box = value.value
                        if box.check != box.number &* 31 || box.number < last { ok = false }
                        last = box.number
                        reads += 1
                        if reads % 64 == 0 { await Task.yield() }
                    }
                    return ok
                }
            }
            group.addTask {
                for number in 1...20_000 {
                    value.replace(with: Box(number))
                    if number % 64 == 0 { await Task.yield() }
                }
                done.store(true, ordering: .relaxed)
                return true
            }
            for await ok in group { #expect(ok) }
        }
        #expect(value.value.number == 20_000)
    }

    @Test func freeingTheStoreFreesEveryPublishedValue() {
        weak var first: Box?
        weak var last: Box?
        do {
            let a = Box(1), b = Box(2)
            first = a
            last = b
            let value = PublishedValue(a)
            value.replace(with: Box(3))
            value.replace(with: b)
            #expect(first != nil)   // kept alive for readers
        }
        #expect(first == nil)
        #expect(last == nil)
    }
}
