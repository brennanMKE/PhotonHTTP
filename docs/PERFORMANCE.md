# Performance principles

These are the rules Photon follows for speed. They apply to every target on the request path: transports, protocol codecs, HTTP/1.1, HTTP/2, HTTP/3, QUIC and the components that run per request. `docs/ROADMAP.md` §7 maps them to specific code, and `AGENTS.md` turns the most important ones into hard rules. The top priority among them, no thread locking on the request path, is stated in `docs/PRIORITY.md`.

## The one idea behind everything

A server does the same thing millions of times: read a request, answer it. Whatever it costs **once per request** (or per frame, per packet, per stream) is the only cost that matters, because it is multiplied by the request rate.

| Cost per request on one core | Most requests per second that core can do |
|---|---:|
| 100 µs | 10,000 |
| 10 µs | 100,000 |
| 1 µs | 1,000,000 |
| 100 ns | 10,000,000 |

Before optimizing, divide: CPU time by requests. For example, Network.framework's QUIC on macOS tops out near 8,000 HTTP/3 req/s with its one protocol thread at 100%, so it spends about 125 µs of that thread per request. nginx answers about 45,000 on one worker, about 22 µs each. The gap is per-request work, and finding where those microseconds go is the whole job.

Every improvement falls into one of two buckets: **make each request cheaper**, or **run more requests at once on more cores**. A design that does neither isn't an optimization.

## 1. Shard, don't share

The most expensive mistake is funnelling every request through one shared thing: an actor, a lock, a serial queue, a shared dictionary, a single thread. Whatever runs in parallel upstream collapses to serial at that point, and more cores add nothing.

The symptom is unmistakable: one thread at 100% CPU while the other cores idle, and throughput that doesn't rise with concurrency. Photon's HTTP/3 on macOS showed exactly that: Network.framework processes every connection and stream of the process on one serial queue, and c=16 and c=64 gave the same 8,000 req/s.

The fix is to remove the sharing, not to make it cheaper:

