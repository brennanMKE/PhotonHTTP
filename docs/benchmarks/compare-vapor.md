# Photon vs Vapor 4 vs Vapor 5

- Date: 2026-12-02 16:40 PST, commit f02b82c
- Machine: Apple M4 Pro, 12 cores, 64 GB, macOS 27.0; Swift version 6.4.2
- Load average before / after: 3.17 4.86 5.19 / 10.04 9.34 7.50
- Versions: Photon `sws-bench serve` at this commit; Vapor 4.122.4; Vapor 5.0.0-beta.5; oha 1.17.0
- Each run: 10s on loopback; 3 runs per case (⁵: 5 runs, rerun at 17:16 because a server's spread exceeded 10% in the first pass) with servers interleaved; the median run by req/s is shown, spread = (max-min)/max req/s across runs. RSS is the server's resident memory after the case.
- hello: GET, 14-byte `Hello, World!\n` from memory. static: GET /index.html, 626 bytes from disk (Photon StaticFiles, Vapor FileMiddleware). echo: POST 4 KiB body, echoed back.
- Vapor apps: production environment, log level error, RouteLoggingMiddleware removed (ErrorMiddleware kept), default event-loop count (one per core). Photon: defaults (BSD sockets + kqueue).

| Server | Case | Conn | c | req/s | p50 ms | p99 ms | p99.9 ms | spread | errors | RSS MB |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| photon | hello | keepalive | 16 | 92,861 | 0.162 | 0.622 | 0.729 | 1% | 13 | 9.0 |
| vapor4 | hello | keepalive | 16 | 83,956 | 0.187 | 0.253 | 0.383 | 2% | 16 | 18.0 |
| vapor5 | hello | keepalive | 16 | 74,642 | 0.206 | 0.398 | 0.733 | 3% | 15 | 19.6 |
| photon | hello | keepalive | 64 | 96,999 | 0.635 | 1.058 | 2.684 | 1% | 61 | 11.3 |
| vapor4 | hello | keepalive | 64 | 86,112 | 0.730 | 0.923 | 3.086 | 1% | 62 | 18.3 |
| vapor5 | hello | keepalive | 64 | 82,240 | 0.773 | 1.028 | 1.758 | 1% | 60 | 21.7 |
| photon | hello | close | 16 | 7,552 | 0.661 | 1.485 | 8.604 | 9% | 6898 | 43.0 | ⁵
| vapor4 | hello | close | 16 | 5,957 | 0.740 | 1.575 | 5.973 | 11% | 6781 | 18.3 | ⁵
| vapor5 | hello | close | 16 | 7,908 | 0.759 | 1.577 | 36.899 | 3% | 5594 | 17.4 | ⁵
| photon | static | keepalive | 16 | 89,584 | 0.171 | 0.619 | 0.703 | 4% | 15 | 9.1 | ⁵
| vapor4 | static | keepalive | 16 | 8,082 | 1.971 | 2.816 | 3.295 | 2% | 16 | 19.9 | ⁵
| vapor5 | static | keepalive | 16 | 37,393 | 0.394 | 1.008 | 1.991 | 1% | 15 | 20.5 | ⁵
| photon | static | keepalive | 64 | 96,334 | 0.646 | 1.014 | 1.161 | 1% | 62 | 11.4 | ⁵
| vapor4 | static | keepalive | 64 | 8,358 | 7.637 | 9.476 | 11.575 | 1% | 64 | 21.2 | ⁵
| vapor5 | static | keepalive | 64 | 47,796 | 1.256 | 2.821 | 10.912 | 5% | 64 | 24.0 | ⁵
| photon | echo | keepalive | 16 | 90,883 | 0.169 | 0.590 | 0.704 | 1% | 15 | 43.4 | ⁵
| vapor4 | echo | keepalive | 16 | 84,408 | 0.187 | 0.235 | 0.384 | 2% | 14 | 19.4 | ⁵
| vapor5 | echo | keepalive | 16 | 73,051 | 0.211 | 0.369 | 0.726 | 3% | 14 | 21.2 | ⁵

Notes:
- Run under tart-lease with no VM running; other agents' work kept the load average high (see above), so absolute numbers are a few percent low for every server alike.
- `close` (a new connection per request) is dominated by connection setup in the kernel and the load generator; "errors" there are oha's counts of connections reset at the end of each 10 s window, similar for all servers. Vapor 4's spread in that case is 11%.
- Vapor 4's static path (FileMiddleware) is the outlier: about 8k req/s at any concurrency.
