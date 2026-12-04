# HTTP/2 and HTTP/3: Photon vs nginx, Apache and Vapor 5 on three machines

2026-12-03, Photon at ecc21bf (the same binaries as [compare-platforms.md](compare-platforms.md),
which covers HTTP/1.1). Produced by `scripts/bench-servers.sh` with `PROTO=h2c` and `PROTO=h3`
and `scripts/bench-servers-report.py`; the raw medians are in `compare-protocols/*.tsv`.

## Summary

**HTTP/2 without TLS** (h2c, prior knowledge; Photon, nginx, Apache — neither Vapor serves it):
- **Mac mini:** Photon leads every case but one: 60k req/s on small files vs nginx 56–57k and
  Apache 49k; 30.6k on the 100 KiB file vs nginx 12.9k (sendfile on) / 27.8k (off). With 8
  streams per connection Photon reaches 306k req/s, 4× nginx.
- **Raspberry Pi 5:** nginx (sendfile off) is 3.4× Photon on small files (61k vs 18k), and nginx
  with sendfile on is 3.4× Photon at 100 KiB (17.6k vs 5.2k). Photon's HTTP/2 here is less than half its
  own HTTP/1.1 (42.5k) — #0175.
- **Droplet (1 vCPU):** Photon and nginx (sendfile off) are even on small files (about 21k);
  Photon leads with 8 streams (41k vs 28k). Apache is 8k.
