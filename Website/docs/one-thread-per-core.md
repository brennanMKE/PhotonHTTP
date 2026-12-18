# One thread per core

Every server on a multi-core machine has the same problem: many threads to schedule across a
few cores, and locks wherever those threads share state. This page explains, in plain terms,
why that costs so much, what Swift Concurrency changes, and how PhotonHTTP leans into one
thread per core: one event loop per core, each connection on the core that owns its socket,
and nothing shared between connections. The other pages in this section are the detail behind
it.

## Many cores, many threads

A modern computer has many cores, and the operating system schedules every runnable thread
across them. A server built as one thread per connection, or as a large pool of threads, has
far more threads than cores. The kernel keeps switching between them: it stops one thread,
saves its state, and starts another.

Each switch costs time the core does not spend answering requests. It also tends to land the
work on a core whose caches do not hold its data: the connection's buffers and state were warm
on the core it last ran on, and now they have to be fetched again
([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §6, "Stay on one thread per connection"). The more
connections, the more threads, and the more switching.

## And locks between them

When those threads touch the same state (a cache, a counter, a list of connections), they need
a lock, an atomic or a queue to take turns. Under load they wait on each other. Work that many
cores started in parallel becomes serial at that point, and the coordination often costs more
than the work it guards ([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md), "Why").

The symptom is easy to recognize: one thread at 100% CPU while the other cores idle, and
throughput that does not rise when more clients connect ([PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md)
§1).

![Many threads time-sliced across four cores switch constantly and wait on shared locks; with one thread per core each core runs its own event loop and its own connections without switching or locking](https://photon-http.sstools.co/images/arch-threads-per-core.png)

## What Swift Concurrency changes

Swift Concurrency makes tasks, not threads, the unit of work. A cooperative pool of threads,
about as wide as the machine has cores, runs those tasks. When a task reaches an `await`, for
example to wait for the next bytes from a socket, it gives its thread to another task instead
of blocking it. So the number of threads stays near the number of cores however many
connections are open: each connection is a small task, not a thread of its own.

That removes the excess: the switching between far more threads than cores. It does not remove
scheduling altogether, and it comes with one condition. The model only works if those few
threads never block. A thread stuck in a slow system call is a core that runs nothing else
([BLOCKING-WORK.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/BLOCKING-WORK.md), "Rules"). The last section of this page covers how
Photon keeps that condition.

## Photon leans into it

Photon takes the same idea one step further and pins each connection to its core:

- **One event loop per core.** Each loop is a thread that waits on kqueue (macOS) or epoll
  (Linux) for the sockets it owns.
- **Each loop is the executor for its connections.** Photon's connection tasks do not run on
  the default cooperative pool. Each event loop thread is a Swift `TaskExecutor`, and a
  connection's tasks run on the loop that owns its socket, from the first byte to the response,
  with no hand-off to another thread per request ([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md), rule 2).
- **Nothing to lock.** State belongs to one connection or to one loop. Configuration is
  immutable, and counters are kept per loop and merged when someone reads them
  ([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md), rule 1).
- **New connections are accepted on every loop**, so there is no hand-off per new connection
  either (#0206).
- **HTTP/3 gets the same treatment.** With Photon's ngtcp2 engines, each core runs one QUIC
  engine that owns its own connections, sockets and TLS context
  ([One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md)).

The process does have a few other threads: a small pool for calls that can block (below), and
Network.framework's own queues when it supplies TLS or QUIC. The request path itself is one
thread per connection, one connection per core's loop.

## What it has measured

Three results, each from a recorded run:

- **A thread hop per request, removed.** On a Raspberry Pi 5 in early December, Photon used
  2.4× nginx's CPU per request and switched threads about once per request (nginx: once every
  five): a task resumed by the epoll loop most likely hopped to another core
  ([architecture write-up](https://gist.github.com/brennanMKE/095e54b39c0250a46e0923aa322b72f0),
  2026-12-03). Each epoll thread then became the task executor for its connections, and the
  static-file cache got a lock-free front table per thread. Small-file keep-alive on the Pi
  rose from 42,503 to 65,992 requests a second (+55%), and the p99 fell from 4.7 ms to 1.2 ms
  ([Network.framework write-up](https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510),
  HTTP/1.1 update, 2026-12-15).
- **Shared locks, removed.** On the Mac, removing every lock shared between connections cut
  CPU per request by 38–50% on HTTP/1.1 and 44% on cleartext HTTP/2
  ([Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md#mac-cpu-per-request-after-removing-shared-locks), 2026-12-15).
  The detail is in [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md).
- **One QUIC engine per core.** HTTP/3 on the Mac went from about 8,000 requests a second on
  Network.framework's single thread to 147.5k on Photon's engines, against nginx's 37.4k
  ([Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md#http3-on-the-mac), 64 open connections, 2026-12-16). The detail
  is in [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md).

## The condition: never block a loop

One thread per core only works if those threads never wait. A blocking call on an event loop
stalls every connection on that core. On a QUIC engine thread it stalls that engine's packets,
acknowledgements and timers too ([BLOCKING-WORK.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/BLOCKING-WORK.md), rule 1).

So calls that can block, such as file system calls on a cache miss or a synchronous C library,
run on a small separate pool of threads that are allowed to block, and the task then resumes
on its own loop. Photon uses that hand-off only where a call can actually block, never per
request, because each one costs a thread switch and the pool's queue is shared by every
connection ([BLOCKING-WORK.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/BLOCKING-WORK.md), rules 5 and 6). Cache hits answer inline
on the loop. Handlers can use the same pool; see
[blocking calls in handlers](https://photon-http.sstools.co/docs/dynamic-sites.md#blocking-calls-in-handlers).

## Why owning the code matters

The default macOS build has no package dependencies
([Overview and architecture](https://photon-http.sstools.co/docs/overview.md)). The request path is code whose threads, hops and
locks Photon decides, so each one can be measured and removed.

The counter-example shows why that matters. Network.framework runs every QUIC connection of a
process on one serial queue, and Photon could not change that from outside. HTTP/3 scaled only
once Photon ran its own engines ([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md), "Rules";
[PERFORMANCE.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PERFORMANCE.md) §7).

There are honest limits. TLS and Network.framework's QUIC still deliver I/O on the system's
queues, so those transports keep that hop ([ROADMAP.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/ROADMAP.md) §8, M20). Photon's
ngtcp2 engines vendor ngtcp2 and link OpenSSL 3.5, which is why they are opt-in on macOS
([HTTP/3](https://photon-http.sstools.co/docs/http3.md#quic-engines-on-macos)).

## Read next

- [Design goals](https://photon-http.sstools.co/docs/design-goals.md): what Photon is built to do, and the rules that follow.
- [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md): the top rule, how state is sharded, and what removing
  the locks measured.
- [The request path](https://photon-http.sstools.co/docs/request-path.md): what one HTTP/1.1 request costs, step by step.
- [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md): the HTTP/3 case study, from 8,000 requests a
  second to 147.5k.
- [Benchmarks](https://photon-http.sstools.co/docs/benchmarks.md) for every comparison table, and
  [Overview and architecture](https://photon-http.sstools.co/docs/overview.md) for the components.
