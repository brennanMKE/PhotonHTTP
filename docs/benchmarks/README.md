# Benchmarks

Every milestone records its performance here and compares it with the previous record
(docs/ROADMAP.md §1.6 and §7). The tool is `sws-bench` (`Sources/sws-bench`), which has no
dependencies beyond the package.

| File | Contents |
|---|---|
| `M0-baseline.md` | Legacy server load baseline (recorded by the M0 version of `scripts/bench-baseline.sh`), with oha and Caddy for scale. The legacy server was deleted in #0086; this record stays the reference |
| `M4-cutover.md` | The shipped `SwiftWebServer` against the M0 baseline, keep-alive rows and a 1 GiB download memory check (`scripts/bench-baseline.sh`) |
| `M3-accept.md` | New-connection throughput, Network.framework against BSD sockets (#0113): `sws-bench accept` and `scripts/bench-accept.sh` |
| `M5-tls.md` | HTTPS keep-alive throughput (`sws-bench serve --tls`) against cleartext over NW and BSD (#0087, #0088) |
| `M5-listeners.md` | The shipped binary serving cleartext, HTTPS and HTTP/3 at once: oha for HTTP/1.1, curl `--parallel` for HTTPS and HTTP/3 (#0089, #0103) |
| `M13-h2.md` | HTTP/2 with prior knowledge under h2load (`sws-bench serve --h2`), small and 256 KiB bodies, with nginx h2c for scale (#0053–#0056) |
| `M10-priorities.md` | RFC 9218 priorities (#0065, #0107): two concurrent HTTP/2 downloads at different urgencies, completion order and times (in-memory test client) |
| `M10-qpack-dynamic.md` | QPACK dynamic table (#0106): static-only decode unchanged, dynamic-table decode cost (`sws-bench micro --filter q`) |
| `M15-websockets.md` | permessage-deflate (#0110): compression ratio and CPU per message for a JSON message stream (`sws-bench micro --filter WebSocket`) |
| `M19-linux-h3.md` | HTTP/3 on Linux (#0163): new-connection rate and 1 MB downloads on a Raspberry Pi 5 with an aioquic client, server and client CPU (#0162 baseline) |
| `M20-no-locks.md` | M20 experiment branch against `main` on the Mac and the Pi: req/s and server CPU per request for h1, h2c and h3 (`CONTENTION=1 scripts/bench-servers.sh`), the #0192 bisect, #0211 and #0212 fixes (raw TSVs in `M20-no-locks/`) |
| `compare-servers*.md` | `scripts/bench-compare.sh` runs against nginx, Apache, Caddy, lighttpd, h2o (and the legacy server, before #0086); `-staticfiles` is the run with StaticFiles (#0084) serving from disk |
| `compare-vapor.md` | `scripts/bench-vapor.sh`: Photon against Vapor 4 and Vapor 5 (apps in `Benchmarks/vapor4`, `Benchmarks/vapor5`, separate packages) for in-memory hello, static file and 4 KiB POST echo |
| `compare-platforms.md` | `scripts/bench-servers.sh` + `scripts/bench-servers-report.py`: Photon, Vapor 4, Vapor 5, nginx and Apache serving the same files on the Mac mini, the Raspberry Pi 5 and the DigitalOcean droplet (raw medians in `compare-platforms/`) |
| `compare-protocols.md` | The same script with `PROTO=h2c` / `PROTO=h3`: Photon, nginx and Apache over HTTP/2 without TLS on all three machines; Photon, nginx and Vapor 5 over HTTP/3 on the Pi and the droplet (raw medians in `compare-protocols/`) |
| `M<N>-<name>.md` | One file per milestone: what changed, results, comparison with the previous record |

## The rule: a regression over 10% blocks the milestone

A milestone does not exit while any tracked number is more than 10% worse than the last
recorded value for the same case: lower req/s, higher p50 or p99 latency, higher ns/op, or
more allocations per op. Allocations are exact counts, so for zero-allocation targets any
increase at all is a regression.

Before calling something a regression, rule out noise:

1. Run on an otherwise idle machine (the record includes the load average) with a release build.
2. Repeat the run three times; use the median run. If the spread between runs is itself more
   than 10%, the measurement is not usable. Lengthen it or remove the noise source first.
3. Compare like with like: same client, same case (path, connections, keep-alive), same duration.

A regression that is accepted on purpose (e.g. a correctness fix that costs time) needs a line
in the milestone file saying what was traded and why, and the owner's agreement.

## Recording a milestone

1. `swift build -c release`, then on an idle machine:
   - `swift run -c release sws-bench micro --json > <scratch>/micro.json` for ns/op and allocations.
   - `scripts/bench-baseline.sh` (or a successor script for the new server) for load numbers.
2. Write `docs/benchmarks/M<N>-<name>.md` with: date, commit, machine (CPU, cores, memory, OS,
   Swift version, load average), the commands run, the result tables, and a comparison column
   against the previous record with the percent change (`Stats.percentChange`).
3. Commit the markdown. Raw JSON stays out of the repository unless a milestone needs it.

Run every server and client through `scripts/guarded.sh` and bind loopback only (AGENTS.md).

## `sws-bench micro`

Runs registered microbenchmarks:

```
sws-bench micro [--filter TEXT] [--iterations N] [--warmup N] [--batch N] [--list] [--json]
```

- Each benchmark is a closure; one call is one op. It runs `--warmup` untimed calls, then
  `--iterations` timed samples (default 200), each timing `--batch` consecutive calls with
  `ContinuousClock`. The batch is calibrated so a sample takes about 50 µs, which keeps clock
  overhead out of ns-scale results. Reported: min, median and p99 of the per-sample ns/op.
- **Allocations per op** are counted in a separate untimed pass by installing a callback in
  libmalloc's exported `malloc_logger` hook (the one `MallocStackLogging` uses), which fires on
  every allocation in every zone. `malloc_zone_statistics` and `mstats` were considered and
  rejected for this: they report blocks in use, so an allocation freed within the op nets to
  zero and is invisible. The `malloc_zone_statistics` blocks-in-use delta is still reported as
  "retained" per op, which catches leaks and growth. The `harness.allocateObject` benchmark
  must show 1.00 allocations/op; if it shows 0, counting is broken.
- Pass results through `blackHole(_:)`. It is `@_optimize(none)`, so the optimizer cannot delete
  the work or stack-promote an object passed to it (without it, the allocation benchmark
  reports 0 allocations in release builds because the object never reaches the heap).

### Adding benchmarks

Put them in `Sources/sws-bench/<Name>Bench.swift`:

```swift
func registerByteBufferBenchmarks() {
    var buffer = ByteBuffer(capacity: 4096)   // setup runs once, not timed
    Benchmark.register(name: "ByteBuffer.writeBytes") {
        buffer.clear()
        buffer.write(payload)
        blackHole(buffer.readableBytes)
    }
}
```

and add one line, `registerByteBufferBenchmarks()`, to `registerAllBenchmarks()` in
`Sources/sws-bench/BenchmarkRegistry.swift`. Name benchmarks `Target.operation` so `--filter`
selects a target.

Benchmarks that time themselves (the ByteBuffer, Huffman, QPACK and HTTP/3 frame benches
written before the harness) are registered with `Benchmark.registerSuite(name:run:)` in
`registerSelfTimedSuites()`. They report their own ns/op with no percentiles or allocation
counts (`batch` shows `self`); converting them to `register(name:body:)` closures adds both.

## `sws-bench h1conn`

The HTTP/1.1 connection loop (#0080) over an in-process transport that never suspends:

```
sws-bench h1conn [--requests N] [--json]
```

Reports ns and allocations per request for keep-alive (one request per receive) and pipelined
(16 per receive) traffic with the `serve` hello handler. Per-request figures are the difference
between an N-request and an N/10-request connection, so per-connection setup cancels out. The
target is 0 allocations per request.

## `sws-bench serve`

The new-stack HTTP/1.1 server on a `TCPListener` (loopback by default, port 0 picks a free port),
answering every request with `200 text/plain` `Hello, World!` or `--body-size N` bytes. Prints
`listening HOST:PORT`; SIGINT/SIGTERM drain and exit 0.

## `sws-bench load`

An HTTP/1.1 load client on Network.framework `NWConnection`:

```
sws-bench load --url http://127.0.0.1:PORT/ [--path PATH] [--connections N] [--duration S]
               [--keepalive | --no-keepalive] [--grace S] [--json]
```

- `--connections` workers each keep one request in flight for `--duration`. Requests still in
  flight `--grace` seconds after the duration (default 5) are cancelled and counted as `timeout`.
- Responses are framed from the head (`Content-Length`, `chunked`, no-body statuses, or
  close-delimited), so keep-alive works without reading to EOF. Bodies are counted, not stored.
- `--no-keepalive` sends `Connection: close` and opens a connection per request; latency then
  includes connect. In keep-alive mode a connection the server closed after a response is
  retried once on a new connection (counted as a stale retry, not an error).
- Reports requests/s, body MiB/s, latency p50/p90/p99/max/mean, status counts, and errors by kind.

## `sws-bench h3load`

An HTTP/3 load client on the vendored ngtcp2 over OpenSSL 3.5 (#0218). It exists only in a
build with `--traits default,NGTCP2` (macOS; sws-bench is not built on Linux); other builds
print an error.

```
sws-bench h3load [-c N] [-t THREADS] [-p STREAMS] [-z S | -n N] [--new-connection]
                 [--tls-groups LIST] [--json] https://127.0.0.1:PORT/PATH
```

- `--new-connection`: every request on a fresh QUIC connection from a fresh UDP port (full TLS
  1.3 handshake, one GET, CONNECTION_CLOSE). oha 1.17 can't do this over h3: it reuses QUIC
  connections even with `--disable-keepalive`. Latency then includes the handshake.
- Otherwise `-c` connections each keep `-p` requests in flight (streams in parallel).
- `-t` worker threads (default min(c, 4)), each with its own sockets, ngtcp2 connections and
  `poll` loop; nothing is shared until the stats are merged. Loopback only (numeric
  127.0.0.0/8 or `::1`); the certificate is not verified. OpenSSL's default key exchange
  (X25519MLKEM768 first, as browsers send) unless `--tls-groups`.
- `-z` counts what completes within the duration (requests in flight at the end are reported,
  not counted); `-n` waits for every request (up to `--grace`), and unfinished ones are errors.
- `--json` uses oha's keys (`summary.requestsPerSec`, `latencyPercentiles` in seconds,
  `statusCodeDistribution`, `errorDistribution`) plus `client` (connections opened,
  handshakes, `cpuMicrosPerRequest` from `getrusage`).
- `scripts/bench-servers.sh` uses it with `PROTO=h3 H3CLIENT=sws-bench SWSBENCH=…`, adding the
  `newconn` mode (and running `close` as a new connection per request); with `CONTENTION=1` the
  cases are p1 and newconn at c=16 and c=64. Every run's `client_us_req` column is the
  client's CPU per request, for oha too.

Known limits of the `load` client:

- Network.framework connection setup is expensive, so in close mode `sws-bench` saturates long
  before oha does (see the Caddy rows in `M0-baseline.md`); use oha's number for close-mode
  servers faster than that. Keep-alive mode is close to oha.
- Close mode on loopback runs out of ephemeral ports at about 550 new connections/s sustained
  (16k ports, TIME_WAIT 30 s); runs then show `connect` errors.
