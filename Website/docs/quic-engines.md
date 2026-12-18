# One QUIC engine per core

On macOS, Network.framework's QUIC tops out near 8,000 HTTP/3 requests a second on a server,
however many clients connect. Photon's own QUIC engines, built on ngtcp2, run one per core,
give each client a connected UDP socket, and share nothing between connections. On the same
Mac they reached 147.5k requests a second against nginx's 37.4k. This page is the case study
behind that: find the per-request cost, find the shared thing, remove it, and measure each
step. The settings and the build command are in [HTTP/3](https://photon-http.sstools.co/docs/http3.md#quic-engines-on-macos).

## The symptom

On a Mac mini M4 Pro, Photon's HTTP/3 over Network.framework served about 8,000 requests a
second at 16 connections and at 64 alike (8.1k and 7.8k). One thread,
`com.apple.network.connections`, sat at 99–100% CPU while the other 11 cores were idle. The
same server on the same machine did 60,381–78,763 requests a second over cleartext HTTP/2, and
nginx's HTTP/3 did 44,918–47,316
([Network.framework write-up](https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510),
"Summary" and "The comparison that exposed it", 2026-12-04).

One thread busy and throughput flat as concurrency rises: that is the signature of a shared
point ([No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md)).

## Why: one thread, and a full connection per stream

The cause is architectural, not a tuning problem:

1. **One thread does all the work.** Network.framework runs the protocol processing for every
   connection and every stream in the process on one serial workloop, the "default network
   context".
2. **Every QUIC stream is a full connection object.** Each HTTP/3 request arrives as a new
   `nw_connection`: it is created, started, has its path evaluated, reports `ready`, is logged
   and is cancelled.
3. **The public API gives no way out.** Contexts can't be swapped, the default context's
   scheduling can't be changed, and macOS doesn't spread UDP flows across `SO_REUSEPORT`
   sockets, so there is no second thread or second listener to move work to.

A profile of that one thread put about 55% of its time on the per-stream `nw_connection` life
cycle plus the `os_log` calls that log every connection and stream, and about 11% on granting
one stream of credit (MAX_STREAMS) per finished stream. The QUIC packet work and the
encryption were a minority. The QUIC spike had already measured the per-stream cost at about
590 allocations and 0.4–0.8 ms ([ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §6).

Network.framework is designed for clients: an app with a handful of connections, where one
serial context keeps state changes ordered and a rich per-connection object is worth its cost.
On a server, every HTTP/3 request becomes one of those objects on that one thread, and the
multiplexing that makes HTTP/3 cheap on the wire is undone on the host.

## What tuning could and could not do

Every option tried, 14-byte file, requests a second (write-up, "Every option I tried,
measured"):

| Option | 16 connections | 64 connections | Result |
|---|---:|---:|---|
| Baseline | 8.1k | 7.8k | |
| Silent default context | 10.5k | 10.2k | +30% |
| Batch MAX_STREAMS (credit every 50 finished streams, not every 1) | 8.7k | 8.6k | +7–11% |
| Both | 11.3k | 11.7k | +40–51%: the ceiling |
| A separate context per listener | 8.1k | 7.7k | No effect: the setting is silently ignored |
| Several listeners on one port (`SO_REUSEPORT`) | – | – | Impossible: macOS delivers all UDP flows to the last-bound socket |

Two of these, the silent context and the separate context, used private Network.framework
calls, for measurement only; batching stream credit needs none. Even with both
changes the ceiling was the per-stream connection life cycle inside Network.framework, on one
thread.

## The design: engines that share nothing

The way out is to not use Network.framework for QUIC on the server. Photon's ngtcp2 engine,
first written for Linux, runs on macOS too, one engine thread per core. On Linux the kernel
spreads one UDP port across several sockets with `SO_REUSEPORT`. macOS gives every datagram to
the newest socket instead, so Photon shares the port another way
([faster-than-nginx write-up](https://gist.github.com/brennanMKE/adf04fb39542f7db798b1a9ecc54291f),
"How: one QUIC engine per core"):

1. **Engine 0 owns the listening socket.** When a new client's first packet arrives, engine 0
   picks the engine that should own the connection and hands it the packet over a lock-free
   single-producer ring.
2. **That engine opens its own UDP socket** on the same port and **connects** it to the
   client's address. From then on the kernel delivers that client's packets straight to that
   socket, in that engine's own kqueue, on its own core.
3. **Nothing is shared.** Each engine has its own connections, its own TLS context and its own
   memory. No lock, atomic or queue is shared between connections.

On Linux each engine has its own `SO_REUSEPORT` socket, and the first byte of every connection
ID the server issues names its engine, so a packet that reaches the wrong socket after an
address change is forwarded to the engine that owns its connection.

![Network.framework runs every QUIC stream of the process on one thread; Photon's engines each own a core, a kqueue, a TLS context and a connected UDP socket per client](https://photon-http.sstools.co/images/arch-quic-engines.png)

## What engines buy, and where it stops

With 64 open connections, one request at a time on each, Network.framework served 9.1k
requests a second at 200 µs of CPU each. One ngtcp2 engine served 62.5k at 16 µs, already
ahead of nginx's single worker (45.9k at 22 µs); four engines served 150k at 24 µs, and twelve
131k at 40 µs, because past four engines the load client, at about 5 cores, was the limit
([Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md#engines-and-cores), 2026-12-16). Later work (engine packing,
path-socket reuse, fewer engine jobs per request) brought the twelve-engine default down to
20–23 µs per request.

![One ngtcp2 engine serves 62.5k HTTP/3 requests a second against Network.framework's 9.1k and nginx's 45.9k; four engines serve 150k](https://photon-http.sstools.co/images/arch-engine-scaling.png)

## One change at a time

Each change was its own merge, benchmarked interleaved against the merge before it and against
nginx (write-up, "How it got there"):

- **#0214, engines on every core.** The step that matters: 9k → 130k requests a second.
- **#0217, packing.** New clients go to the first engine that isn't busy, so light load wakes
  few engines. CPU per request at 16 connections went from 53 to 31 µs.
- **#0218, a load client that measures handshakes.** oha reuses HTTP/3 connections, so it
  never measured one; `sws-bench h3load --new-connection` does.
- **#0219 and #0221, a macOS kernel quirk.** Closing a connected UDP socket makes Darwin drop
  datagrams on their way to other sockets on the same port, so new clients lost their first
  packet and waited for a resend. Photon now disconnects ended sockets and reuses them. Stalls
  went to zero, and the new-connection rate doubled.
- **#0223, TLS session resumption on any engine.** Reads also stop at the byte count kqueue
  reports, which cut system calls from 5.2 to 3.4 per request.
- **#0224, 2 engine jobs per request instead of 5.** This took CPU per request below nginx's:
  29 → 20.4 µs.

![CPU per request falls from 227 µs on Network.framework to 20.4 µs; new connections rise from 582 a second to 7.3k with no stalls](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p3-journey.png)

## The result

![Photon's own QUIC engines serve 147.5k HTTP/3 requests a second against nginx's 37.4k, and 7.3k new connections a second against 2.7k](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p1-hero.png)

Against nginx 1.31.11 on the same Mac (2026-12-16):

- **3.4× (16 connections) and 3.9× (64 connections) nginx's requests on open connections**, at
  13–23% less CPU per request. At 64 connections that is about 147.5k requests a second
  (147.8k and 147.2k in two rounds) at 20.4 µs each, against nginx's 37.4k at 26.5 µs.
- **1.6× and 2.6–2.8× its new connections a second**, each a full TLS 1.3 handshake, at the
  same or less CPU per handshake.
- **No stalls.** On Network.framework 4–8 requests per new-connection run waited 900 ms or more
  for a lost first datagram; the engines had none, and neither did nginx.

Every case, with both rounds and CPU per request, is in
[Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md#http3-on-the-mac).

## What it costs

The engines use OpenSSL 3.5's QUIC TLS API, which macOS does not ship. So on macOS they are
opt-in with the `NGTCP2` package trait and Homebrew's `openssl@3`, and the default build keeps
its zero-dependency rule and serves HTTP/3 on Network.framework. Certificates still load in
memory from the same PKCS#12 file, with no keychain access. The build command and every
`http3` setting are in [HTTP/3](https://photon-http.sstools.co/docs/http3.md#quic-engines-on-macos).

## Where it is not ahead

- **Linux.** HTTP/3 always runs on the ngtcp2 engines there, and nginx is still ahead on
  HTTP/3 ([Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md#linux)).
- **Loopback.** Every number here is on loopback with the load client on the same machine, so
  read them as relative, not absolute.

## Further reading

- [Why Apple's Network.framework is slow at HTTP/3 and QUIC on the server](https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510)
- [PhotonHTTP is now faster than nginx at HTTP/3 on the Mac](https://gist.github.com/brennanMKE/adf04fb39542f7db798b1a9ecc54291f)
- [HTTP/3](https://photon-http.sstools.co/docs/http3.md): the engines, the settings and the limits.
- [M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md): the benchmark records.

## Read next

- [One thread per core](https://photon-http.sstools.co/docs/one-thread-per-core.md): the idea these engines apply.
- [Design goals](https://photon-http.sstools.co/docs/design-goals.md): the goals and the cost-per-request arithmetic.
- [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md): the top rule in detail.
- [The request path](https://photon-http.sstools.co/docs/request-path.md): what one HTTP/1.1 request costs, step by step.
- [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md) and [Overview and architecture](https://photon-http.sstools.co/docs/overview.md).
