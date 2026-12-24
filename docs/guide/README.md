# PhotonHTTP guide

How PhotonHTTP is put together, how to pick the parts you need, how to run it on a Mac
for static and dynamic websites, and how each protocol (HTTP/1.1, HTTP/3, WebSockets, TLS) works.

| Guide | Read it for |
|---|---|
| [Overview and architecture](overview.md) | Core vs optional components, HTTP/1.1, HTTP/2 and HTTP/3, the transports, the handler chain and its order |
| [Choosing components](choosing-components.md) | Every target and product, what it depends on and when to include it; building your own server as a Swift package |
| [One thread per core](one-thread-per-core.md) | Why many threads on many cores cost switching and locking, what Swift Concurrency changes, and Photon's one event loop per core |
| [Design goals](design-goals.md) | The goals in priority order, cost per request as the only measure, the decisions that follow and the tools that enforce them |
| [No shared locks](no-shared-locks.md) | The top rule: sharding per connection and per event loop, what is allowed, what removing the locks measured, the contention gate |
| [The request path](request-path.md) | What one HTTP/1.1 request costs: one task, two suspensions, bytes not strings, no allocations, a validating reference parser |
| [One QUIC engine per core](quic-engines.md) | Why Network.framework's QUIC stops near 8,000 HTTP/3 requests a second, and how Photon's ngtcp2 engines reached 147.5k |
| [Running on a Mac](running-on-a-mac.md) | Release builds, the complete `http-config.json` reference, TLS certificates, public binding, the firewall prompt, ports 80/443, LaunchAgents, logs, shutdown |
| [Running on Linux](linux.md) | What works on Linux (HTTP/1.1, HTTP/2 and HTTP/3), static and Ubuntu cross-builds from the Mac, deploying to a Raspberry Pi, native tests, a systemd unit, the epoll loop |
| [HTTP/1.1](http1.md) | The request lifecycle on a connection, keep-alive and pipelining, bodies and chunked coding, every limit and timeout, error codes and smuggling defences |
| [HTTP/3](http3.md) | QUIC from Network.framework or Photon's ngtcp2 engines (the `NGTCP2` trait on macOS; always on Linux), the `http3` settings, Alt-Svc discovery, streams and QPACK, limits and abuse defences, known limitations, testing with curl |
| [WebSockets](websockets.md) | In-process endpoints, the message API, handshake over HTTP/1.1, HTTP/2 and HTTP/3, permessage-deflate, limits and close codes, proxying |
| [Let's Encrypt certificates](acme.md) | The built-in ACME client (`tls.acme`): requirements, port 80, staging, rate limits, the state folder, startup, redirect, renewal, `photon cert`, troubleshooting, and when to use certbot |
| [TLS](tls.md) | Identities in memory (no keychain), ALPN and protocol selection, versions and options, getting certificates, testing safely, troubleshooting |
| [Identity providers and passkeys](identity-providers.md) | How passkeys and OpenID Connect sign-in fit together, what a provider does and doesn't promise, choosing one, setup, common problems |
| [Static websites](static-sites.md) | StaticFiles, error pages, compression, caching and conditional requests, Range, virtual hosts, authentication |
| [Dynamic websites](dynamic-sites.md) | In-process Swift with Router and WebSockets; reverse proxy to local apps (Go example, Laya decision server); Apache `mod_proxy` mapping; production checklist |
| [Benchmarks](benchmarks.md) | Photon against nginx, Apache and Vapor 4 and 5 on HTTP/1.1, HTTP/2 and HTTP/3, Mac and Linux, with sources and dates |
| [Performance notes](performance.md) | What the benchmarks say, with links to the records |

Quick start, from the repository root:

```bash
swift build -c release -j 2 --product photon
.build/release/photon --config Root/http-config.json   # serves Root/Public
curl http://127.0.0.1:8080/
```

Other references: [ROADMAP.md](../ROADMAP.md) (the design, authoritative),
[MIDDLEWARE.md](../MIDDLEWARE.md) (the middleware builder in depth),
[SERVER-COMPARISON.md](../SERVER-COMPARISON.md) and [benchmarks/](../benchmarks/README.md).
