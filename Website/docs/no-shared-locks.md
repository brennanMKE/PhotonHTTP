# No shared locks

PhotonHTTP's first architectural requirement outranks every feature: no request, stream or
connection waits on state another connection can hold. This page explains why sharing is the
expensive mistake, what "shard, don't share" means in Photon's code, what is still allowed,
what removing the shared locks measured, and how the rule is kept from regressing. The
requirement itself is [PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md).

## The rule

> **No request, stream or connection waits on state that another connection can hold.**

Each connection's state belongs to one owner, and that owner is one thread. Nothing that runs
per request, per frame, per packet or per connection takes a lock, an atomic, an actor, a
serial queue or a shared thread that other connections also use.

## Why sharing is the expensive mistake

Work spread across many cores gains nothing if every item passes through one shared thing.
Whatever runs in parallel upstream collapses to serial at that point, and more cores add
nothing. The coordination often costs far more than the work it guards. The symptom is one
thread at 100% CPU while the other cores idle, and throughput that does not rise with
concurrency ([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md), "Why"; [PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §1).

Photon has hit it twice:

- **Its own locks.** Lock spinning measured 61–63% of on-CPU time under connection churn on
  Linux (#0173). Server-wide timer, shutdown, reload and listener state, and the HTTP/3
  connection tracker, had all put shared locks back on the request path.
- **A framework's queue.** Network.framework processes every QUIC connection and stream of a
  process on one serial queue. HTTP/3 on macOS gave the same 8,000 requests a second at 16 and
  at 64 connections.

![With one shared lock every core waits in the same queue; with state sharded per core each event loop owns its connections, timer, cache and counters and nothing is shared](https://photon-http.sstools.co/images/arch-shard-dont-share.png)

## Shard, don't share

The rules from [PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md):

1. **Shard, don't share.** State is per connection, or per event loop or engine thread (one
   per core). Configuration is immutable and shared freely. Counters and registries are per
   shard, merged when someone reads them.
2. **One owner from socket to response.** A connection's tasks run on the thread that owns its
   socket (a per-loop `TaskExecutor`), with no hand-off to another thread per request. The
   reasons are in [One thread per core](https://photon-http.sstools.co/docs/one-thread-per-core.md).
3. **Synchronize O(shards), never O(requests).** Under `Connection: close` each connection is
   one request, so state shared per connection counts as state shared per request.

## Cheaper is not a fix

Rule 4: remove the sharing; don't make it cheaper. When state truly must be shared, the
options from fastest to slowest are ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §1):

| Approach | Cost per request | Use when |
|---|---|---|
| Private state, merge once | none | Almost always: per-connection state, metrics, caches per shard |
| Striped state (N shards chosen by hash) | low | The work can't be split by connection, such as a global cache |
| `Mutex` with a short, non-suspending critical section | medium | Rare state that is genuinely shared, touched briefly |
| Atomics | medium | Single counters; CAS loops and shared cache lines still cost |
| Actor | high | Never on the request path |

A contended `Mutex` can be far worse than its fast path suggests. On Linux arm64, Swift's
`Mutex` spins in `wfe` before it sleeps, and each `wfe` can wait for the 100 µs timer event;
the time is on-CPU but invisible to cycle-sampling profiles. One shared cache lock taken per
request on four cores was a third of the server's CPU on a Raspberry Pi (#0173). An adaptive
mutex tried there, `SharedMutex`, made the lock cheaper but kept the sharing, and #0206
deleted it.

## What is allowed

Rule 5 allows two kinds of lock:

- **A per-connection lock that only that connection's own tasks touch.** One owner, with rare
  access from another task. HTTP/2's connection state is this kind: a `Mutex` owned by one
  connection, with critical sections that never suspend.
- **Locks taken only at startup, reload or shutdown.**

Anything else needs the owner's approval and a contention benchmark.

## What it changed

The M20 milestone moved every kind of state that connections shared
([ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §8, M20). Among them:

| State | Now |
|---|---|
| Timers | One timer per event loop or engine (#0187) |
| HTTP/3 idle tracking and counters | Per connection (#0189) |
| Shutdown, reload and listener state | Per shard (#0190) |
| Which thread runs a connection | One loop per core is the task executor for its connections (#0173, #0192) |
| Static-file cache hits | Lock-free (#0193) |
| Accept | On every event loop, no hand-off per new connection (#0206) |

On the Mac, that cut Photon's CPU per request by 38% for HTTP/1.1 with a new connection per
request (47.7 → 29.4 µs), 50% for HTTP/1.1 keep-alive (22.4 → 11.1 µs) and 44% for cleartext
HTTP/2 (36.4 → 20.5 µs), all at 16 connections. nginx used 127.7, 44.4 and 44.1 µs in the
same cases ([M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md), Mac section, 2026-12-15). The
full table is in
[Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md#mac-cpu-per-request-after-removing-shared-locks).

![Removing shared locks cut Photon's CPU per request 38–50% on HTTP/1.1 and HTTP/2; Photon uses a quarter to half of nginx's](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p4-locks.png)

## Blocking work without a shared hot path

An event loop must never block, but some calls can: opening a file that is not cached, a
`stat` to revalidate it, a read that is not in the page cache. Photon runs those through
`runBlocking`, which hands the call to a small pool of plain threads that are allowed to block;
the calling task resumes on its own loop afterwards. The pool's queue is shared by every
connection, so it is used only where a call can actually block, never per request
([BLOCKING-WORK.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/BLOCKING-WORK.md), "Rules" and "In Photon"):

- **Leaves the loop:** a static-file cache miss, a revalidation, a `pread` of a large file
  region that is not in the page cache.
- **Stays inline:** cache hits, recently remembered `404`s, `sendfile` from the page cache,
  regions up to 256 KiB.

![Event loop threads never block: a cache hit answers inline, a miss runs on a small pool of blocking threads and the task resumes on its own loop](https://photon-http.sstools.co/images/arch-blocking-pool.png)

Handlers get the same pool through `blocking { }`; see
[blocking calls in handlers](https://photon-http.sstools.co/docs/dynamic-sites.md#blocking-calls-in-handlers).

## Keeping it that way

Throughput at one concurrency level hides contention: a shared lock costs little at 16
connections and a third of the CPU at 64 (#0173). So every milestone that touches the request
path runs the contention gate ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md), "The contention gate"):

- HTTP/1.1, cleartext HTTP/2 and HTTP/3, each at 16 and 64 connections, keep-alive and
  `Connection: close`, recording the server's CPU per request and the load average.
- The gate: CPU per request at 64 connections is within noise of 16, and a profile of the
  64-connection close case shows no lock or atomic frames on top.
- At the source level, `scripts/check-shared-locks.sh` (run by `swift test`) fails on a lock
  or atomic declaration that `scripts/shared-locks-allowlist.txt` does not list with its
  owner.

And one question for every change on the request path:

> *What does this touch that another connection also touches, and how often?* If the answer
> is "something, per request or per connection", stop.

## What Photon cannot fix

Network.framework serializes QUIC on one queue and delivers TLS and QUIC I/O on its own queues
([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md)). Photon can shard its own state per connection on those
transports, but it cannot spread Network.framework's work across cores. On macOS the
multi-core HTTP/3 path is Photon's ngtcp2 engines: [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md).

## Read next

- [One thread per core](https://photon-http.sstools.co/docs/one-thread-per-core.md): why one owner per connection, in plain terms.
- [Design goals](https://photon-http.sstools.co/docs/design-goals.md): the goals this rule sits above.
- [The request path](https://photon-http.sstools.co/docs/request-path.md): what one HTTP/1.1 request costs, step by step.
- [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md): the HTTP/3 case study.
- [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md) and [Overview and architecture](https://photon-http.sstools.co/docs/overview.md).
