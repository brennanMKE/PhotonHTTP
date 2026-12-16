# M20: no shared locks on the request path

Branch `exp/m20-no-locks` (an experiment off `main`; only what proves out moves to `main`)
against `main` 2307f3f. Each M20 issue is its own `--no-ff` merge, so a regression can be
bisected to one issue and switched off with a SwiftPM trait.

## Method

- `CONTENTION=1 scripts/bench-servers.sh 7 1`, release builds, loopback, oha on the same
  machine. `main` and exp run interleaved, 3 rounds each; every cell is the median.
- `µs/req` is the server's CPU time (user + system) divided by requests served. It shows
  contention and wasted wake-ups even when oha, not the server, limits req/s, which is the
  case for HTTP/1.1 and h2c on the Mac.
- nginx runs once per protocol as a reference (Mac nginx 1.31.11; Pi nginx built for #0163).
- Raw TSVs are in `M20-no-locks/` (`mac/`, `yoyo/`, `yoyo-0212/`).

Machines:

- **Mac:** Mac mini, Apple M4 Pro, 12 cores. This is the owner's workstation, so the load
  average was 4–18 during runs. Builds were paused while it ran.
- **yoyo:** Raspberry Pi 5, 4 cores, Linux aarch64, load 3–6.

## Mac (exp at 9ff1d03, after #0211)

| proto | case | c | main req/s | exp req/s | main µs/req | exp µs/req | Δ CPU/req | main p99 ms | exp p99 ms | nginx req/s, µs/req |
|---|---|---|---|---|---|---|---|---|---|---|
| h1 | close | 16 | 24,614 | 25,825 | 47.7 | 29.4 | −38% | 1.09 | 0.75 | 18,172, 127.7 |
| h1 | close | 64 | 25,198 | 26,224 | 49.9 | 28.6 | −43% | 3.45 | 4.09 | 18,606, 121.5 |
| h1 | keep-alive | 16 | 88,778 | 101,540 | 22.4 | 11.1 | −50% | 0.58 | 0.20 | 69,479, 44.4 |
| h1 | keep-alive | 64 | 93,190 | 97,221 | 23.0 | 15.8 | −31% | 0.98 | 0.77 | 70,879, 45.6 |
| h2c | close | 16 | 68,993 | 85,443 | 36.1 | 20.0 | −45% | 0.69 | 0.27 | 60,528, 45.8 |
| h2c | close | 64 | 84,150 | 86,633 | 42.5 | 37.2 | −13% | 1.22 | 0.88 | 62,572, 47.2 |
| h2c | p1 | 16 | 69,250 | 85,935 | 36.4 | 20.5 | −44% | 0.69 | 0.26 | 59,584, 44.1 |
| h2c | p1 | 64 | 85,124 | 88,288 | 42.8 | 35.1 | −18% | 1.23 | 0.88 | 62,418, 47.7 |
| h3 | close | 16 | 8,597 | 8,547 | 218.9 | 211.3 | −4% | 2.45 | 2.46 | 48,668, 20.5 |
| h3 | close | 64 | 8,211 | 8,195 | 223.9 | 215.8 | −4% | 9.26 | 9.47 | 49,062, 20.3 |
| h3 | p1 | 16 | 8,557 | 8,567 | 219.7 | 211.6 | −4% | 2.48 | 2.67 | 48,583, 20.5 |
| h3 | p1 | 64 | 8,143 | 8,233 | 225.8 | 217.1 | −4% | 9.43 | 8.95 | 48,896, 20.4 |

On macOS, h3 uses Network.framework's QUIC, which M20 can only shard per connection.

h3 needs `oha` built with `--features http3` (`.build/tools/oha-h3/bin/oha`, passed as
`OHA=`). Homebrew's oha 1.17 has no HTTP/3, and with it every h3 server fails with
"did not start".

### The #0192 regression and #0211

The first Mac run showed exp costing about 45% more CPU per request than `main` for
`Connection: close` and h2c, while keep-alive cost 20% less.

Bisecting each first-parent merge pinned all of it on #0192, which gave macOS one kqueue
loop per core. No later merge added or removed cost:

| binary | h1 close c=16 | h1 keep-alive c=16 | h2c p1 c=16 |
|---|---|---|---|
| main | 24,628 req/s, 47.5 µs | 90,291, 22.2 µs | 68,149, 36.4 µs |
| after #0192 | 24,559, 71.3 µs | 90,969, 17.8 µs | 73,818, 53.0 µs |
| full branch before #0211 | 24,411, 68.8 µs | 90,835, 18.1 µs | 73,466, 54.5 µs |

The cause (#0211) was round-robin accept over 12 loops. Each loop held one or two
connections and blocked in `kevent` between almost every event, costing about 8 µs of CPU
per extra context switch.

The fix: each kqueue loop now measures its own busy share. The acceptor keeps the accept
turn while its loop is under 75% busy, which packs connections onto busy loops and spills
to the next loop under load.

The `SharedKqueueLoops` trait (`--traits default,SharedKqueueLoops`) restores `main`'s two
shared kqueue threads if this ever regresses.

## yoyo (Linux, exp at 124faad; #0211 is macOS-only)

| proto | case | c | main req/s | exp req/s | main µs/req | exp µs/req | Δ CPU/req | nginx req/s, µs/req |
|---|---|---|---|---|---|---|---|---|
| h1 | close | 16 | 15,937 | 16,679 | 103.2 | 100.2 | −3% | 24,909, 46.4 |
| h1 | close | 64 | 15,393 | 15,701 | 114.6 | 114.7 | 0% | 24,271, 45.8 |
| h1 | keep-alive | 16 | 65,343 | 63,241 | 30.0 | 30.7 | +2% | 72,806, 18.8 |
| h1 | keep-alive | 64 | 58,305 | 65,518 | 36.6 | 31.8 | −13% | 90,161, 19.8 |
| h2c | close | 16 | 34,549 | 33,061 | 60.6 | 63.5 | +5% | — |
| h2c | close | 64 | 28,340 | 28,394 | 79.7 | 78.7 | −1% | — |
| h2c | p1 | 16 | 33,729 | 34,079 | 60.4 | 61.6 | +2% | — |
| h2c | p1 | 64 | 28,087 | 28,999 | 80.7 | 78.3 | −3% | — |
| h3 | close | 16 | 5,846 | 6,272 | 449.9 | 158.3 | −65% | 38,022, 41.3 |
| h3 | close | 64 | 6,793 | 5,095 | 419.6 | 195.6 | −53% | 43,593, 38.9 |
| h3 | p1 | 16 | 5,743 | 6,205 | 463.4 | 160.0 | −65% | 37,828, 41.3 |
| h3 | p1 | 64 | 6,904 | 5,140 | 419.2 | 193.8 | −54% | 41,848, 39.5 |
| h3, #0212 default | close | 16 | 5,775 | 11,965 | 449.0 | 207.0 | −54% | |
| h3, #0212 default | close | 64 | 6,928 | 10,279 | 419.4 | 253.5 | −40% | |
| h3, #0212 default | p1 | 16 | 5,894 | 11,918 | 441.4 | 200.7 | −55% | |
| h3, #0212 default | p1 | 64 | 6,858 | 10,290 | 412.5 | 246.9 | −40% | |

The nginx h2c column is left out: that nginx build runs h2c at about 400–1,400 req/s, a
configuration artifact rather than a result.

The ngtcp2 engine became its own executor thread (#0191) and was sharded (#0186). That cut
h3 CPU per request by 53–65%.

With one engine thread, which was the default before #0212, one core caps throughput, so h3
at c=64 lost 25% req/s against `main`. #0212 makes the default one engine per core.

The "#0212 default" rows are a separate interleaved run against `main`, with no
`engineThreads` set and load 2.1–2.9. They show 48–107% more req/s than `main` at 40–55%
less CPU per request. In the same run, h1 measured +4% to +18% req/s.

## Mac HTTP/3 on all cores (#0213–#0216, #0214; exp at ce3403e)

Network.framework's QUIC runs on about one core: 103% CPU at 9k req/s, even though every
connection has its own dispatch queue. Photon's ngtcp2 engine now runs on macOS too, built
with `--traits default,NGTCP2` and using Homebrew openssl@3.

macOS's `SO_REUSEPORT` does not spread UDP datagrams across sockets, so the engines share
the port another way (#0214):

- Shard 0 owns the unconnected socket and passes a new client's first Initial to an engine.
- That engine opens a UDP socket on the same port, connected to that client, and the kernel
  delivers the client's datagrams straight to it.

#0213, #0215 and #0216 cut the per-request work: one `sendmsg` per response, 2 tasks per
request, and specialized queues. Together they took about 40% off CPU per request.

Setup: 2 interleaved rounds, `CONTENTION=1 PROTO=h3`, oha with HTTP/3, load1 3.4–10.2.
Each cell is req/s, then server µs of CPU per request:

| | close c=16 | close c=64 | p1 c=16 | p1 c=64 |
|---|---|---|---|---|
| Network.framework | 9.2k, 201 | 9.1k, 201 | 9.2k, 202 | 9.1k, 200 |
| ngtcp2, 1 engine | 58.6k, 17 | 62.2k, 16 | 58.7k, 17 | 62.5k, 16 |
| ngtcp2, 2 engines | 96k, 20 | 107k, 18 | 90k, 22 | 107k, 18 |
| ngtcp2, 4 engines | 111k, 30 | 150k, 24 | 110k, 31 | 150k, 24 |
| ngtcp2, 8 engines | 110k, 35 | 141k, 36 | 107k, 41 | 140k, 35 |
| ngtcp2, 12 engines (default) | 105k, 48 | 130k, 40 | 104k, 47 | 131k, 40 |
| nginx, 1 worker | 45.5k, 22 | 46.4k, 22 | 44.8k, 22 | 45.9k, 22 |

How to read it:

- **Every row is steady-state.** oha reuses HTTP/3 connections even with
  `--disable-keepalive`, so these are requests on open connections, not handshakes.
- **Past 4 engines oha is the limit,** at about 5 cores.
- **Against nginx:** one engine beats nginx's single worker by 1.3× at lower CPU per
  request, and 4 engines reach 3.3× its req/s.
- **CPU per request rises with engine count.** #0217 packs connections onto busy engines,
  as #0211 did for the kqueue loops.

## Mac HTTP/3 after #0221–#0226

The Mac HTTP/3 record at the end of the ngtcp2 work (#0221 path-socket reuse, #0222
`packShortConnections`, #0223 session resumption, #0224 keep-alive engine jobs, #0225 shard 0
for steady new connections, #0226 allocation-free forwarding). Three release builds:

- **main** (2307f3f), default traits: Network.framework's QUIC, the only engine `main` has on
  macOS.
- **exp** (1489b04, after #0225), `--traits default,NGTCP2`: Photon's ngtcp2 engines, 12 (one
  per core), default `http3` settings.
- **branch** (#0226 on exp), same traits and settings.
- **nginx** 1.31.11 (Homebrew), one worker, HTTP/3 with session tickets.

Setup: `CONTENTION=1 PROTO=h3 H3CLIENT=sws-bench scripts/bench-servers.sh 7 1`, the branch's
release `sws-bench h3load` as the client for every server, loopback, M4 Pro (12 cores, 64 GB),
macOS 27.0. Two rounds, interleaved main / exp / branch / nginx; load1 3.3–9.2 at run ends.
`p1` is one request at a time on each of c keep-alive connections; `newconn` opens a new QUIC
connection (full TLS 1.3 handshake) per request; `resume` does the same with TLS session
resumption. Each cell is req/s (round 1 / round 2), then server µs of CPU per request (or per
connection, for newconn and resume). Raw TSVs: `M20-no-locks/mac-h3-final/`.

| case | main (Network.framework) | exp 1489b04 (ngtcp2) | branch #0226 (ngtcp2) | nginx |
|---|---|---|---|---|
| p1 c=16 | 8.4k / 8.4k, 227 / 221 | 128.6k / 129.0k, 22.9 / 22.8 | 129.7k / 130.5k, 22.7 / 22.5 | 38.3k / 38.4k, 26.0 / 26.0 |
| p1 c=64 | 8.0k / 8.0k, 235 / 227 | 147.8k / 146.8k, 20.3 / 20.5 | 147.8k / 147.2k, 20.4 / 20.5 | 37.2k / 37.5k, 26.6 / 26.5 |
| newconn c=16 | 708 / 698, 1962 / 1960 | 5.3k / 5.3k, 275 / 272 | 5.3k / 5.3k, 269 / 272 | 3.3k / 3.3k, 280 / 281 |
| newconn c=64 | 591 / 573, 2197 / 2231 | 6.9k / 6.9k, 320 / 321 | 7.1k / 7.5k, 318 / 316 | 2.7k / 2.7k, 324 / 324 |
| resume c=16 | 569 / 561, 2295 / 2306 | 5.5k / 5.5k, 256 / 258 | 5.5k / 5.5k, 258 / 256 | 2.9k / 3.0k, 301 / 293 |
| resume c=64 | 526 / 510, 2411 / 2456 | 7.4k / 7.8k, 297 / 292 | 7.2k / 7.0k, 296 / 297 | 2.7k / 2.8k, 320 / 311 |

Requests that took 900 ms or more (a lost first-flight datagram): main 4–8 per new-connection
run, exp 1 in one resume c=64 run, branch and nginx none.

How to read it:

- **Network.framework's QUIC is single-threaded.** It keeps about one core busy however many
  connections there are: 8k keep-alive req/s at 221–235 µs each, and about 2 ms of CPU per new
  connection (0.5–0.7k a second). It issues no session tickets, so `resume` is a full handshake
  too. Photon can only shard its state per connection (#0211); it cannot spread the QUIC work.
- **The ngtcp2 engines use all cores.** macOS does not spread one UDP port over several
  sockets, so shard 0 owns the listening socket and hands each new client to an engine, which
  opens a UDP socket on the same port *connected* to that client (#0214); the kernel then
  delivers that client's datagrams straight to the engine's own socket, and every engine runs
  on its own core with no shared lock (docs/PRIORITY.md). Engines are packed: new clients go to
  the first engine that is not busy, so light load runs on few engines (#0217, #0222).
- **Against nginx** (one worker): keep-alive 3.4× (c=16) and 3.9× (c=64) the requests a
  second at 13–23% less CPU per request; new connections 1.6× (c=16) and 2.6–2.8× (c=64) at
  the same or less CPU per connection (269–272 against 280; 316–318 against 324); resumed
  connections 1.9× and 2.6× at 6–14% less CPU (256–258 against 293–301; 296–297 against
  311–320).
- **#0226 against exp:** within noise on every case (newconn 269–272 / 316–318 µs against
  272–275 / 320–321; resume 256–258 / 296–297 against 256–258 / 292–297). Removing two
  allocations per handed-off connection on shard 0 (and their cross-thread frees) is below
  what this machine can resolve; it is a correctness-of-design change (no allocator traffic
  between engines), not a measurable speed-up.

The `http3` settings a user can tune (docs/guide/http3.md):

| key | default | what it does |
|---|---|---|
| `engine` | `ngtcp2` in builds with the `NGTCP2` trait, else `network` | QUIC implementation: `network` is Network.framework (one core), `ngtcp2` Photon's engines |
| `engineThreads` | `0` (one per core) | ngtcp2 engine threads per listener |
| `packEngines` | `true` | give new clients to as few engines as the load keeps busy; `false` spreads them by address hash |
| `burstEngines` | `3` | how many engines a burst of new clients fills before spreading further (shard 0 last) |
| `packShortConnections` | `true` | judge "busy" over 4 ms, not 1 ms, so short connections pack onto fewer engines: less CPU per connection; `false` gives 10–40% more new connections a second at 15–27% more CPU each |
| `reusePathSockets` | `true` | keep an ended client path's connected socket for the next new client (up to 32 per engine) instead of closing it |
