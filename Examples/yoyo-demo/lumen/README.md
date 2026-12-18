# The demo on lumen: https://photon-demo.sstools.co

The same site as on yoyo, served as a second **virtual host** by the Photon that already
serves photon-http.sstools.co and swift.sstools.co on lumen (the DigitalOcean droplet: 1 vCPU,
512 MB, x86_64, Ubuntu 24.04). Public internet, HTTPS with HTTP/1.1, HTTP/2 and HTTP/3.

This folder holds notes only. **The server's `http-config.json` on lumen is not kept here**
and `deploy.sh` never writes it: it belongs to whoever runs that server.

## Deploy the site

```bash
Examples/yoyo-demo/deploy.sh --target lumen --dry-run   # what would change in /srv/demo
Examples/yoyo-demo/deploy.sh --target lumen             # upload, then check every page
Examples/yoyo-demo/deploy.sh --target lumen --check     # only the checks
```

It makes the fixtures, stages `site/` with 755/644 modes, and runs
`rsync -a --delete --exclude .well-known` to `deploy@lumen:/srv/demo/` over `ssh -4`. Nothing
else on the host is touched and nothing is restarted: Photon re-checks a cached file at most
once a second, so new files are served at once. Then it requests every page from
`https://photon-demo.sstools.co` and checks the statuses, the `server` and `alt-svc` headers,
HTTP/1.1, HTTP/2 and (with a curl that has it) HTTP/3, and the sidecars.

## What the site needs from the server's config

The pages are static, but they call these, so the host entry for `photon-demo.sstools.co` only
works when the server's config has them. With `hosts`, the keys are top-level and apply to
every site on the server:

| The pages use | Config | Without it |
|---|---|---|
| `/metrics` | `"accessLog": {"metrics": "/metrics"}` (with `"path": null` for no log lines, or the log the server already writes) | The live page says "no answer"; the load test shows only the browser's side |
| `/private/` with `demo` / `photon` | an `auth` area for `/private` whose credential file has the line in [`../users.htpasswd`](../users.htpasswd) | The playground's auth buttons show `200` or `404` instead of `401` and `429` |
| compressed JSON and sidecars | `"compression": true` | The compression table shows "none" for every file |
| the site's `errors/404.html` | `"errorPages": {"404": "errors/404.html"}` | The generated `404` page; fine, but `deploy.sh` reports it |
| `alt-svc`, HTTP/3 | `tls` and `"http3": true` | The pages stay on HTTP/2 and say so |

Things that follow from the keys being server-wide:

- `/metrics` and `/private/` answer on **every** host name of the server, and the counters on
  the live page cover all its sites, not only the demo.
- `errorPages` files are looked up in each site's root, then in the top-level `root`. Every
  site needs its own `errors/404.html`, or the top-level `root` must have one: a file found in
  neither stops the server at startup.
- With an `auth` area, a path holding `..` answers `401` rather than `403`, on every site.
- All names share the one TLS identity: the certificate must cover `photon-demo.sstools.co`.

## What the pages do differently here

`site/assets/demo.js` reads `location`: on `photon-demo.sstools.co`, and on any HTTPS origin
that is not yoyo, the pages limit their own traffic, because the droplet has one core and a
monthly transfer quota:

- **Load test**: at most 5,000 requests, 16 in flight and 32 MiB of responses a run (so 100 KiB
  files get about 320 requests, 1 MiB files 32). On yoyo: 200,000 and 256.
- **Download speed**: 1 MiB instead of 10 MiB.
- **Live page**: stops scraping while the tab is hidden (everywhere) and pauses itself after
  ten minutes (here).
- **Bench fixtures**: shows the TLS commands (HTTP/2, HTTP/3) instead of h2c, 3-second runs
  of the small files, and asks people not to aim long runs at it.

These limits are in the page, so they bind a browser, not `oha` or `curl`. `/bench/10m.bin`
is still served. If that matters, leave it out of `/srv/demo`, or rely on the server's own
limits (`maxConnections`, the HTTP/2 `abuseLimits`).
