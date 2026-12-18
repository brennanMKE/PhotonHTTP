# Benchmarks

How PhotonHTTP compares with nginx, Caddy, Apache 2.4 and Vapor 4 and 5, on a Mac and on Linux. Every
number on this page was measured and recorded before this page was written. Each table names
its source and the date of the run. Nothing here is estimated or extrapolated.

The short version:

- **Mac, HTTP/3:** Photon's own QUIC engines (ngtcp2, one per core) serve 3.4–3.9× nginx's
  requests a second on open connections and 1.6–2.8× its new connections, at the same or less
  CPU for each.
- **Mac, HTTP/1.1 and HTTP/2:** Photon leads nginx, Apache and both Vapors on HTTP/1.1
  keep-alive and new connections, and nginx and Apache on cleartext HTTP/2. At 16 connections
  it uses a quarter to half of nginx's CPU per request.
- **Mac, Caddy:** Photon serves 1.6–3.0× Caddy 2.11.1's requests a second on HTTP/1.1, HTTP/2
  and reused HTTP/3 connections at 4–15× less CPU per request, and is ahead on HTTP/3
  handshakes at less than half Caddy's CPU. Caddy is ahead of nginx only on HTTP/3 handshakes.
- **Linux:** nginx is still ahead on HTTP/3 and on HTTP/1.1 new connections, and on a
  Raspberry Pi on keep-alive too. Photon is ahead of Apache and both Vapors on keep-alive.

All runs are on loopback with the load client on the same machine, so read them as relative,
not absolute. The Mac is the owner's workstation, and its load average during each run is
given with the run. Treat differences under 10% as noise.

## HTTP/1.1

### Mac: Photon, nginx, Apache, Vapor 5 and Vapor 4

