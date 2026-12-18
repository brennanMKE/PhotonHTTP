# yoyo-demo: a live demo and test bench for the stock `photon`

A site that shows a running Photon from the inside and gives Linux tuning work a ready target.
It is not the project website. It runs in two places:

- **yoyo** (a Raspberry Pi 5 on the tailnet, Debian 13, aarch64):
  <http://yoyo.sawfish-byzantine.ts.net:8090/>, cleartext HTTP/1.1 and h2c, with the
  `http-config.json` in this folder.
- **lumen** (a DigitalOcean droplet, 1 vCPU, 512 MB, x86_64): <https://photon-demo.sstools.co/>,
  public, HTTPS with HTTP/2 and HTTP/3, as a second virtual host of the server that serves the
  project website. Notes: [`lumen/README.md`](lumen/README.md).

The pages find out which one they are on from `location` (`P.host` in `site/assets/demo.js`),
name the machine, and on a public HTTPS origin keep their own traffic small. Anywhere else
they say "this server".

Everything is static files plus one `http-config.json`, served by the unmodified `photon`
binary. The pages are plain HTML, CSS and JavaScript with no libraries and nothing loaded from
another host; they only fetch from the server that served them.

| Path | What it is |
|---|---|
| `/` | **Live**: requests per second, time in the server (mean, p50, p99 and the histogram), open connections, bytes out and status classes, read from `/metrics` once a second; a button that sends 600 requests; how the page itself was served (protocol of the page and of requests now, `server`, `alt-svc`) |
| `/load/` | **Load test** from the browser: N requests, C in flight, for a chosen file. Shows the browser's latency next to the server's own (the `/metrics` difference over the run) in the same buckets, and keeps a table of runs |
| `/playground/` | **Playground**: buttons that send real requests and print the status and every response header: `ETag`/`304`/`412`, ranges (`206`, `416`, `If-Range`), compression (file cache, sidecar, per response, not at all), error pages, `403` for dotfiles and the config, `405`, `400`, Basic auth (`401`, then `429` after ten failures), a 10 MiB download |
| `/bench/` | **Bench fixtures**: `hello.txt` (14 B), `page.html` (626 B) and `large.bin` (100 KiB), the files of `scripts/bench-servers.sh`, plus 1 KiB, 1 MiB and 10 MiB of random bytes, with `oha` and `curl` commands for HTTP/1.1 and h2c |
| `/metrics` | The Prometheus text of the access log's metrics |
| `/private/` | A page behind Basic auth (`demo` / `photon`) |
| `/demo/` | JSON sample data for the compression demos |

## What the config turns on (yoyo)

[`http-config.json`](http-config.json), relative to what yoyo ran before (`root`, `host`,
`port` and h2c are unchanged):

- `compression: true`: gzip, Brotli and deflate; small files compressed once into the file
  cache, `.gz`/`.br` sidecars served as they are, the rest compressed per response.
- `caching.maxAge: 60` (default 3600), so a redeploy shows up within a minute.
- `errorPages`: the site's own `errors/404.html`; other statuses keep the generated page.
- `accessLog: {"path": null, "metrics": "/metrics"}`: metrics only. No log lines are written,
  so a load test cannot fill the disk.
- `auth`: Basic for `/private`, from `users.htpasswd` next to the config (outside `site/`).
  The account is a public demo account; its hash was made with
  `printf 'photon\n' | sws-bench hash-password --user demo`.
- `http2.cleartext: true`: h2c with prior knowledge on the same port. Browsers do not use it
  (they want TLS for HTTP/2), so the pages run over HTTP/1.1; `curl --http2-prior-knowledge`
  and `oha --http2` do.

There is no TLS on this listener, so no HTTP/3 and no Brotli from browsers (they offer `br`
only over HTTPS; curl can ask for it). The pages read the protocol from the browser and need
no change when TLS is added.

## Run it locally

```bash
Examples/yoyo-demo/make-fixtures.sh       # the generated files (not in git), same bytes every run
swift build -j 2 --product photon
.build/debug/photon --config Examples/yoyo-demo/http-config.json --host 127.0.0.1 --port 8090
# http://127.0.0.1:8090/
DEPLOY_URL=http://127.0.0.1:8090 Examples/yoyo-demo/deploy.sh --check    # every page and endpoint
```

`--host` overrides the config's tailnet address. The server writes `run/status.json` in this
folder (ignored by git).

## Deploy to yoyo

```bash
Examples/yoyo-demo/deploy.sh --dry-run    # what would change in ~/photon/site; changes nothing
Examples/yoyo-demo/deploy.sh              # upload, check the config, restart, check every page
```

The script makes the fixtures, stages a copy with 755/644 modes, and on the host (`yoyo`,
folder `~/photon`, the layout the `photon.service` user unit already uses):

1. keeps the previous `site/` and `http-config.json` as `site.pre-demo/` and
   `http-config.json.pre-demo` (first run only);
2. replaces `site/` (`rsync --delete`) and `users.htpasswd`;
3. uploads the config as `http-config.json.new`, runs `bin/photon check` on it, and only then
   moves it into place;
4. restarts the unit (`systemctl --user restart photon`; `--no-restart` skips it);
5. requests every page from the Mac and checks the statuses, the `server` header, HTTP/1.1,
   h2c and that the sidecars are served.

`deploy.sh --target lumen` uploads only `site/` to `/srv/demo` on lumen and runs the checks
over HTTPS: see [`lumen/README.md`](lumen/README.md).

To go back: `mv site site.demo && mv site.pre-demo site && mv http-config.json.pre-demo
http-config.json && systemctl --user restart photon` in `~/photon` on yoyo.

`DEPLOY_HOST`, `DEPLOY_DIR`, `DEPLOY_URL` and `DEPLOY_UNIT` change the target. The site is
about 12.5 MiB (10 MiB of it is `bench/10m.bin`).

## Things to know

- **`/metrics` is open** to anyone who can reach the listener (the tailnet). It holds counts
  and latencies, no paths or addresses. Add an `auth` area for `/metrics` to close it; the
  live and load pages then need credentials too.
- **Metrics cost a little on every request** (relaxed atomic adds on the connection's own
  counters). For a benchmark gate, use a config without `accessLog`, or
  `scripts/bench-servers.sh`, which starts its own servers on loopback.
- **Sidecars must not be older than their source**, to the nanosecond. `brotli -k` and
  `gzip -k` copy the source's modification time without its sub-second part (whole seconds
  and microseconds on macOS), so their output is older than the source and Photon ignores it.
  `make-fixtures.sh` writes sidecars through a redirect instead (`brotli -c file > file.br`).
  Sidecars are looked up when a file enters the cache: after replacing only a sidecar, touch
  the source or restart.
- **A path with `..` answers `401`, not `403`,** on this config: with an `auth` area, any
  `..` segment counts as protected.
- **The browser load test measures the browser's path.** Six connections per host over
  HTTP/1.1 and rounded clocks; use `oha` for capacity.
- **The live page stops scraping while its tab is hidden.**