- Give each connection (or each core's shard of connections) **private state**, owned by one thread for its whole life. Nothing to guard means no actor, no lock, no atomic and no `await`.
- Configuration is **immutable** and shared freely.
- Counters and metrics are **per connection or per shard**, merged once: on close, or when they're read.
- Synchronization happens **O(connections)** or **O(shards)** times, never O(requests).

When state truly must be shared, the options from fastest to slowest:

| Approach | Cost per request | Use when |
|---|---|---|
| Private state, merge once | none | Almost always: per-connection state, metrics, caches per shard |
| Striped state (N shards chosen by hash) | low | The work can't be split by connection, such as a global cache |
| `Mutex` with a short, non-suspending critical section | medium | Rare state that is genuinely shared, touched briefly |
| Atomics | medium | Single counters; CAS loops and shared cache lines still cost |
| Actor | high | Never on the request path |

Locks and atomics are cheaper than actor hops, but they still coordinate on every request. The win is to stop coordinating per request at all.

A contended `Mutex` can be far worse than its fast path suggests. On Linux arm64, Swift's `Mutex` spins in `wfe` before it sleeps, and without an armed monitor each `wfe` waits for the 100 µs timer event; the time is on-CPU but invisible to cycle-sampling profiles. One shared cache lock taken per request on four cores was a third of the server's CPU on the Raspberry Pi (#0173). Profile with `perf record -e cpu-clock` there, not cycles. For per-core state, ``WorkerThread`` gives each worker thread an index to shard by (``PerShard``). Do not look for a cheaper lock for state every core touches once per connection: shard it (`SharedMutex`, an adaptive pthread mutex once used for that, was removed in #0206).

## 2. Coordinate per batch, not per item

When some coordination can't be avoided, make each act of coordination cover many items:

- **Grant flow-control and stream credit in batches.** Granting one QUIC stream of credit (MAX_STREAMS) per finished stream doubled the frames built per request; granting every 50 cut it and gave 7–11% on its own.
- **Coalesce writes.** Send a response's head with its first body chunk, and the end-of-stream flag with the last, instead of separate sends. Every send through a transport has a fixed cost.
- **One read and one write per I/O wake-up**, each moving as many bytes as are ready.
- **Never `await` inside a loop that runs per byte, per header or per frame.** Move the `await` outside and batch the work inside.

The rule of thumb: the cost of a concurrency primitive must be small next to the work it guards. A hop or lock guarding a four-integer update costs 10–100× more than the update.

## 3. No allocations on the hot path

A heap allocation takes a lock or atomic in the allocator, pollutes the cache and has to be freed later. On the request path our code allocates nothing. Watch for the hidden ones in Swift:

- `String` creation, `split`, `components(separatedBy:)`, string interpolation
- `map` and `filter` that build arrays; `Data` slicing and `subdata`
- Closures that capture context; existential (`any P`) boxes
- Growing an array or dictionary past its capacity

Allocate up front and reuse: one receive buffer per connection with read and write indices, header storage cleared with `removeAll(keepingCapacity:)`, fixed capacities derived from configured limits. Never shift a buffer's bytes forward to drop a consumed prefix; advance an index instead.

## 4. Work in the cheapest form, convert at the edges

Keep data as bytes, integers, enums and byte ranges while processing; build `String`s, `Date`s or model values only when something actually asks for them.

- Methods are matched by comparing bytes into an enum; well-known header names become small integer IDs.
- Paths, queries and header values stay as byte ranges into the receive buffer; percent-decoding happens only if a `%` was seen.
- Scan and hash in the same pass: the header-name scan finds the `:` and computes the hash of the lowercased name at once, so each byte is read once.
- Hash raw bytes with a fast hash (FNV-1a) and compare with `memcmp`, not `String` hashing and Unicode equality.
- Pre-render what doesn't change: status lines, the `Date` header (once per second), headers of cached small files.

## 5. Use what you know about the input, and keep a validating path

General-purpose parsers pay for cases a protocol doesn't have. HTTP heads, HPACK, QPACK and QUIC frames have fixed grammars, so Photon parses them by hand: digit loops for `Content-Length`, fixed offsets for IMF-fixdate, table lookups for token characters.

Network input is untrusted, so speed never comes from skipping checks:

- The fast parser is fully bounds-checked and enforces limits (head size, header count, frame size) before it allocates or loops.
- A simple, obviously correct reference parser lives in test support, and a differential test checks both agree, including on input split at every byte offset.
- Correctness first: a faster version is accepted only when its output matches the reference.

## 6. Pick the concurrency tool for the kind of work

- **`async`/`await`** fits waiting: one `await` per read and one per write. A suspension is cheap next to a network round trip and expensive next to parsing a header.
- **No actors on the request path.** An actor call packages a continuation, enqueues it atomically, may suspend and may resume on a different thread. That is tens of nanoseconds at best, plus lost cache locality.
- **No per-request `Task`.** Connection and stream lifetimes are task-group trees; fan-out is coarse (one child per connection or stream), never per frame or per header.
- **Stay on one thread per connection.** Every thread hop resumes on a core whose caches don't hold the connection's buffers and state. A design that hands each packet or request from a receive thread to a worker thread pays that on every item; prefer one owner from socket to response.
- CPU-bound work (compression, hashing big files) is synchronous code inside one task; it isn't split into tiny async steps.

## 7. Watch the costs below your code

The framework or library you call has per-item costs too, and they're often the largest:

- **Per-item objects.** Network.framework turns each QUIC stream into a full `nw_connection` (create, start, path evaluation, state changes, cancel). That machinery, not QUIC or TLS, was most of its per-request time. Before building on an abstraction, find out what it creates per request.
- **Logging.** A log call per connection or stream is a per-request cost. Network.framework's own logging was worth about 30% of HTTP/3 throughput on macOS. Photon's access log is an optional component, off unless configured.
- **Per-call bridging.** `NWConnection` allocates `Data` and dispatch blocks per receive and send; that's a known floor to measure, not to ignore.

Profile below your code: `/usr/bin/sample <pid> 3` shows where the time goes, including inside system frameworks, and `ps -M <pid>` shows CPU per thread, which exposes a single pinned thread at once.

## 8. Choose data layout for the access pattern

- Parallel arrays (struct of arrays) for header storage; one byte arena with a ring for HPACK and QPACK dynamic tables.
- Open-addressed tables with power-of-two capacity, so `hash & mask` picks a slot; empty slots marked by a sentinel, not an `Optional`.
- Table-driven Huffman decoding.
- Fixed capacities from configured limits, so nothing resizes under load.

When a profile points at a dictionary lookup, a specialized table is a legitimate fix; until then, use the standard library.

## 9. Keep unsafe code small and contained

Speed sometimes needs `UnsafePointer`, `mmap` or `memcmp`, and those rely on invariants the compiler doesn't check. Keep them behind a small safe API (`ByteBuffer`, the Huffman tables), validate at the boundary, assert the invariants, and test against a safe reference. Try `Span` and `RawSpan` before raw pointers: they give most of the speed with bounds safety.

## 10. Optimize in order, and measure every step

1. **Structure.** Remove shared state, per-item async and per-item objects; spread work across cores. This is where the big multiples come from.
2. **Allocations and conversions.** Bytes instead of strings, integers instead of floating point, indices instead of copies.
3. **Micro-tuning.** SWAR or SIMD scanning, custom hashing, specialized tables. Only after 1 and 2, and only with measurements.

Measure before and after each change: `swift run -c release sws-bench` for nanoseconds and allocations per operation, `scripts/bench-servers.sh` for end-to-end throughput and latency against other servers. Record the machine and load average with every result, and keep the numbers in `docs/benchmarks/`.

## Let the tools enforce it

- Swift 6 strict concurrency (already on) flags isolation crossings, which is where hidden hops come from.
- `-Xfrontend -warn-long-function-bodies=100` and `-warn-long-expression-type-checking=100` surface compile-time hot spots.
- `-save-optimization-record=yaml` shows what the optimizer couldn't do in a hot function: failed inlining, leftover retain and release, unspecialized generics.
- Review against the checklist below.

## Review checklist

For any change that touches the request path:

- [ ] What does this cost per request, frame, packet or stream? Was it measured?
- [ ] Does any shared actor, lock, queue, atomic or thread now sit on the path of every request?
- [ ] Does it allocate per request (strings, arrays, closures, `Data`, existentials)?
- [ ] Is there an `await`, `Task`, or thread hop per item rather than per I/O?
- [ ] Is coordination (credit, acks, flushes, writes) batched?
- [ ] Is data converted to rich types only at the edge?
- [ ] Is input bounds-checked and limited, with a reference implementation and a differential test?
- [ ] What does the framework underneath create or log per request?