Static files from disk, `oha` 1.17, 10 s × 3 runs, median, Mac mini M4 Pro. Requests a second.
Source: the HTTP/1.1 update of
[Why Apple's Network.framework is slow at HTTP/3 and QUIC on the server](https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510),
2026-12-15 (Photon after the `Connection: close` fix, #0174); the other servers from the same
gist and [compare-platforms.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/compare-platforms.md), 2026-12-03.

| Server | 14 B keep-alive c=16 | 14 B keep-alive c=64 | 100 KiB keep-alive c=16 | 626 B, new connection per request, c=16 |
|---|---:|---:|---:|---:|
| **Photon** | **91,404** | **95,480** | 38,232 | **25,201** |
| nginx 1.31.11 | 68,713 | 70,308 | 37,242 | 18,038 |
| Apache 2.4.72 (event MPM) | 58,621 | 61,698 | 33,950 | 5,544 (6,339 port errors) |
| Vapor 5.0.0-beta.5 | 37,980 | 48,696 | 25,572 | 2,985 (9,098 port errors) |
| Vapor 4.122.4 | 8,372 | 8,401 | 8,377 | 3,261 (16,209 port errors) |

- Photon serves small files 1.3–1.4× nginx, 1.6× Apache and 2–2.4× Vapor 5 on keep-alive, and
  ties nginx on the 100 KiB file.
- On new connections Photon is 1.4× nginx with no port errors. Every other server still runs
  the client out of ports in this test.

### Mac: CPU per request, after removing shared locks

![Removing shared locks cut Photon's CPU per request 38–50% on HTTP/1.1 and HTTP/2; Photon uses a quarter to half of nginx's](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p4-locks.png)

The M20 rule: no request, stream or connection waits on state another connection can hold
([PRIORITY.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/PRIORITY.md)). `CONTENTION=1 scripts/bench-servers.sh 7 1`, 3 interleaved
rounds, median; `µs/req` is the server's CPU time (user + system) per request. oha, not the
server, limits req/s here, so CPU per request is the better measure. Load average 4–18.
Source: [M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md), Mac section (exp at 9ff1d03),
2026-12-15. What the rule means and what it changed: [No shared locks](https://photon-http.sstools.co/docs/no-shared-locks.md).

| Case | Photon req/s | Photon µs/req | nginx req/s | nginx µs/req |
|---|---:|---:|---:|---:|
| HTTP/1.1 new connection per request, c=16 | 25,825 | 29.4 | 18,172 | 127.7 |
| HTTP/1.1 new connection per request, c=64 | 26,224 | 28.6 | 18,606 | 121.5 |
| HTTP/1.1 keep-alive, c=16 | 101,540 | 11.1 | 69,479 | 44.4 |
| HTTP/1.1 keep-alive, c=64 | 97,221 | 15.8 | 70,879 | 45.6 |

## HTTP/2

### Mac: cleartext HTTP/2 against nginx

Same M20 run as above (h2c with prior knowledge, `p1` = one stream per connection). Source:
[M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md), Mac section, 2026-12-15.

| Case | Photon req/s | Photon µs/req | nginx req/s | nginx µs/req |
|---|---:|---:|---:|---:|
| h2c, new connection per request, c=16 | 85,443 | 20.0 | 60,528 | 45.8 |
| h2c, new connection per request, c=64 | 86,633 | 37.2 | 62,572 | 47.2 |
| h2c p1, c=16 | 85,935 | 20.5 | 59,584 | 44.1 |
| h2c p1, c=64 | 88,288 | 35.1 | 62,418 | 47.7 |

### Mac: Photon, nginx and Apache

h2c, `oha` 1.17 with `--http-version 2`, 10 s × 3 runs, median; the last column keeps 8
requests in flight on each of 16 connections. On Linux nginx with `sendfile on` stalls about
40 ms on every small HTTP/2 response, so it is shown both ways. Neither Vapor serves HTTP/2
without TLS. Requests a second. Source: [compare-protocols.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/compare-protocols.md)
and the [architecture write-up](https://gist.github.com/brennanMKE/095e54b39c0250a46e0923aa322b72f0),
2026-12-03 (before the M20 work).

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16 × 8 streams |
|---|---:|---:|---:|---:|---:|
| **Photon** | **60.4k** | **78.8k** | 59.0k | **30.6k** | **305.9k** |
| nginx | 57.3k | 60.7k | 47.2k | 12.9k | 68.5k |
| nginx, sendfile off | 56.0k | 73.4k | **69.9k** | 27.8k | 73.7k |
| Apache | 48.6k | 47.8k | 47.8k | 26.5k | 59.7k |

## HTTP/3 on the Mac

![Photon's own QUIC engines serve 147.5k HTTP/3 requests a second against nginx's 37.4k, and 7.3k new connections a second against 2.7k](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p1-hero.png)

On macOS Photon has two QUIC implementations ([HTTP/3](https://photon-http.sstools.co/docs/http3.md)). Network.framework's QUIC is
the default build's and runs on about one core. Photon's ngtcp2 engines are opt-in with the
`NGTCP2` package trait (`swift build --traits default,NGTCP2`, OpenSSL 3.5 from Homebrew's
`openssl@3`) and run one engine per core, each with a connected UDP socket per client. How
the engines work and how they got here: [One QUIC engine per core](https://photon-http.sstools.co/docs/quic-engines.md).

`CONTENTION=1 PROTO=h3 H3CLIENT=sws-bench scripts/bench-servers.sh 7 1`, with
`sws-bench h3load` (an ngtcp2 client) for every server, loopback, Mac mini M4 Pro (12 cores,
64 GB), macOS 27.0. Two interleaved rounds; load average 3.3–9.2. `p1` is one request at a
time on each of c keep-alive connections; `newconn` opens a new QUIC connection (full TLS 1.3
handshake) per request; `resume` does the same with TLS session resumption. Each cell is
req/s (round 1 / round 2), then server µs of CPU per request (or per connection). nginx 1.31.11
runs one worker, as nginx's QUIC needs on macOS, with session tickets. Source:
[M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md), "Mac HTTP/3 after #0221–#0226" (raw TSVs in
[M20-no-locks/mac-h3-final](https://github.com/brennanMKE/PhotonHTTP/tree/main/docs/benchmarks/M20-no-locks/mac-h3-final)) and
[PhotonHTTP is now faster than nginx at HTTP/3 on the Mac](https://gist.github.com/brennanMKE/adf04fb39542f7db798b1a9ecc54291f),
2026-12-16.

| Case | Photon, Network.framework (default build) | **Photon, ngtcp2 engines** (#0226) | nginx 1.31.11 |
|---|---|---|---|
| p1 c=16 | 8.4k / 8.4k, 227 / 221 | **129.7k / 130.5k, 22.7 / 22.5** | 38.3k / 38.4k, 26.0 / 26.0 |
| p1 c=64 | 8.0k / 8.0k, 235 / 227 | **147.8k / 147.2k, 20.4 / 20.5** | 37.2k / 37.5k, 26.6 / 26.5 |
| newconn c=16 | 708 / 698, 1962 / 1960 | **5.3k / 5.3k, 269 / 272** | 3.3k / 3.3k, 280 / 281 |
| newconn c=64 | 591 / 573, 2197 / 2231 | **7.1k / 7.5k, 318 / 316** | 2.7k / 2.7k, 324 / 324 |
| resume c=16 | 569 / 561, 2295 / 2306 | **5.5k / 5.5k, 258 / 256** | 2.9k / 3.0k, 301 / 293 |
| resume c=64 | 526 / 510, 2411 / 2456 | **7.2k / 7.0k, 296 / 297** | 2.7k / 2.8k, 320 / 311 |

- Against nginx: 3.4× (c=16) and 3.9× (c=64) the requests on open connections at 13–23% less
  CPU per request; 1.6× and 2.6–2.8× the new connections at the same or less CPU per
  handshake; 1.9× and 2.6× the resumed connections at 6–14% less CPU.
- Requests that waited 900 ms or more for a lost first datagram: 4–8 per new-connection run on
  Network.framework, none on the ngtcp2 engines or on nginx.
- Network.framework issues no session tickets, so its `resume` rows are full handshakes.

![Server CPU per request and per connection: Photon below or level with nginx in all six cases](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p2-cpu.png)

### Engines and cores

How the engine count changes throughput, oha with HTTP/3 (steady-state requests on open
connections: oha reuses QUIC connections even with `--disable-keepalive`). Each cell is
req/s, then server µs of CPU per request; load average 3.4–10.2. Past 4 engines oha, at about
5 cores, is the limit. Source: [M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md), "Mac HTTP/3 on
all cores" (exp at ce3403e), 2026-12-16.

| | close c=16 | close c=64 | p1 c=16 | p1 c=64 |
|---|---|---|---|---|
| Network.framework | 9.2k, 201 | 9.1k, 201 | 9.2k, 202 | 9.1k, 200 |
| ngtcp2, 1 engine | 58.6k, 17 | 62.2k, 16 | 58.7k, 17 | 62.5k, 16 |
| ngtcp2, 4 engines | 111k, 30 | 150k, 24 | 110k, 31 | 150k, 24 |
| ngtcp2, 12 engines | 105k, 48 | 130k, 40 | 104k, 47 | 131k, 40 |
| nginx, 1 worker | 45.5k, 22 | 46.4k, 22 | 44.8k, 22 | 45.9k, 22 |

Later work (#0217–#0225: engine packing, path-socket reuse, fewer engine jobs per request)
brought the 12-engine default down to the 20–23 µs per request in the table above.

![CPU per request falls from 227 µs on Network.framework to 20.4 µs; new connections rise from 582 a second to 7.3k with no stalls](https://photon-http.sstools.co/images/photon-beats-nginx-h3.p3-journey.png)

### Against Vapor 5

Vapor 5.0.0-beta.5 (SwiftNIO QUIC, `UnstableHTTP3` trait) was last measured on 2026-12-15, with
oha, 10 s × 3 runs, median, load average 4–6. That run predates engines on every core
(#0214): Photon's ngtcp2 column is **one** engine thread. Requests a second. Source: the
2026-12-15 update of
[the Network.framework write-up](https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510).

| Server, QUIC stack | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16 × 8 streams |
|---|---:|---:|---:|---:|---:|
| Photon, Network.framework | 8,419 | 7,905 | 8,297 | 2,074 | 9,487 |
| Photon, ngtcp2, 1 engine | 30,977 | 33,877 | 31,422 | 2,009 | 69,446 |
| Vapor 5.0.0-beta.5, SwiftNIO QUIC | 11,014 | 11,157 | 11,625 | 2,056 | 12,351 |
| nginx 1.31.11, 1 worker | 40,316 | 34,370 | 45,634 | 2,989 | 73,972 |

Apache 2.4 and Vapor 4 have no HTTP/3.

### HTTP/3 settings

The numbers above use the default `http3` settings of a build with the `NGTCP2` trait. Each key
is described in [HTTP/3](https://photon-http.sstools.co/docs/http3.md) and in the
[config reference](https://photon-http.sstools.co/docs/running-on-a-mac.md#tls-http2-and-http3).

| Key | Default | What it does |
|---|---|---|
| `engine` | `ngtcp2` in builds with the `NGTCP2` trait (and on Linux), else `network` | `network` is Network.framework (one core); `ngtcp2` is Photon's engines |
| `engineThreads` | `0` (one per core) | ngtcp2 engine threads per listener |
| `packEngines` | `true` | Send new clients to as few engines as the load keeps busy; `false` spreads them by address |
| `burstEngines` | `3` | How many engines a burst of new clients fills before spreading further |
| `packShortConnections` | `true` | Judge "busy" over 4 ms, so short connections pack onto fewer engines: less CPU per connection; `false` gives 10–40% more new connections a second at 15–27% more CPU each |
| `reusePathSockets` | `true` | Keep an ended client's connected socket for the next new client (up to 32 per engine) instead of closing it |

## Linux

Linux has no Network.framework: HTTP/3 always runs on ngtcp2 over the system OpenSSL 3.5, with
one engine per core and `SO_REUSEPORT` sockets. **nginx still leads on Linux** for HTTP/3 and
for HTTP/1.1 new connections, and on the Raspberry Pi for keep-alive as well.

### Raspberry Pi 5: Photon against nginx

`CONTENTION=1 scripts/bench-servers.sh 7 1`, Raspberry Pi 5 (4 cores, aarch64), oha on the same
4 cores, load average 3–6 (2.1–2.9 for the HTTP/3 rows). Each cell is req/s, then server µs of
CPU per request. nginx 1.26.3. Source: [M20-no-locks.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/M20-no-locks.md), yoyo
section (exp at 124faad, HTTP/3 with #0212's one-engine-per-core default), 2026-12-15.

| Case | Photon | nginx |
|---|---|---|
| HTTP/1.1 new connection per request, c=16 | 16,679, 100.2 | 24,909, 46.4 |
| HTTP/1.1 new connection per request, c=64 | 15,701, 114.7 | 24,271, 45.8 |
| HTTP/1.1 keep-alive, c=16 | 63,241, 30.7 | 72,806, 18.8 |
| HTTP/1.1 keep-alive, c=64 | 65,518, 31.8 | 90,161, 19.8 |
| HTTP/3 (oha, connections reused), c=16 | 11,965, 207.0 | 38,022, 41.3 |
| HTTP/3 (oha, connections reused), c=64 | 10,279, 253.5 | 43,593, 38.9 |

nginx's h2c numbers from that build are a configuration artifact (400–1,400 req/s), so HTTP/2
is not compared in this run. In the same run `main` served 5,775 and 6,928 HTTP/3 requests a
second (c=16, c=64) at 419–449 µs of CPU per request: one engine per core (#0212) took Photon's
Pi HTTP/3 from about 6k to 12k requests a second at 40–55% less CPU per request, with nginx
still about 3.5× ahead. Linux HTTP/3 gets the same per-core treatment as the Mac next.

### Raspberry Pi 5: Photon, nginx, Apache, Vapor 5 and Vapor 4

HTTP/1.1, static files, `oha` 1.17, 10 s × 3 runs, median. Load average 3.9–11. Requests a
second. Source: the 2026-12-15 HTTP/1.1 update of
[the Network.framework write-up](https://gist.github.com/brennanMKE/fe5a692546bc7af8f2f7b11d85857510)
(Photon's new-connection number there came from a same-core executor change that had not
merged, which the write-up calls a regression being fixed; the M20 table above is later).

| Server | 14 B keep-alive c=16 | 14 B keep-alive c=64 | 100 KiB keep-alive c=16 | 626 B, new connection per request, c=16 |
|---|---:|---:|---:|---:|
| Photon | 65,992 | 53,528 | 20,925 | 5,669 |
| **nginx 1.26.3** | **75,306** | **95,291** | **26,897** | **22,647** |
| Apache 2.4.71 (event MPM) | 29,517 | 30,494 | 16,769 | 12,855 |
| Vapor 5.0.0-beta.5 | 7,956 | 8,110 | 3,077 | 3,257 |
| Vapor 4.122.4 | 4,028 | 4,080 | 2,604 | 2,687 |

### DigitalOcean droplet (1 vCPU): five servers

HTTP/1.1, 14 B file unless noted, `oha` 1.17 sharing the single vCPU, 10 s × 3 runs, median,
Ubuntu 24.04. Requests a second. Source: [compare-platforms.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/compare-platforms.md)
and the [architecture write-up](https://gist.github.com/brennanMKE/095e54b39c0250a46e0923aa322b72f0),
2026-12-03 (before the M20 work).

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 626 B new conn c=16 |
|---|---:|---:|---:|---:|---:|
| **Photon** | **37.0k** | **33.6k** | **33.7k** | **18.3k** | 7.2k |
| nginx | 30.2k | 29.4k | 27.9k | 16.5k | **11.6k** |
| Apache | 12.5k | 12.8k | 15.5k | 10.5k | 6.2k |
| Vapor 5 | 4.2k | 4.2k | 4.2k | 3.4k | 2.3k |
| Vapor 4 | 2.3k | 2.6k | 2.3k | 2.0k | 2.0k |

HTTP/2 and HTTP/3 on Linux, from the same 2026-12-03 runs
([compare-protocols.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/compare-protocols.md)): on the Pi nginx (sendfile off) is
3.4× Photon's HTTP/2 on small files (61k against 18k); on the droplet they are even (about
21k), and Photon leads with 8 streams per connection (41.5k against 27.8k). Those runs predate
the HTTP/3 engine work: nginx's HTTP/3 was 6.5× Photon's on the Pi and 2.2× on the droplet.

## Caddy

[Caddy](https://caddyserver.com) 2.11.1 (Homebrew) against Photon and nginx 1.31.11 on the Mac,
all three protocols, with the contention cases: `CONTENTION=1 SERVERS="photon nginx caddy"
scripts/bench-servers.sh 7 3`, small file (14 bytes), 7 s × 3 runs interleaved, median.
HTTP/1.1 and HTTP/2 use `oha` 1.17; HTTP/3 uses `sws-bench h3load`. Photon is the exp build at
8ce9e8e with `--traits default,NGTCP2` and `"http3": {"engine": "ngtcp2"}`. Each cell is
requests (or new connections) a second, then server µs of CPU per request. Source:
[caddy-mac](https://github.com/brennanMKE/PhotonHTTP/tree/main/docs/benchmarks/caddy-mac), 2026-12-16.

**Load:** a virtual machine was using 2–3 of the 12 cores during these runs, so the load
average was 3.6–16.5. That costs all three servers alike, so the ranking holds, but every
number is lower than on an idle Mac (compare Photon's 147.5k HTTP/3 requests a second at c=64
above).

Caddy runs with its admin API, config persistence and automatic HTTPS off, `file_server` on the
same folder, bound to 127.0.0.1, with no access log. For HTTP/3 it uses the same test
certificate as the others; for HTTP/2 it is set to `protocols h1 h2c`. Go's runtime uses every
core. Nothing else is tuned.

| Case | Photon | nginx | Caddy |
|---|---|---|---|
| HTTP/1.1 keep-alive, c=16 | **86,473**, 11.0 | 60,154, 51.8 | 44,997, 169.3 |
| HTTP/1.1 keep-alive, c=64 | **87,215**, 17.2 | 62,645, 51.0 | 48,275, 163.7 |
| HTTP/1.1 new connection per request, c=16 | **23,914**, 35.5 | 17,900, 140.1 | 9,687, 152.9 (2,285 client errors) |
| HTTP/1.1 new connection per request, c=64 | **24,946**, 29.3 | 17,142, 146.2 | 8,233, 160.5 (3,160 client errors) |
| HTTP/2 cleartext, 1 stream per connection, c=16 | **72,824**, 26.6 | 49,337, 54.7 | 39,622, 180.9 |
| HTTP/2 cleartext, 1 stream per connection, c=64 | **70,852**, 43.8 | 50,665, 54.5 | 42,996, 179.0 |
| HTTP/3, connections reused, c=16 | **90,813**, 29.0 | 38,538, 25.8 | 33,776, 184.6 |
| HTTP/3, connections reused, c=64 | **99,695**, 29.2 | 33,723, 29.4 | 33,244, 173.7 |
| HTTP/3, new connection per request, c=16 | **4,854**, 324.6 | 2,952, 317.0 | 4,503, 842.3 (44 slow) |
| HTTP/3, new connection per request, c=64 | **6,173**, 419.6 | 2,497, 370.7 | 3,471, 1,033.1 (236 slow) |
| HTTP/3, resumed TLS session, c=16 | **4,273**, 353.1 | 2,551, 354.5 | 3,951, 745.8 (41 slow) |
| HTTP/3, resumed TLS session, c=64 | **6,411**, 377.0 | 2,662, 351.6 | 3,727, 803.5 (278 slow) |

"Slow" counts requests that took 900 ms or more (a lost first datagram and its retransmit);
Photon and nginx had none. The run's HTTP/2 "new connection per request" rows are left out:
they match the 1-stream rows within 4%, so oha 1.17 was not opening a connection per request
over HTTP/2.

- Photon serves 1.6–3.0× Caddy's requests a second in every case except HTTP/3 new connections
  and resumption at c=16, where it is 8% ahead. Caddy uses 4–15× Photon's CPU per request on
  open connections and 2.1–2.6× on HTTP/3 handshakes.
- Caddy is ahead of nginx on HTTP/3 handshakes (1.4–1.55× the rate at 2.1–2.8× the CPU), level
  with it on reused HTTP/3 connections at c=64, and behind it everywhere else. With a new
  HTTP/1.1 connection per request Caddy served about half of nginx's rate and the load client reported thousands of errors.
- Memory: Photon stayed at 13–40 MB and nginx at 18–67 MB. Caddy used 66–88 MB on reused
  connections, but under HTTP/3 new connections it grew to 4.6 GB at c=16, 9.3 GB at c=64 and
  16.1 GB by the end of the resumption runs (resident memory after each case, one process).

## Method

| | |
|---|---|
| Mac | Mac mini, Apple M4 Pro, 12 cores, 64 GB, macOS 27.0. The owner's workstation: each run's load average is given above |
| Raspberry Pi 5 | 4 × Cortex-A76, aarch64, Debian 13 (host name yoyo) |
| Droplet | DigitalOcean, 1 vCPU, 458 MB, Ubuntu 24.04 |
| HTTP/1.1 and HTTP/2 client | [oha](https://github.com/hatoo/oha) 1.17.0 on the same machine |
| HTTP/3 client | oha 1.17 built with `--features http3` (steady state only: it reuses QUIC connections), and `sws-bench h3load`, Photon's ngtcp2 load client, for new connections and resumption |
| Servers | nginx 1.31.9–1.31.11 (Mac, Homebrew), 1.26.3 (Pi); Caddy 2.11.1 (Mac, Homebrew); Apache 2.4.71–2.4.72, event MPM; Vapor 4.122.4 and 5.0.0-beta.5, production environment, FileMiddleware |
| Files | `hello.txt` (14 bytes), `index.html` (626 bytes), `large.bin` (100 KiB), served from disk by every server |
| Dates | 2026-12-03 (five servers, three machines), 2026-12-15 (HTTP/1.1 update, M20 Mac and Pi), 2026-12-16 (Mac HTTP/3, Caddy) |

- Every server binds 127.0.0.1 and logs no requests. nginx and Apache have their keep-alive
  request limits lifted; nothing else is tuned.
- Servers run interleaved, and every case is repeated (3 runs, or 2 interleaved rounds for the
  Mac HTTP/3 table); the median run by req/s is reported.
- Server CPU is the process's (or, for nginx and Apache, all its workers') user + system time
  during the run divided by the requests or connections served.

To reproduce, build each server, then run `scripts/bench-servers.sh` with their paths in the
environment (the script's header lists every variable):

```bash
swift build -c release -j 2 --product photon
SERVERS="photon nginx apache" PHOTON=.build/release/photon NGINX=$(command -v nginx) \
  APACHE=$(command -v httpd) OHA=$(command -v oha) \
  scripts/guarded.sh -t 2400 -- scripts/bench-servers.sh 10 3 > h1.tsv
python3 scripts/bench-servers-report.py "Mac=h1.tsv" > h1.md    # medians as markdown tables

# Mac HTTP/3 with Photon's engines: an NGTCP2 build of photon and sws-bench
swift build -c release -j 2 --traits default,NGTCP2 --product photon
swift build -c release -j 2 --traits default,NGTCP2 --product sws-bench
CONTENTION=1 PROTO=h3 H3CLIENT=sws-bench SERVERS="photon nginx" \
  SWSBENCH=.build/release/sws-bench PHOTON=.build/release/photon IDENTITY=certs \
  NGINX=$(command -v nginx) scripts/guarded.sh -t 2400 -- scripts/bench-servers.sh 7 1 > h3.tsv
```

`IDENTITY` is a folder with `cert.pem`, `key.pem` and `server.p12` from
`scripts/make-test-identity.sh`. Run on an idle machine, record the load average with every
result, and read [benchmarks/README.md](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/README.md) for the recording rules. All
records are in [docs/benchmarks](https://github.com/brennanMKE/PhotonHTTP/blob/main/docs/benchmarks/README.md).
