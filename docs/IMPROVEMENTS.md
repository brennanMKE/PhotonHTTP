# Improvement options

Options for hardening PhotonHTTP, broadening its middleware, and making HTTP/3 scale across
cores. Written 2026-12-14 from a review in the Belfry project (Belfry serves PTYs over
PhotonHTTP). None of this is decided; each section ends with a recommended first step. Work
items go to `issues/` as they are picked up.

## Where things stand

- Conformance: `scripts/h2spec.sh` (146/146), Autobahn for WebSockets
  (`scripts/run-autobahn-testsuite.sh`, `scripts/run-autobahn-client.sh`), a randomized QPACK
  test (`Tests/QPACKTests/QPACKFuzzTests.swift`).
- Auth: Basic (PBKDF2), bearer tokens and JWT with the algorithm pinned to `HS256`, `exp`,
  `nbf`, `iss` and `aud` checks, constant-time comparison and failure limiting
  (`Sources/Auth`).
- Middleware: `HTTPMiddleware` and `@MiddlewareBuilder` (`docs/MIDDLEWARE.md`); a component
  not configured is not in the request path. Shipped components: StaticFiles, Compression,
  AccessLog, Auth, VirtualHosts, Router, Proxy, WebSockets.
- QUIC: Network.framework on macOS (`QUICListener`, `QUICConnection`); vendored ngtcp2 (MIT)
  over OpenSSL 3.5 on Linux (`Sources/NetworkTransport/NGTCP2QUIC`, `Sources/CNGTCP2`).
  On Linux the listener runs one ngtcp2 engine thread per core by default (#0186, #0212),
  each with its own `SO_REUSEPORT` socket (M19's single engine:
  `docs/benchmarks/M19-linux-h3.md`); on macOS Network.framework's QUIC has been observed
  to run on a single core.

## 1. Security testing

### 1.1 Fuzzing

The largest gap. Swift supports libFuzzer with `-sanitize=fuzzer` (swift.org toolchains on
Linux; check macOS). One fuzz target per parser, seeded from the existing tests' inputs:

| Target | Entry point |
|---|---|
| HTTP/1 | request line, header fields, chunked bodies and trailers, `100-continue` |
| HTTP/2 | frame decoder, HPACK decoder, SETTINGS and flow-control state |
| HTTP/3 | frame decoder, QPACK encoder and decoder streams (beyond the current randomized test) |
| WebSockets | frame parser, permessage-deflate inflate |
| Auth | `JSONScanner`, `Base64`, `JWTVerifier`, Basic credentials |
| Router, StaticFiles | path matching, percent-decoding and path normalization |
| Proxy | upstream response parsing |
| ACME, ConfigFile | JSON and config parsing |

Run them in a nightly Linux job with a time budget each, keep the corpora in the repo (or an
artifact store), and turn every crash into a regression test.

### 1.2 Sanitizers

Run the whole suite under `swift test --sanitize=address` and `--sanitize=thread` on macOS
and Linux. The parsers and transports use `Unsafe*BufferPointer`; AddressSanitizer is how a
read past a buffer shows up before a fuzzer finds it.

### 1.3 Differential and conformance tools

- **HTTP Garden**: differential fuzzing of HTTP/1 parsers against other servers and proxies.
  Finds request-smuggling disagreements, which matter most when PhotonHTTP is the front of a
  `Proxy` route.
- **h3spec**: HTTP/3 and QUIC conformance, like h2spec for HTTP/2.
- **quic-interop-runner**: interoperability of the ngtcp2 path with other QUIC stacks,
  including loss, migration and resumption cases.
- **testssl.sh**: protocol versions, ciphers and known TLS issues on the TLS listeners.

### 1.4 Regression tests for known attack classes

Each as a test with an upper-bound await, no sleeps:

- HTTP/2: Rapid Reset (CVE-2023-44487), CONTINUATION flood, HPACK bomb (large decoded
  headers from small input), SETTINGS and PING floods, a peer that never opens its window.
- HTTP/1: `Content-Length` with `Transfer-Encoding`, obfuscated `Transfer-Encoding`, duplicate
  `Content-Length`, bare LF, obs-fold, Slowloris (slow headers and slow bodies), oversized
  request line and headers.
- Paths: `%2e%2e`, encoded `/` and `\`, overlong UTF-8, NUL, symlinks that leave the root,
  dotfiles.
- WebSockets: decompression bombs, oversized and fragmented control frames.
- JWT: `alg: none` and other algorithms, a crafted `kid`, malformed segments, timing.
- Proxy: Host header spoofing, `X-Forwarded-For` trust, SSRF through configured upstreams,
  hop-by-hop header handling.
- Compression: whether responses that mix secrets and attacker-controlled input get
  compressed (BREACH); document the guidance if they can.

### 1.5 Process

- `SECURITY.md` with a private reporting channel and supported versions.
- A short threat model per component (what it trusts, what it bounds, what it refuses).
- An external audit before 1.0, focused on HTTP/2, QUIC and Proxy.

**First step:** fuzz targets for HTTP/1 and HPACK, plus ASan and TSan runs of the suite.

## 2. JWT and middleware

Every addition below is an `HTTPMiddleware` in its own target (or in `Auth`), opt-in, with
`ConfigFile` keys, so it costs nothing when it is not configured.

### 2.1 JWT

- Asymmetric algorithms: ES256, EdDSA, RS256. CryptoKit and Security.framework on macOS,
  OpenSSL on Linux, the same split ACME already uses.
- JWKS: fetch by URL, cache, refresh on an unknown `kid` (rate-limited), honor key rotation.
- The algorithm stays pinned per key: the verifier picks the key, the key fixes the algorithm,
  and the token's `alg` only has to match. A token never selects its own algorithm.
- Claims out to handlers through `RequestContext`.

### 2.2 Common middleware

| Component | Notes |
|---|---|
| CORS | preflight, allowed origins, methods, headers, credentials |
| Rate limiting | token bucket per key, IP or authenticated subject; builds on `FailureLimiter` |
| Request ID and tracing | generate or accept a request ID; W3C `traceparent` |
| Security headers | HSTS, CSP, `X-Content-Type-Options`, `Referrer-Policy`, `frame-ancestors` |
| Limits per route | body size, header size and timeouts per route, not only per server |
| Origin and CSRF checks | for state-changing requests |
| Signed cookies and sessions | HMAC-signed, with rotation |
| Client-certificate identity | the peer certificate chain (0.0.2) to an identity in the context, with key pinning as one policy; Belfry does this today on its own |
| Metrics per route | extend the Prometheus metrics with route labels |

### 2.3 MCP servers

A target use case: MCP servers for a fleet of machines, many tool calls from agents, over
HTTP/2. What it needs:

- OAuth 2.1 resource server, as the MCP authorization spec requires: bearer validation with
  JWT and JWKS (2.1), Protected Resource Metadata at `/.well-known/oauth-protected-resource`
  (RFC 9728), and `WWW-Authenticate` with `resource_metadata` on `401`.
- Streamable HTTP: long-lived streamed responses (Server-Sent Events) over HTTP/2, with flow
  control and idle timeouts that suit them.
- `Mcp-Session-Id` handling, and routing a session to its state.
- Rate limiting and metrics per tool.

**First step:** asymmetric JWT with JWKS, then CORS, rate limiting and request IDs.

## 3. HTTP/3 across cores

QUIC multiplexes streams in one connection and can run many connections in parallel; a server
limited to one core per listener gives up most of that, and HTTP/3 then trails HTTP/2 on a
many-core Mac.

### 3.1 Feedback to Apple

File a Feedback asking for Network.framework's QUIC to use more than one core. Worth filing
only with evidence:

- the same workload over HTTP/2 and HTTP/3 on a 12-core M4 Pro, requests per second and CPU;
- an Instruments trace showing one thread saturated and the others idle;
- a minimal reproduction (a small `NWListener` QUIC server and a load client).

It costs little and may help in a later macOS, but nothing can depend on it.

### 3.2 PhotonQUIC

A separate package, usable by other projects, owning QUIC for PhotonHTTP on both platforms.

Permissively licensed QUIC implementations:

| Library | License | Language | Notes |
|---|---|---|---|
| ngtcp2 | MIT | C | Already vendored and wrapped (`NGTCP2QUIC`, formerly `LinuxQUIC`); pluggable TLS backends |
| msquic | MIT | C | Designed for many cores; large, with its own threading model |
| lsquic | MIT | C | BoringSSL; used by LiteSpeed |
| picoquic | MIT | C | Research-oriented, picotls |
| quiche | BSD-2-Clause | Rust | Cloudflare; embedding Rust adds a toolchain |
| quinn | MIT / Apache-2.0 | Rust | Same Rust caveat |

Recommendation: start PhotonQUIC from the existing `NGTCP2QUIC` and `CNGTCP2` code, and change
the engine model rather than the library:

- **Shards.** N engines, one per core, each single-threaded and owning its connections on its
  own serial executor (or actor). A QUIC connection's state is single-threaded anyway; the
  parallelism is across connections. This is how msquic and quinn scale.
- **Sockets.** One UDP socket per shard with `SO_REUSEPORT`, so the kernel spreads incoming
  datagrams.
- **Connection-ID routing.** Encode the shard index in server-issued connection IDs, and
  forward a datagram that arrives at the wrong shard (after NAT rebinding or migration) to the
  shard its connection ID names. On Linux a reuseport eBPF program can do this in the kernel
  later.
- **Batching.** `sendmmsg`/`recvmmsg` and UDP GSO on Linux; measure before adding on macOS.

This fixes Linux first, with no Apple dependency, and gives the benchmark that shows what
HTTP/3 can do on many cores.

**macOS needs its own TLS.** No macOS system library exposes TLS 1.3 to a QUIC stack, so
ngtcp2 on macOS needs a crypto backend brought along: vendored BoringSSL or quictls
(ngtcp2 supports both). That would be vendored C like ngtcp2, not a package dependency, which
keeps the "no package dependencies" rule but adds a large vendored library to keep current.
A pure-Swift TLS 1.3 handshake for QUIC on CryptoKit is possible and fits the project's goals,
but it is a large, security-critical piece of work; consider it after PhotonQUIC works.

**First step:** a sharded ngtcp2 engine on Linux behind the existing `MultiplexedTransport`
interface, benchmarked against the single engine on the 4-core Raspberry Pi 5 and an x86
server; then a macOS build with vendored BoringSSL, benchmarked against Network.framework.

### 3.3 Which library uses many cores

Only msquic spreads work across cores by itself. The others leave it to the application.

| Library | Cores |
|---|---|
| msquic | Built in: a worker thread per core, connections spread by RSS hashing |
| ngtcp2, quiche | No I/O and no threads: each connection is serial, and the app shards connections |
| lsquic | One engine per thread; LiteSpeed runs several processes on `SO_REUSEPORT` |
| quinn | Connections are tokio tasks across cores, but each endpoint's receive path is one task |
| picoquic | Single-threaded |

We keep ngtcp2 and shard it ourselves (3.2). A QUIC connection is serial anyway, and one engine
per core with connection-ID routing is the model msquic uses inside. Sharding ngtcp2 keeps the
working `NGTCP2QUIC` code and its tests, and the threading stays ours: task trees and `Mutex`,
not callbacks from a library's threads. msquic is the fallback if a sharded ngtcp2 falls well
short, and a yardstick: its own benchmark tools on the same hardware show what is possible.
It owns its threads, sockets and event loops, builds with CMake rather than SwiftPM, and still
needs OpenSSL or quictls on macOS.

### 3.4 ngtcp2 alongside Network.framework on macOS

ngtcp2 can replace only the HTTP/3 listener on macOS. HTTP/1, HTTP/2, TLS over TCP and
WebSockets stay on Network.framework.

- **Why it plugs in.** HTTP/3 only sees `MultiplexedTransportListener` and
  `MultiplexedTransport` (`Sources/HTTPCore`). The Network.framework `QUICListener` and the
  ngtcp2 one in `Sources/NetworkTransport/NGTCP2QUIC` both conform to them. QPACK, `HTTP3`,
  Alt-Svc and `HTTPServer` don't change.
- **Two listeners side by side.** Both are called `QUICListener` today, and a compile check
  (`canImport(CNGTCP2) && !canImport(Network) && OpenSSL`) picks one per platform. Rename the
  ngtcp2 one (`NGTCP2QUICListener`), and have a config key (`quic.engine`: `network` or
  `ngtcp2`) choose between them.
- **Porting the engine.** Most of it is POSIX UDP and `poll`. The Linux-only parts are
  `Glibc`, `eventfd` (a pipe or kqueue `EVFILT_USER` on macOS) and some socket options. Plain
  BSD UDP sockets beat Network.framework's UDP here, which only adds a copy and a queue hop.
- **TLS for QUIC.** macOS has no TLS library with QUIC hooks. Link OpenSSL 3.5 statically:
  `scripts/linux/build-ubuntu.sh` already builds it from source, and ngtcp2's OpenSSL crypto
  backend already works with it. It's not a package dependency, and Network.framework still
  does TLS over TCP.
- **Certificates.** macOS loads `TLSIdentity` as a `SecIdentity`. The OpenSSL path needs the
  PEM certificate and key, loaded in memory only, with no keychain.
- **Opt-in.** `COpenSSL` and `CNGTCP2` on macOS behind a new trait, off by default, so the
  default macOS build is unchanged.
- **Cost.** Two TLS stacks on macOS, and the vendored OpenSSL to keep patched there too.

Tracked in `issues/0186.md`.

## Suggested order

1. Fuzzing and sanitizers for HTTP/1, HPACK and the WebSocket parser (1.1, 1.2).
2. Attack-class regression tests for HTTP/2 and HTTP/1 (1.4).
3. Asymmetric JWT with JWKS (2.1).
4. Sharded ngtcp2 engine on Linux (3.2).
5. Feedback to Apple with the benchmark from step 4 alongside (3.1).
6. CORS, rate limiting, request IDs, security headers (2.2); then MCP support (2.3).
7. PhotonQUIC on macOS with OpenSSL 3.5 linked statically, alongside Network.framework (3.2,
   3.4).
8. `SECURITY.md`, threat models, external audit before 1.0 (1.5).
