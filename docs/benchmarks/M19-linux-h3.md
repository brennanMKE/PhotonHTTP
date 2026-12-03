# M19 — HTTP/3 on Linux (#0163)

First numbers for the Linux QUIC transport (#0162: vendored ngtcp2 1.26.0 over OpenSSL 3.5).
They are a baseline to compare later work against (#0172: batched UDP I/O), not a comparison
with other servers.

## Setup

| | |
|---|---|
| Host | yoyo: Raspberry Pi 5, 4 × Cortex-A76, aarch64, Debian 13, kernel 6.12 |
| Server | `photon` release build (Swift 6.4.3) at b20190c, system OpenSSL 3.5.7, loopback, port 0 |
| Config | `{"root": "site", "host": "127.0.0.1", "tls": {PEM, P-256}, "http3": {}}` |
| Client | aioquic 1.9.2 (Python 3.13, one process, asyncio), `h3many.py`: a new QUIC connection per request, one GET each |
| Load average | 1.97 / 1.10 / 0.68 before, 1.81 / 1.39 / 0.86 after (other services run on the host) |
| Date | 2026-12-02 |

No h2load with HTTP/3 is available on Debian 13, and curl's HTTP/3 client (OpenSSL's QUIC)
stalls under loss (see the Linux guide), so aioquic is the load client. It runs on the same 4
cores and is single-threaded Python, so the client limits these numbers. Server CPU time is
read from `/proc/<pid>/stat` around each run.

## Results

| Case | Requests | Concurrency | Wall | Rate | Server CPU | Client CPU |
|---|---|---|---|---|---|---|
| 14-byte file, new connection each | 2,000 | 10 | 25.2 s | 79 conn/s | | |
| 14-byte file, new connection each | 2,000 | 50 | 15.2 s | 132 conn/s | | |
| 14-byte file, new connection each | 2,000 | 100 | 14.7 s | 136 conn/s | 12.9 s (6.4 ms per connection) | 12.9 s |
| 1 MB file, new connection each | 200 | 20 | 25.6 s | 7.8 MB/s | 9.5 s (47 ms per MB) | 17.3 s |

All requests returned 200. Server RSS after the runs: 58 MB.

Every request here pays a full QUIC + TLS 1.3 handshake (ECDSA P-256), which dominates the
small-file rows. The client process uses a full core in both cases; the server's engine
thread owns all ngtcp2 work for the listener, so the small-file row is close to one core on
each side. Single-download throughput with curl is about 14 MB/s.

## Correctness under load (same host)

- 1,000 requests at 100 and at 200 concurrent connections (aioquic, debug build): all 200.
- 6 × 20 MB in parallel (aioquic) under about 750 dropped datagrams: all byte-identical, 6.2 s.
- SIGTERM after load exits cleanly (it once hung; fixed in #0162).
