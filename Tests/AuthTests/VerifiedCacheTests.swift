import Testing
@testable import Auth

/// #0194: the verified-value cache is a seqlock per slot: lookups take no lock, hits still hit,
/// and a reader racing a writer never sees a torn entry.
@Suite struct VerifiedCacheTests {
    static func digest(_ i: Int, slot: Int) -> (UInt64, UInt64, UInt64, UInt64) {
        (UInt64(i) << 8 | UInt64(slot), UInt64(i) &* 31, UInt64(i) &* 97, UInt64(i) &* 131)
    }

    @Test func storedValuesHitUntilTheyExpire() {
        let cache = CredentialStore.VerifiedCache()
        for i in 0..<CredentialStore.VerifiedCache.slots {
            cache.store(Self.digest(i, slot: i), user: i, expires: 100)
        }
        for i in 0..<CredentialStore.VerifiedCache.slots {
            #expect(cache.lookup(Self.digest(i, slot: i), now: 50) == i)
            #expect(cache.lookup(Self.digest(i, slot: i), now: 100) == nil)
        }
        // A different value in the same slot misses, then replaces it.
        let other = Self.digest(1000, slot: 3)
        #expect(cache.lookup(other, now: 50) == nil)
        cache.store(other, user: 7, expires: 100)
        #expect(cache.lookup(other, now: 50) == 7)
        #expect(cache.lookup(Self.digest(3, slot: 3), now: 50) == nil)
    }

    @Test(.timeLimit(.minutes(1))) func racingReadersNeverSeeATornEntry() async {
        let cache = CredentialStore.VerifiedCache()
        // Every writer stores values whose user is derived from the digest, all in one slot.
        await withTaskGroup(of: Int.self) { group in
            for task in 0..<8 {
                group.addTask {
                    var wrong = 0
                    for round in 0..<20_000 {
                        let i = (task &* 20_000 &+ round) % 4093 + 1
                        let digest = Self.digest(i, slot: 5)
                        if round % 4 == 0 {
                            cache.store(digest, user: i, expires: .max)
                        } else if let user = cache.lookup(digest, now: 0), user != i {
                            wrong += 1
                        }
                    }
                    return wrong
                }
            }
            var wrong = 0
            for await count in group { wrong += count }
            #expect(wrong == 0)
        }
    }
}
