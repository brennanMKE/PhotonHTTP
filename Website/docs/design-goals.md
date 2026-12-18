# Design goals

PhotonHTTP is an HTTP/1.1, HTTP/2 and HTTP/3 server written in Swift 6 with Swift Concurrency.
Its speed comes from structure, not from tuning: what each request touches, how often it
suspends, and whether it ever waits on another connection. A server does the same thing
millions of times, so whatever it costs once per request is the cost that matters
([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md)). This page states the goals in order of priority, the
arithmetic behind them, and where each one is explained.

## The goals, in order

0. **No request waits on state another connection can hold.** This outranks every feature and
   milestone: no lock, atomic, actor, serial queue or thread shared between connections on the
   request path ([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md)). See [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md).
1. **A minimal core with optional components.** The core is a lean HTTP server. Static files,
   compression, WebSockets, HTTP/2, HTTP/3, TLS, virtual hosts, authentication and the access
   log are each an opt-in component in its own target. A component that is not registered
   costs nothing on the hot path.
2. **Swift Concurrency with explicit state machines.** Reads are demand-driven with
   backpressure, and no buffer is unbounded. Every protocol layer's state is a value type with
   one `mutating func handle(_ event:) -> Action`, testable without I/O.
3. **The request is the hot loop.** The request path allocates nothing in Photon's code, makes
   no actor hops, does no `String` or Foundation work, and parses bytes directly. See
   [The request path](https://photon-http.sstools.co/docs/request-path.md).
4. **HTTP/3 without writing QUIC.** Photon writes HTTP/3 framing and QPACK; the system's
   Network.framework or the ngtcp2 library supplies QUIC, TLS 1.3, loss recovery and
   congestion control. See [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md).
5. **Measure everything.** `sws-bench` reports nanoseconds and allocations per operation, and
   a regression over 10% blocks a milestone.

Goals 1 to 5 are from [ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §1; goal 0 is placed above them by
[PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md).

## One idea behind everything: cost per request

Whatever a server spends once per request (or per frame, per packet, per stream) is
multiplied by the request rate. Dividing one second by the CPU time of a request gives the
most requests one core can serve:

| Cost per request on one core | Most requests per second that core can do |
|---|---:|
| 100 µs | 10,000 |
| 10 µs | 100,000 |
| 1 µs | 1,000,000 |
| 100 ns | 10,000,000 |

Every improvement falls into one of two buckets: **make each request cheaper**, or **run more
requests at once on more cores**. A design that does neither isn't an optimization
([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md), "The one idea behind everything").

![At 100 µs per request a core serves 10,000 requests a second, at 1 µs a million; Photon's measured CPU per request is 20.4 µs over HTTP/3 and 11.1 µs over HTTP/1.1](https://photon-http.sstools.co/images/arch-cost-per-request.png)

The measured side of that image is from [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md): 20.4 µs of server CPU per
HTTP/3 request on Photon's ngtcp2 engines against nginx's 26.5 µs, and 11.1 µs per keep-alive
HTTP/1.1 request against nginx's 44.4 µs, on a Mac mini M4 Pro.

## Decisions that follow

| Decision | Choice | Why |
|---|---|---|
| Cleartext TCP | BSD sockets with kqueue (macOS) or epoll (Linux) | Network.framework's accept cost about 665 µs and 409 allocations per connection, serialized on one queue; the BSD listener gets about 22k new connections a second, on par with nginx (#0113) |
| Actors | None on the request path | An actor call can suspend and resume on another thread. HTTP/2's per-connection state is a `Mutex` with non-suspending critical sections |
| `DispatchQueue` | Only where Network.framework requires one, and for signal sources in the executable | A serial queue is a point every item passes through ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §1); Swift Concurrency and the event loops do the rest |
| Linux | epoll, OpenSSL for TLS, ngtcp2 for QUIC | The same protocol code; only the system layer differs |
| Dependencies | None in the default macOS build | Everything on the request path is code Photon controls ([Overview and architecture](https://photon-http.sstools.co/docs/overview.md)) |

Source: [ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §2. Photon's ngtcp2 engines vendor ngtcp2 and need
OpenSSL 3.5, so on macOS they are opt-in with the `NGTCP2` package trait
([HTTP/3](https://photon-http.sstools.co/docs/http3.md#quic-engines-on-macos)).

## How the server is layered

A request comes in through a transport (BSD sockets on an event loop, or Network.framework for
TLS and QUIC), reaches a connection task in the server's structured task tree, is decoded by
that connection's protocol state machine, and is answered by the handler chain. The protocol is
chosen once per connection, by ALPN or by the cleartext preface. The handler chain is one
nested generic type built at compile time, so a component you don't use is not in it at all.
The component list is in [Overview and architecture](https://photon-http.sstools.co/docs/overview.md).

![Four layers: transports, the server's task tree, protocol state machines and the handler chain; protocol selection happens once per connection](https://photon-http.sstools.co/images/arch-layers.png)

## Optimize in order

[PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §10 fixes the order:

1. **Structure.** Remove shared state, per-item async work and per-item objects; spread work
   across cores. This is where the big multiples come from.
2. **Allocations and conversions.** Bytes instead of strings, integers instead of floating
   point, indices instead of copies.
3. **Micro-tuning.** SWAR or SIMD scanning, custom hashing, specialized tables. Only after 1
   and 2, and only with measurements.

![Optimize in order: structure first, then allocations and conversions, then micro-tuning, measuring each step](https://photon-http.sstools.co/images/arch-optimize-order.png)

The biggest single step Photon has measured was structural: one QUIC engine per core took
HTTP/3 on the Mac from 9k to 130k requests a second (#0214,
[One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md)). Micro-tuning has been tried and dropped when it
did not move requests a second ([Performance notes](https://photon-http.sstools.co/docs/performance.md#tried-and-dropped-simd-and-accelerate)).

## Measured, and enforced by tools

- **`sws-bench`** measures nanoseconds and allocations per operation. A regression over 10%
  blocks a milestone ([ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §1).
- **`scripts/bench-servers.sh`** measures end-to-end throughput, latency and server CPU per
  request against nginx and other servers, with a contention mode that runs every case at 16
  and 64 connections ([No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md#keeping-it-that-way)).
- **`scripts/check-shared-locks.sh`**, run by `swift test`, fails on a lock or atomic
  declaration that its allowlist does not name with an owner
  ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md), "Let the tools enforce it").
- **The load average is recorded with every result**, because the benchmark Mac is also a
  workstation. The records are in [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md) and
  [Performance notes](https://photon-http.sstools.co/docs/performance.md).

## Read next

- [One thread per core](https://photon-http.sstools.co/docs/one-thread-per-core.md): the problem every multi-core server has, and
  Photon's answer.
- [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md): the top rule in detail.
- [The request path](https://photon-http.sstools.co/docs/request-path.md): what one HTTP/1.1 request costs, step by step.
- [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md): the HTTP/3 case study.
- [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md) and [Overview and architecture](https://photon-http.sstools.co/docs/overview.md).