- **nginx on Linux with `sendfile on`** (the config used for HTTP/1.1, and Ubuntu's default)
  stalls about 40 ms on every small HTTP/2 response: 360–390 req/s at c=16, p50 41–44 ms. With
  `sendfile off` it is normal, but its 100 KiB case drops (Pi 17.6k → 11.2k). Both are shown.

**HTTP/3** (Photon, nginx, Vapor 5 — Apache and Vapor 4 have none):
- **nginx is far ahead on every machine.** Mac mini: nginx 44.9k req/s on small files, Vapor 5
  11.6k, Photon 8.3k; with 8 streams per connection nginx 74k, Photon 9.4k. Photon's rate
  barely moves with concurrency (7.9k–9.4k from c=16 to 128 in flight), and Vapor 5 beats it on
  the Mac, so the bottleneck is not Linux-only — #0176.
- **Linux:** nginx serves 38.6k req/s on small files on the Pi vs Photon 5.9k and Vapor 5
  1.7k; on the droplet 17.2k vs 7.7k and 1.6k. With 8 streams per connection nginx
  reaches 99k on the Pi, Photon 7.9k.
- **Photon's 100 KiB case on the Pi is 367 req/s with a 221 ms p99** (nginx 2,220, Vapor 5 579) — #0176.

**Memory** (RSS after each case; for nginx and Apache, summed over their processes): Photon
14–28 MB on the Mac over HTTP/2 (15 MB over HTTP/1.1), 22–45 MB on Linux over HTTP/2 and
34–68 MB over HTTP/3 (27–54 MB on the Mac). nginx 11–61 MB; Apache 39–201 MB over HTTP/2; Vapor 5 30–64 MB over HTTP/3.

## Method

Everything in [compare-platforms.md § Method](compare-platforms.md#method) applies (same files,
same servers, loopback, oha on the same machine, 10 s × 3 runs, servers interleaved, median).
Differences:

- **Cases:** keep-alive only, one stream per connection at c=16 and c=64 (14 B), c=16 (626 B,
  100 KiB), and 8 parallel streams on each of 16 connections (`oha -p 8`, 128 in flight, 14 B).
  oha cannot open a new connection per request over HTTP/2, so that case is gone.
- **Bodies are checked before load:** byte for byte with `curl --http2-prior-knowledge` (which
  also fails if the reply is not HTTP/2), and for HTTP/3 with a one-request oha run that must
  return 200 with the right size.
- **h2c:** Photon `"http2": {"cleartext": true}`; nginx `http2 on` (1.25.1+) or `listen … http2`
  (1.24) on the cleartext listener; Apache `mod_http2`, `Protocols h2c http/1.1`, `H2Direct on`.
  nginx was run twice, `sendfile on` (as for HTTP/1.1) and `off`, reported as two rows.
- **h3:** one self-signed P-256 certificate for all (`scripts/make-test-identity.sh`; PEM for
  nginx and Vapor, PKCS#12 for Photon), TLS 1.3, client `--insecure`. Photon `"tls"` +
  `"http3": true` (Network.framework QUIC on macOS, ngtcp2 over OpenSSL 3.5 on Linux); nginx `listen … quic reuseport`,
  `http3 on`; Vapor 5.0.0-beta.5 with its `UnstableHTTP3` trait (`Benchmarks/vapor5-h3`,
  swift-nio-quic). Load from oha 1.17.0 built with `--features http3` (no release binary has
  it): on the Mac natively, on the Pi for aarch64 and cross-compiled for x86_64.
- **nginx on macOS for h3 runs one worker** (`worker_processes 1`). Without `reuseport`, which
  steers each QUIC connection to one worker only on Linux, macOS spreads a connection's packets
  over all workers, which cannot decrypt each other's (`bad decrypt`, 0% success with `auto`).
- **nginx versions for h3:** the Pi's Debian 1.26.3 has HTTP/3. Ubuntu 24.04's 1.24.0 does not,
  so the droplet used nginx.org's mainline 1.31.10 package, unpacked into a folder (not
  installed); its h2c rows use Ubuntu's 1.24.0.

## Caveats

- All of [compare-platforms.md § Caveats](compare-platforms.md#caveats).
- The 8-stream case keeps 128 requests in flight, so oha's own CPU matters more; on the Mac the
  load average reached 24 by the end of the h2c run (it was 1.5 before), from the benchmark itself.
- nginx's Pi h3 14 B c=16 runs varied by 71% (median 38.6k); its c=64 run, 44.4k, varied by 7%.

## HTTP/2 without TLS

### Mac mini

- Machine: arm64 | Apple M4 Pro | 12 cores | 64 GB | macOS 27.0
- Versions: nginx 1.31.9 | apache 2.4.71 | oha 1.17.0
- Load average before / after: 1.46 2.02 2.12 / 24.10 14.42 8.37
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16×8 streams | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | **60,381** | **78,763** | 59,003 | **30,639** | **305,900** | 27.6 |
| nginx | 57,319 | 60,739 | 47,245 | 12,898 | 68,478 | 60.4 (13 procs) |
| nginx, sendfile off | 55,950 | 73,379 | **69,878** | 27,755 | 73,713 | 60.7 (13 procs) |
| Apache | 48,610 | 47,780 | 47,819 | 26,467 | 59,708 | 201.0 (5 procs) |

Latency in ms, 14 B c=16 and 14 B c=16×8 streams:

| Server | 14 B c=16 p50 | p99 | p99.9 | 14 B c=16×8 streams p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 0.189 | 0.715 | 0.774 | 0.411 | 0.627 | 1.232 |
| nginx | 0.275 | 0.352 | 0.541 | 1.376 | 3.000 | 4.001 |
| nginx, sendfile off | 0.364 | 0.562 | 0.589 | 2.329 | 3.011 | 3.264 |
| Apache | 0.308 | 0.720 | 1.217 | 1.131 | 15.439 | 32.207 |

Spread over 10% between runs: nginx 626 B c=16 (14%), Apache 626 B c=16 (17%), nginx 14 B c=16×8 streams (13%), nginx, sendfile off 14 B c=16 (33%), nginx, sendfile off 100 KiB c=16 (19%), nginx, sendfile off 14 B c=16×8 streams (22%).

### Raspberry Pi 5 (yoyo)

- Machine: aarch64 | Cortex-A76 | 4 cores | 15.8 GB | Debian GNU/Linux 13 (trixie)
- Versions: nginx 1.26.3 | apache 2.4.71 | oha 1.17.0
- Load average before / after: 0.37, 0.36, 0.36 / 12.73, 9.97, 5.25
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16×8 streams | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 18,109 | 17,463 | 17,662 | 5,183 | 30,151 | 44.8 |
| nginx | 361 | 1,443 | 359 | **17,638** | **105,399** | 29.2 (5 procs) |
| nginx, sendfile off | **60,996** | **66,190** | **59,307** | 11,206 | 98,438 | 29.3 (5 procs) |
| Apache | 16,275 | 15,038 | 15,823 | 4,979 | 17,903 | 132.1 (7 procs) |

Latency in ms, 14 B c=16 and 14 B c=16×8 streams:

| Server | 14 B c=16 p50 | p99 | p99.9 | 14 B c=16×8 streams p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 0.587 | 5.418 | 9.609 | 3.973 | 10.589 | 15.508 |
| nginx | 44.016 | 48.199 | 48.374 | 1.089 | 4.556 | 8.530 |
| nginx, sendfile off | 0.191 | 1.224 | 3.684 | 1.139 | 5.156 | 8.775 |
| Apache | 0.880 | 2.770 | 4.748 | 6.221 | 21.356 | 30.598 |

Spread over 10% between runs: Photon 626 B c=16 (33%), Apache 626 B c=16 (36%), nginx, sendfile off 100 KiB c=16 (26%).

### DigitalOcean droplet (photon-1)

- Machine: x86_64 | DO-Regular | 1 cores | 0.4 GB | Ubuntu 24.04.5 LTS
- Versions: nginx 1.24.0 (Ubuntu) | apache 2.4.58 | oha 1.17.0
- Load average before / after: 0.06, 0.02, 0.00 / 4.89, 3.40, 1.74
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16×8 streams | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 20,808 | **22,302** | **21,435** | 6,493 | **41,464** | 34.6 |
| nginx | 390 | 1,561 | 391 | 824 | 27,434 | 11.3 (2 procs) |
| nginx, sendfile off | **21,299** | 21,915 | 19,845 | **7,024** | 27,750 | 11.3 (2 procs) |
| Apache | 8,411 | 7,310 | 8,638 | 4,074 | 8,215 | 70.0 (6 procs) |

Latency in ms, 14 B c=16 and 14 B c=16×8 streams:

| Server | 14 B c=16 p50 | p99 | p99.9 | 14 B c=16×8 streams p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 0.714 | 1.500 | 1.964 | 3.011 | 5.672 | 7.291 |
| nginx | 40.998 | 41.200 | 41.756 | 4.489 | 7.498 | 10.526 |
| nginx, sendfile off | 0.824 | 1.284 | 1.576 | 4.315 | 6.970 | 8.072 |
| Apache | 1.728 | 3.733 | 4.963 | 15.203 | 28.006 | 32.342 |

Spread over 10% between runs: Photon 14 B c=64 (16%), Photon 14 B c=16×8 streams (14%), Apache 14 B c=16×8 streams (16%).


## HTTP/3

### Mac mini

- Machine: arm64 | Apple M4 Pro | 12 cores | 64 GB | macOS 27.0
- Versions: nginx 1.31.9 | apache 2.4.71 | oha 1.17.0
- Load average before / after: 3.87 3.09 2.48 / 4.30 4.01 3.29
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16×8 streams | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 8,265 | 7,864 | 8,281 | 2,139 | 9,404 | 54.4 |
| Vapor 5 | 11,565 | 11,507 | 11,543 | 2,050 | 12,220 | 61.0 |
| nginx | **44,918** | **47,316** | **47,453** | **2,970** | **74,173** | 29.4 (2 procs) |

Latency in ms, 14 B c=16 and 14 B c=16×8 streams:

| Server | 14 B c=16 p50 | p99 | p99.9 | 14 B c=16×8 streams p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 1.917 | 2.368 | 2.839 | 13.564 | 15.181 | 17.548 |
| Vapor 5 | 1.376 | 2.194 | 2.517 | 10.478 | 11.562 | 11.979 |
| nginx | 0.351 | 0.434 | 0.531 | 1.706 | 1.906 | 2.039 |

### Raspberry Pi 5 (yoyo)

- Machine: aarch64 | Cortex-A76 | 4 cores | 15.8 GB | Debian GNU/Linux 13 (trixie)
- Versions: nginx 1.26.3 | apache 2.4.71 | oha 1.17.0
- Load average before / after: 2.10, 4.08, 5.29 / 5.25, 4.99, 5.30
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16×8 streams | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 5,907 | 6,587 | 5,679 | 367 | 7,927 | 67.7 |
| Vapor 5 | 1,716 | 1,669 | 1,726 | 579 | 2,337 | 64.1 |
| nginx | **38,590** | **44,403** | **36,064** | **2,220** | **99,365** | 56.8 (5 procs) |

Latency in ms, 14 B c=16 and 14 B c=16×8 streams:

| Server | 14 B c=16 p50 | p99 | p99.9 | 14 B c=16×8 streams p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 1.798 | 10.526 | 15.185 | 14.897 | 38.917 | 49.543 |
| Vapor 5 | 8.676 | 16.501 | 25.903 | 54.222 | 72.553 | 82.271 |
| nginx | 0.348 | 1.482 | 3.391 | 1.152 | 3.969 | 7.659 |

Spread over 10% between runs: nginx 14 B c=16 (71%).

### DigitalOcean droplet (photon-1)

- Machine: x86_64 | DO-Regular | 1 cores | 0.4 GB | Ubuntu 24.04.5 LTS
- Versions: nginx 1.31.10 | apache 2.4.58 | oha 1.17.0
- Load average before / after: 0.19, 0.04, 0.18 / 1.77, 1.49, 0.88
- Runs: 10s x 3, median by req/s

Requests per second (higher is better); the fastest server in each column is in bold.

| Server | 14 B c=16 | 14 B c=64 | 626 B c=16 | 100 KiB c=16 | 14 B c=16×8 streams | RSS MB |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 7,662 | 5,789 | 7,659 | 966 | 6,789 | 38.4 |
| Vapor 5 | 1,582 | 1,451 | 1,628 | 652 | 1,885 | 54.3 |
| nginx | **17,220** | **19,971** | **16,312** | **1,241** | **41,196** | 25.9 (2 procs) |

Latency in ms, 14 B c=16 and 14 B c=16×8 streams:

| Server | 14 B c=16 p50 | p99 | p99.9 | 14 B c=16×8 streams p50 | p99 | p99.9 |
|---|---:|---:|---:|---:|---:|---:|
| Photon | 1.910 | 3.997 | 4.847 | 18.667 | 25.305 | 27.887 |
| Vapor 5 | 9.726 | 16.518 | 28.021 | 61.407 | 185.326 | 263.280 |
| nginx | 0.973 | 1.571 | 1.746 | 3.099 | 5.563 | 8.029 |

Spread over 10% between runs: Vapor 5 14 B c=16 (13%).

