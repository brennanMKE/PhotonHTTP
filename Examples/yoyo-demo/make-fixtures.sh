#!/bin/bash
# Writes the generated files of the yoyo demo site into site/ (they are not in git):
#
#   site/bench/large.bin    100 KiB of "a", as scripts/bench-servers.sh makes it
#   site/bench/1k.bin       1 KiB    of fixed pseudo-random bytes (nothing can compress them)
#   site/bench/1m.bin       1 MiB
#   site/bench/10m.bin      10 MiB
#   site/demo/small.json    about 12 KiB: under 64 KiB, so Photon compresses it once into its cache
#   site/demo/big.json      about 400 KiB, no sidecar: compressed per response
#   site/demo/sidecar.json  the same bytes with sidecar.json.gz and .br next to it (.br only
#                           when the brotli command is installed): served precompressed
#
# The content is the same on every run (fixed seeds), and a file that already has the right
# bytes is left alone, so its modification time, and with it its ETag, stays put.
#
#   Examples/yoyo-demo/make-fixtures.sh [SITE_DIR]
set -euo pipefail
SITE="${1:-$(cd "$(dirname "$0")" && pwd)/site}"
mkdir -p "$SITE/bench" "$SITE/demo"

python3 -I - "$SITE" <<'PY'
import json, os, random, sys

site = sys.argv[1]

def put(path, data):
    path = os.path.join(site, path)
    try:
        with open(path, "rb") as file:
            if file.read() == data:
                return
    except FileNotFoundError:
        pass
    with open(path, "wb") as file:
        file.write(data)
    print("  wrote", os.path.relpath(path, site), len(data))

put("bench/large.bin", b"a" * 102400)
for name, size, seed in (("1k.bin", 1024, 1), ("1m.bin", 1 << 20, 2), ("10m.bin", 10 << 20, 3)):
    put("bench/" + name, random.Random(seed).randbytes(size))

def records(count, seed):
    rng = random.Random(seed)
    paths = ["/", "/index.html", "/assets/site.css", "/assets/site.js", "/docs/guide/overview.html",
             "/docs/guide/http3.html", "/images/hero.png", "/install.sh", "/metrics", "/favicon.ico"]
    protocols = ["HTTP/1.1", "HTTP/2", "HTTP/3"]
    agents = ["curl/8.7.1", "oha/1.8.0", "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) Safari/605.1.15",
              "Mozilla/5.0 (X11; Linux aarch64) Firefox/133.0"]
    rows = []
    for index in range(count):
        rows.append({
            "id": index,
            "time": "2026-12-17T%02d:%02d:%02dZ" % (rng.randrange(24), rng.randrange(60), rng.randrange(60)),
            "client": "100.64.%d.%d" % (rng.randrange(256), rng.randrange(1, 255)),
            "method": "GET" if rng.random() < 0.95 else "HEAD",
            "path": rng.choice(paths),
            "protocol": rng.choice(protocols),
            "status": rng.choice([200] * 16 + [304, 304, 404, 206]),
            "bytes": rng.randrange(14, 120000),
            "duration_us": rng.randrange(8, 900),
            "user_agent": rng.choice(agents),
        })
    return (json.dumps({"note": "Made-up access log records: sample data for the compression demos.",
                        "records": rows}, indent=1) + "\n").encode()

put("demo/small.json", records(48, 10))
big = records(1600, 11)
put("demo/big.json", big)
put("demo/sidecar.json", big)
PY

# Sidecars must be at least as new as the file they stand for, or Photon ignores them. Both
# are written through a redirect for that reason: `brotli -k` and `gzip -k` copy the source's
# modification time but drop its sub-second part, which makes the sidecar older than its source.
cd "$SITE/demo"
if [ ! -f sidecar.json.gz ] || [ sidecar.json -nt sidecar.json.gz ]; then
  gzip -9 -n -c sidecar.json > sidecar.json.gz
  echo "  wrote demo/sidecar.json.gz $(wc -c < sidecar.json.gz | tr -d ' ')"
fi
if command -v brotli >/dev/null 2>&1; then
  if [ ! -f sidecar.json.br ] || [ sidecar.json -nt sidecar.json.br ]; then
    brotli -q 11 -c sidecar.json > sidecar.json.br
    echo "  wrote demo/sidecar.json.br $(wc -c < sidecar.json.br | tr -d ' ')"
  fi
else
  echo "  no brotli command: demo/sidecar.json.br not made (gzip only)" >&2
fi
