#!/bin/bash
# Deploys Website/ to the host that serves photon-http.sstools.co and swift.sstools.co (the
# DigitalOcean droplet lumen, /srv/site), then checks every local link on both names.
#
#   scripts/deploy-website.sh [--dry-run]
#
# Run scripts/build-website.sh first. File modes: macOS's rsync (openrsync) has no --chmod, and
# a checkout made under a 077 umask has 0600 files, which the server cannot read (403, as on
# 2026-12-17 and 2026-12-18). So the upload goes from a staged copy with directories 755 and
# files 644, and the modes are set again on the server after the upload.
# .well-known/ on the server is left alone: certbot's HTTP-01 challenges live there.
set -euo pipefail
cd "$(dirname "$0")/.."

DEST_HOST="${DEPLOY_HOST:-deploy@lumen.sstools.co}"
DEST_DIR="${DEPLOY_DIR:-/srv/site}"
SITES=(https://photon-http.sstools.co https://swift.sstools.co)
SSH=(ssh -4 -o BatchMode=yes -o ConnectTimeout=15)
DRY=()
NOTE=""
if [ "${1:-}" = "--dry-run" ]; then DRY=(--dry-run --itemize-changes); NOTE=" (dry run)"; fi

[ -f Website/index.html ] || { echo "no Website/index.html: run scripts/build-website.sh" >&2; exit 1; }

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/deploy-website.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
cp -Rp Website/ "$STAGE/site"   # -p keeps times, so rsync sends only changed files
find "$STAGE/site" -type d -exec chmod 755 {} +
find "$STAGE/site" -type f -exec chmod 644 {} +

echo "==> $DEST_HOST:$DEST_DIR$NOTE"
rsync -a --delete --exclude .well-known ${DRY[@]+"${DRY[@]}"} -e "${SSH[*]}" "$STAGE/site/" "$DEST_HOST:$DEST_DIR/"
[ -n "$NOTE" ] && exit 0

# Again on the server, in case anything there drifted.
"${SSH[@]}" "$DEST_HOST" "find '$DEST_DIR' -path '$DEST_DIR/.well-known' -prune -o -type d ! -perm 755 -exec chmod 755 {} + -o -type f ! -perm 644 -exec chmod 644 {} +"

echo "==> checking links"
python3 -I - "${SITES[@]}" <<'EOF'
import re, sys, urllib.request, urllib.parse
failed = False
for base in sys.argv[1:]:
    seen, todo, bad = set(), [base + "/"], []
    while todo:
        url = todo.pop()
        if url in seen:
            continue
        seen.add(url)
        try:
            response = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "deploy-website"}), timeout=20)
            body = response.read()
        except Exception as error:
            bad.append((url, str(error)))
            continue
        if "html" not in response.headers.get("Content-Type", ""):
            continue
        for link in re.findall(rb'(?:href|src)="([^"#]+)', body):
            link = urllib.parse.urljoin(url, link.decode())
            if link.startswith(base) and link not in seen:
                todo.append(link)
    print(f"  {base}: {len(seen)} URLs, {len(bad)} broken")
    for url, error in bad:
        print(f"    {url}: {error}")
    failed = failed or bool(bad)
sys.exit(1 if failed else 0)
EOF
