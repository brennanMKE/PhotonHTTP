# Docs

| Document | Purpose |
|---|---|
| [../README.md](../README.md) | Front page: what the server does, quick start |
| [guide/](guide/README.md) | Developer guides: architecture, choosing components, running on a Mac (full config reference), Let's Encrypt certificates (`tls.acme`, [guide/acme.md](guide/acme.md)), static and dynamic sites, performance |
| [SERVER-COMPARISON.md](SERVER-COMPARISON.md) | New server vs nginx, Apache, Caddy, lighttpd, h2o (and the legacy server, until #0086) |
| [PROGRESS.md](PROGRESS.md) | Milestone status |
| [ROADMAP.md](ROADMAP.md) | Current architecture and milestone plan (authoritative) |
| [HTTP2.md](HTTP2.md) | Earlier HTTP/2 plan; superseded except its limits table and DoS list |
| [BLOCKING-WORK.md](BLOCKING-WORK.md) | How to run blocking calls (file syscalls, C libraries, handler code) off the event loops: `runBlocking` and `BlockingPool` (#0205) |
| [RELEASING.md](RELEASING.md) | Release runbook: GitHub release, Linux packages, Homebrew and the website |
| [MIDDLEWARE.md](MIDDLEWARE.md) | Middleware builder, `RequestContext` and server components (#0083) |
| [PROJECT.md](PROJECT.md) | Historical: original description of the deleted legacy server |
| [TODO.md](TODO.md) | Historical: original to-do list; superseded by `issues/` |
| `notes/` | Technical findings (e.g. Span availability; the dropped SIMD/Accelerate experiment in `notes/simd-accelerate.md`) |
| `spikes/` | Spike reports (e.g. QUIC) |
| `benchmarks/` | Per-milestone benchmark results |

Scripts live in `../scripts/` and can be run from any directory:

| Script | Purpose |
|---|---|
| `guarded.sh` | Run a command with a timeout and kill it if a system prompt appears (see AGENTS.md) |
| `bench-compare.sh` | Benchmark the new server against nginx, Apache, Caddy, lighttpd and h2o (loopback only) |
| `bench-baseline.sh` | Load and large-download memory benchmark of the shipped server against the M0 legacy baseline |
| `milestone-check.sh` | End-of-milestone debug and release tests plus micro benchmarks |
| `build.sh` | Release build of the `photon` executable |
| `run.sh` | Run the server in debug with `Root/http-config.json` (127.0.0.1:8080); extra arguments are passed on |
| `bg.sh` | Run the release server in the background with `Root/http-config.json`, logging to `server.log` |
| `sigint.sh` / `sigterm.sh` | Send SIGINT / SIGTERM to whatever listens on `PORT` (default 8080) |
| `acme-deploy-hook.sh` | Install a renewed Let's Encrypt certificate: PEM to PKCS#12, atomic replace, `photon reload`; a certbot, lego or acme.sh hook (see guide/running-on-a-mac.md) |
| `list-ports.sh` | List ports used by running PhotonHTTP processes |
| `run-autobahn-*.sh` | Autobahn WebSocket test suite (needs Docker / `wstest`) |
| `commands.txt` | Handy manual curl checks |

Examples:

| Path | Purpose |
|---|---|
| `Examples/go-api` | Stdlib-only Go REST API (`/api/health`, `/api/items`, `/api/echo`) used as the upstream for the reverse proxy (M17). `cd Examples/go-api && go run .` |
| `Examples/custom-server` | A separate Swift package composing StaticFiles, Router, WebSockets, Compression and AccessLog from the library products |
| `Root/http-config.proxy.json` | Static site at `/` plus `/api` proxied to the Go app (with TLS and HTTP/3) |
| `Root/http-config.acme.json` | A public server whose certificate comes from Let's Encrypt staging (`tls.acme`, names from `hosts`, HTTP redirected to HTTPS); see guide/acme.md |
