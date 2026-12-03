# Photon vs Vapor 4, Vapor 5, nginx and Apache on three machines

2026-12-03, Photon at ecc21bf (after #0169). Produced by `scripts/bench-servers.sh` on each
machine and `scripts/bench-servers-report.py`; the raw medians are in `compare-platforms/*.tsv`.

## Summary

- **Mac mini (M4 Pro):** Photon is fastest at keep-alive on small files (89–96k req/s vs nginx
  58–72k, Apache 56–62k) and ties nginx on the 100 KiB file. On new connections nginx is 2.3×
  Photon, because Photon leaves the client side in TIME_WAIT and the client runs out of ports
  (#0174).
- **Raspberry Pi 5:** nginx is 1.4–3× Photon on every case (about 2× on small files), and Photon's p99 is 4.7 ms vs
  nginx's 0.66 ms. Photon uses 2.4× nginx's CPU per request and context-switches about once per
  request (#0173). Photon is still 5–10× Vapor 4 and 5.
- **DigitalOcean droplet (1 vCPU, 458 MB):** Photon is fastest at keep-alive (34–37k vs nginx
  28–30k); nginx leads on new connections (11.6k vs 7.2k).
- **Vapor:** Vapor 5 is up to 6× Vapor 4 on files (1.1–2× on Linux), and both trail Photon,
  nginx and Apache on Linux by 4–16× (Vapor 4's FileMiddleware is about 8k req/s on the Mac at any concurrency).
- **Memory:** Photon is one process; 14.6 MB on the Mac, 31–37 MB on Linux, where its binary
  carries the Swift runtime and OpenSSL 3.5 statically. nginx and Apache figures are sums over
  their processes (see below).

## Method

- Every server serves the same folder from disk over HTTP/1.1 on 127.0.0.1: `hello.txt`
  (14 bytes), `index.html` (626 bytes, `Root/Public/index.html`) and `large.bin` (100 KiB). Bodies
  are checked to be identical on every server before load starts.
- Cases: keep-alive at c=16 and c=64 (14 B), c=16 (626 B and 100 KiB), and a new connection per
  request (`--disable-keepalive`) at c=16 (626 B). 10 s per run, 3 runs per case, servers
  interleaved; the median run by req/s is reported. Load comes from oha 1.17.0 on the same
  machine.
- **Photon:** the shipped `photon` binary with `{"root", "host", "port"}` only (defaults: no
  access log, HTTP/2 sniffing on). Mac: native release build. Pi: native release build. Droplet:
  the production binary at ecc21bf (`scripts/linux/build-ubuntu.sh x86_64`).
- **Vapor 4.122.4 / 5.0.0-beta.5:** `Benchmarks/vapor4`, `Benchmarks/vapor5` in static mode
  (FileMiddleware only, production environment, log level error). Mac and Pi: native release
  builds. Droplet: cross-compiled on the Mac with the Ubuntu 24.04 Swift SDK
  (`--build-system native --static-swift-stdlib`; the swiftbuild backend fails on SwiftNIO 2.105.3's
  `_NIOFileSystem` with MemberImportVisibility).
- **nginx / Apache:** the platform's packages (Homebrew on the Mac, Debian 13 on the Pi, Ubuntu
  24.04 on the droplet), run as the user with their own config: `worker_processes auto`, access
  log off, sendfile on (nginx); event MPM defaults, `EnableSendfile On` (Apache). Only their
  keep-alive request limits are lifted (`keepalive_requests`, `MaxKeepAliveRequests 0`), since
  oha would otherwise reconnect every 1,000 / 100 requests. Their services were installed
  disabled and never ran on ports 80/443.
- RSS is read after each case; for nginx and Apache it is the sum over the master and worker
  processes, which counts shared pages once per process and so overstates them.

## Caveats

- Load generator and server share the machine, so these are loopback numbers, not network
  throughput. On the droplet both share its single vCPU, and the production Photon (serving
  swift.sstools.co, little traffic) kept running.
- The Pi (yoyo) runs other services; several 100 KiB cases there varied by more than 10%.
- The Mac new-connection case is limited by client ports for every server except nginx
  (#0174); Linux hides this on loopback (`tcp_tw_reuse=2`).
- Versions of nginx and Apache differ per platform (packaged versions).

## Mac mini

- Machine: arm64 | Apple M4 Pro | 12 cores | 64 GB | macOS 27.0
- Versions: nginx 1.31.9 | apache 2.4.71 | oha 1.17.0
- Load average before / after: 1.58 3.07 5.93 / 2.27 3.88 6.38
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 626 B new conn c=16 | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | **89,225** | **96,334** | **91,554** | 38,480 | 8,044 | 14.6 |
| Vapor 4 | 8,024 | 8,305 | 8,289 | 8,294 | 3,287 | 22.6 |
| Vapor 5 | 38,013 | 48,515 | 37,678 | 25,658 | 2,938 | 29.8 |
| nginx | 58,051 | 71,581 | 70,496 | **39,160** | **18,159** | 57.5 (13 procs) |
| Apache | 59,257 | 61,957 | 55,877 | 34,217 | 5,725 | 26.8 (6 procs) |

Latency p50 / p99 in ms, 14 B c=16 and 626 B new conn c=16:

| Server | 14 B c=16 p50 | p99 | p99.9 | new conn p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 0.171 | 0.689 | 0.772 | 0.648 | 1.383 | 5.544 |
| Vapor 4 | 1.984 | 2.846 | 3.316 | 2.061 | 3.207 | 16.885 |
| Vapor 5 | 0.387 | 1.033 | 2.122 | 0.931 | 2.144 | 101.368 |
| nginx | 0.354 | 0.550 | 0.594 | 0.838 | 1.050 | 5.770 |
| Apache | 0.254 | 0.575 | 1.102 | 0.862 | 1.894 | 7.895 |

Spread over 10% between runs: nginx 14 B c=16 (26%).

## Raspberry Pi 5 (yoyo)

- Machine: aarch64 | Cortex-A76 | 4 cores | 15.8 GB | Debian GNU/Linux 13 (trixie)
- Versions: nginx 1.26.3 | apache 2.4.71 | oha 1.17.0
- Load average before / after: 0.76, 2.71, 3.03 / 9.18, 9.62, 7.71
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 626 B new conn c=16 | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 42,503 | 46,937 | 46,676 | 22,385 | 9,004 | 37.3 |
| Vapor 4 | 4,234 | 4,334 | 4,201 | 2,774 | 2,790 | 39.9 |
| Vapor 5 | 8,135 | 8,242 | 7,883 | 3,130 | 3,474 | 39.0 |
| nginx | **86,973** | **103,389** | **81,011** | **30,995** | **26,641** | 28.2 (5 procs) |
| Apache | 31,322 | 32,998 | 35,308 | 17,461 | 14,220 | 55.8 (8 procs) |

Latency p50 / p99 in ms, 14 B c=16 and 626 B new conn c=16:

| Server | 14 B c=16 p50 | p99 | p99.9 | new conn p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 0.193 | 4.700 | 7.481 | 1.254 | 7.444 | 11.283 |
| Vapor 4 | 3.492 | 8.767 | 12.355 | 5.349 | 12.923 | 17.642 |
| Vapor 5 | 1.717 | 6.209 | 9.390 | 4.250 | 11.215 | 15.835 |
| nginx | 0.165 | 0.658 | 1.709 | 0.515 | 1.932 | 4.468 |
| Apache | 0.391 | 1.927 | 3.283 | 0.983 | 3.235 | 5.876 |

Spread over 10% between runs: Photon 14 B c=16 (11%), nginx 14 B c=16 (13%), Photon 100 KiB c=16 (27%), nginx 100 KiB c=16 (15%), Apache 100 KiB c=16 (54%).

## DigitalOcean droplet (photon-1)

- Machine: x86_64 | DO-Regular | 1 cores | 0.4 GB | Ubuntu 24.04.5 LTS
- Versions: nginx 1.24.0 (Ubuntu) | apache 2.4.58 | oha 1.17.0
- Load average before / after: 0.34, 0.16, 0.06 / 2.75, 2.54, 1.73
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 626 B new conn c=16 | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | **36,976** | **33,559** | **33,729** | **18,308** | 7,202 | 31.5 |
| Vapor 4 | 2,321 | 2,625 | 2,280 | 2,031 | 2,042 | 31.9 |
| Vapor 5 | 4,212 | 4,226 | 4,150 | 3,350 | 2,295 | 34.5 |
| nginx | 30,151 | 29,442 | 27,872 | 16,545 | **11,630** | 10.7 (2 procs) |
| Apache | 12,464 | 12,810 | 15,501 | 10,519 | 6,174 | 26.8 (5 procs) |

Latency p50 / p99 in ms, 14 B c=16 and 626 B new conn c=16:

| Server | 14 B c=16 p50 | p99 | p99.9 | new conn p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 0.410 | 0.876 | 1.430 | 2.190 | 3.441 | 4.008 |
| Vapor 4 | 6.576 | 12.065 | 13.569 | 7.673 | 13.174 | 15.560 |
| Vapor 5 | 3.744 | 5.970 | 6.879 | 6.838 | 11.766 | 13.968 |
| nginx | 0.490 | 1.077 | 1.322 | 1.291 | 2.224 | 2.642 |
| Apache | 1.196 | 3.297 | 4.636 | 2.587 | 4.429 | 5.577 |

Spread over 10% between runs: Photon 14 B c=16 (13%), Vapor 4 14 B c=64 (18%), nginx 626 B c=16 (12%), Apache 626 B c=16 (12%), Vapor 4 100 KiB c=16 (11%), Vapor 5 100 KiB c=16 (13%), Apache 100 KiB c=16 (15%), Vapor 5 626 B new conn c=16 (13%).

