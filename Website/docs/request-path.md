# The request path

What one HTTP/1.1 request costs in PhotonHTTP, and why. One task per connection owns
everything the request needs; it suspends twice, once to read and once to write, and between
those two points a synchronous parser and serializer work on raw bytes with no allocations and
no strings. A slower, obviously correct reference parser checks the fast one. The two pages
before this one are about running more requests at once; this one is about making each request
cheaper.

## One request, start to finish

The HTTP/1.1 connection loop, from [ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §5.3:

```
connection task (no actor; owns buffer, parser, state machine as locals)
loop:
  n = try await transport.receive(into: &inBuf)          // suspension 1
  while parser.parseHead(&inBuf) == .complete:           // sync, no allocation
      response = try await handler.handle(request, ctx)  // static dispatch
      serializer.write(response, into: &outBuf)          // sync
  try await transport.send(outBuf)                       // suspension 2 (per pipelined batch)
```

One task owns the receive buffer, the parser and the connection state machine as local
values. Nothing else can reach them, so nothing guards them. The task runs on the event loop
that owns its socket ([One thread per core](https://photon-http.sstools.co/docs/one-thread-per-core.md)), so the whole loop above
stays on one thread.

![One connection task reads, parses, calls the handler chain, serializes and writes: two suspensions per batch of requests, everything between them synchronous on raw bytes](https://photon-http.sstools.co/images/arch-request-path.png)

## Two suspensions

There is one `await` per read and one per write batch. Pipelined requests that arrive in one
read are parsed and answered in one pass, and their responses go out in one write. A suspension
is cheap next to a network round trip and expensive next to parsing a header, so Photon never
puts an `await` inside a loop that runs per byte, per header or per frame
([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §2 and §6). There are no per-request tasks and no actors on
this path.

## State machines are values

Every protocol layer's state is a value type with one method,
`mutating func handle(_ event: Event) -> Action`. It does no I/O, never awaits, and returns a
single action, never a list. The connection task does the I/O the action asks for. That keeps
the logic fast and lets tests drive it over an in-memory transport
([ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §5.4):

| Layer | State machines |
|---|---|
| Server | `ServerLifecycle`: idle, starting, running, draining(deadline), stopped, failed |
| HTTP/1.1 | `HTTP1Parser`, `ChunkedDecoder`, `HTTP1Connection` (idle, readingHead, handling, readingBody, writing, closing, tunnelled) |
| HTTP/2 | `FrameParser`, `HeaderBlockAssembler`, `HTTP2Connection`, `HTTP2Stream`, `FlowControlWindow`, HPACK tables |
| HTTP/3 | `VarintParser`, `H3FrameParser`, `UniStreamClassifier`, `H3RequestStream`, `H3Connection`, QPACK |
| WebSockets | `WSFrameParser`, `WSConnection`, message assembler, streaming UTF-8 validator |

## No allocations on the hot path

A heap allocation takes a lock or atomic in the allocator, pollutes the cache and has to be
freed later, so on the request path Photon's own code allocates nothing. The hidden
allocations in Swift are the ones to watch ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §3):

- `String` creation, `split`, `components(separatedBy:)`, string interpolation
- `map` and `filter` that build arrays; `Data` slicing and `subdata`
- closures that capture context; existential (`any P`) boxes
- growing an array or dictionary past its capacity

Instead, each connection has one receive buffer with read and write indices; consumed bytes
are dropped by advancing an index, never by shifting the buffer. Header storage is cleared with
`removeAll(keepingCapacity:)`, and capacities come from the configured limits, so nothing grows
under load.

## Bytes, not strings

Data stays as bytes, integers, enums and byte ranges while a request is processed, and becomes
a `String` only if a handler asks for one ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §4):

- The method is matched by comparing bytes into an enum.
- Well-known header names become small integer IDs.
- The path, query and header values are byte ranges into the receive buffer. Percent-decoding
  happens only if a `%` was seen.
- One pass scans and hashes: finding a header name's `:` also computes the FNV-1a hash of the
  lowercased name, so each byte is read once.
- What doesn't change is rendered ahead of time: status lines, the `Date` header (once a
  second), and the headers of cached small files.

## Use what you know, and keep a validating path

HTTP heads have a fixed grammar, so Photon parses them by hand: digit loops for
`Content-Length`, a table lookup for token characters. Network input is untrusted, so speed
never comes from skipping checks ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §5):

- The fast parser is fully bounds-checked and enforces its limits (head size, header count)
  before it allocates or loops.
- A simple reference parser lives in the test support target, and a differential test checks
  that both agree, including on input split at every byte offset.
- A faster version is accepted only when its output matches the reference.

## Data layout and unsafe code

Header storage is parallel arrays; HPACK and QPACK dynamic tables are a ring over one byte
arena; lookup tables are open-addressed with power-of-two capacity, and Huffman decoding is
table-driven ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §8). The unsafe code that speed needs stays
behind small safe types such as `ByteBuffer` and the Huffman tables, validated at the boundary
and tested against a safe reference (§9).

## The handler chain costs nothing you don't use

The handler chain (access log, compression, router, static files and the rest) is built by a
result builder into one nested generic type. Calls through it are statically dispatched, and a
component you don't register is not compiled into the chain at all; an `if` that leaves one
out costs one predictable branch ([ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §1 and §5.1). How to build a
chain is in [Overview and architecture](https://photon-http.sstools.co/docs/overview.md#requests-handlers-and-the-chain).

## Static files

Small files are cached in memory with their response headers already rendered, and revalidated
with `stat` at most once a second. Large files go out with `sendfile(2)` or bounded reads, so
memory stays flat however big the file
([architecture write-up](https://gist.github.com/brennanMKE/095e54b39c0250a46e0923aa322b72f0)).
A cache hit answers on the event loop; a miss goes to the blocking pool
([No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md#blocking-work-without-a-shared-hot-path)).

## What it measures

Micro-benchmarks from `sws-bench` on an Apple M4 Pro
([Performance notes](https://photon-http.sstools.co/docs/performance.md), records
[M-final-micro.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M-final-micro.md) and [M3-micro.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M3-micro.md)):

| Operation | Time | Allocations |
|---|---:|---:|
| Parse a request head with 10 headers | about 133 ns | 0 |
| Serialize a 200 response with 5 headers | about 75 ns | 0 |
| Serialize a 200 response with 10 headers | about 110 ns | 0 |
| Static-file cache hit (626-byte `index.html`) | about 75–80 ns | 0 |
| A disabled `if` component in the chain | about 2 ns | 0 |
| A component that is not registered | nothing | 0 |

End-to-end numbers, with nginx and other servers, are in [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md).

## Watch the costs below your code

The framework underneath has per-request costs too, and they are often the largest
([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §7):

- **Per-item objects.** Network.framework turns each QUIC stream into a full `nw_connection`:
  created, started, path-evaluated, cancelled. That machinery, not QUIC or TLS, was most of
  its per-request time.
- **Logging.** A log call per connection or stream is a per-request cost. Network.framework's
  own logging was worth about 30% of HTTP/3 throughput on macOS; Photon's access log is an
  optional component, off unless configured.
- **Per-call bridging.** `NWConnection` allocates `Data` and dispatch blocks for every receive
  and send: a floor to measure, not to ignore.

That is where the HTTP/3 story starts: [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md).

## Read next

- [One thread per core](https://photon-http.sstools.co/docs/one-thread-per-core.md): why each connection stays on one thread.
- [Design goals](https://photon-http.sstools.co/docs/design-goals.md): the goals and the cost-per-request arithmetic.
- [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md): the top rule in detail.
- [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md): the HTTP/3 case study.
- [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md) and [Overview and architecture](https://photon-http.sstools.co/docs/overview.md).
