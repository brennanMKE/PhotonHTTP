#!/bin/bash
# Deploys the demo site (this folder) to one of its hosts and checks every page.
#
#   Examples/yoyo-demo/deploy.sh [--target yoyo|lumen|haley] [--dry-run] [--no-restart] [--check]
#
#   --target NAME  yoyo (default), lumen or haley; see below.
#   --dry-run      Show what rsync would change in the site folder; change nothing on the host.
#   --no-restart   yoyo only: upload, but leave the running server alone (it reloads what it
#                  can when the config file changes; listener and protocol keys need a restart).
#   --check        Upload nothing: only run the checks against DEPLOY_URL (a local server too).
#
# yoyo (a Raspberry Pi on the tailnet; this folder owns the whole server):
#
#   ~/photon/http-config.json   replaced by this folder's (checked with `photon check` first)
#   ~/photon/users.htpasswd     the demo account for /private/
#   ~/photon/site/              replaced by site/ (rsync --delete)
#
#   The first run keeps what was there as http-config.json.pre-demo and site.pre-demo/, and
#   the photon user unit is restarted. Checks run against http://yoyo.sawfish-byzantine.ts.net:8090.
#   HTTPS (Tailscale certificate in ~/photon/tls, scripts/linux/tailscale-cert.sh) is on :443 of
#   the tailnet address. The user unit can bind 443 only because the binary has a file
#   capability, which replacing ~/photon/bin/photon drops: every yoyo deploy puts it back
#   (sudo setcap cap_net_bind_service=+ep) before restarting. After installing a new binary
#   by hand, run this script (or that setcap) before restarting the unit.
#
# lumen (the public droplet; the demo is one virtual host of a server configured elsewhere,
# see lumen/README.md):
#
#   /srv/demo/                  replaced by site/ (rsync --delete, .well-known/ left alone)
#
#   Only the site is uploaded: no config, no credentials, no restart (Photon sees changed
#   files within a second). Checks run against https://photon-demo.sstools.co.
#
# haley (a Pi Zero 2 W on the tailnet, running the PhotonHTTP .deb; see haley/README.md):
#
#   /srv/photon/                replaced by site/ (rsync --delete); no config, no restart.
#   Checks run against http://haley.sawfish-byzantine.ts.net.
#
# Environment: DEPLOY_HOST, DEPLOY_DIR, DEPLOY_URL and (yoyo) DEPLOY_UNIT replace the target's
# defaults.
#
# File modes: macOS's rsync (openrsync) has no --chmod, and a checkout made under a 077 umask
# has 0600 files, so the upload goes from a staged copy with directories 755 and files 644
# (as scripts/deploy-website.sh does).
set -euo pipefail
cd "$(dirname "$0")"

TARGET=yoyo
DRY=""
RESTART=1
CHECK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --target) TARGET="${2:?--target needs yoyo or lumen}"; shift ;;
    --target=*) TARGET="${1#--target=}" ;;
    --dry-run) DRY=1 ;;
    --no-restart) RESTART="" ;;
    --check) CHECK=1 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $1 (see --help)" >&2; exit 64 ;;
  esac
  shift
done

case "$TARGET" in
  yoyo)
    DEST_HOST="${DEPLOY_HOST:-yoyo}"
    DEST_DIR="${DEPLOY_DIR:-photon}"          # relative to the home folder
    SITE_DIR="$DEST_DIR/site"
    URL="${DEPLOY_URL:-http://yoyo.sawfish-byzantine.ts.net:8090}"
    SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15) ;;
  lumen)
    DEST_HOST="${DEPLOY_HOST:-deploy@lumen}"
    SITE_DIR="${DEPLOY_DIR:-/srv/demo}"
    URL="${DEPLOY_URL:-https://photon-demo.sstools.co}"
    SSH=(ssh -4 -o BatchMode=yes -o ConnectTimeout=15) ;;
  haley)
    DEST_HOST="${DEPLOY_HOST:-haley}"
    SITE_DIR="${DEPLOY_DIR:-/srv/photon}"
    URL="${DEPLOY_URL:-http://haley.sawfish-byzantine.ts.net}"
    SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15) ;;
  *) echo "unknown target: $TARGET (yoyo, lumen or haley)" >&2; exit 64 ;;
esac
UNIT="${DEPLOY_UNIT:-photon}"

if [ -z "$CHECK" ]; then

echo "==> fixtures"
./make-fixtures.sh

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/deploy-yoyo-demo.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
cp -Rp site "$STAGE/site"          # -p keeps times: rsync sends only changed files, ETags stay
cp -p http-config.json users.htpasswd "$STAGE/"
find "$STAGE/site" -type d -exec chmod 755 {} +
find "$STAGE/site" -type f -exec chmod 644 {} +
chmod 644 "$STAGE/http-config.json"
chmod 600 "$STAGE/users.htpasswd"
find "$STAGE" -name .DS_Store -delete
# Public hosts get no 10 MiB file: browsers are capped, but curl is not, and the droplet has
# a monthly transfer quota.
[ "$TARGET" = lumen ] && rm -f "$STAGE/site/bench/10m.bin"

# .well-known/ on the server is never touched: ACME HTTP-01 challenges live there.
SYNC=(rsync -a --delete --exclude .well-known)

if [ -n "$DRY" ]; then
  echo "==> $DEST_HOST:$SITE_DIR (dry run)"
  "${SYNC[@]}" --dry-run --itemize-changes -e "${SSH[*]}" "$STAGE/site/" "$DEST_HOST:$SITE_DIR/"
  [ "$TARGET" = yoyo ] && echo "(http-config.json and users.htpasswd would be replaced too)"
  echo "(dry run: nothing was changed)"
  exit 0
fi

if [ "$TARGET" = yoyo ]; then
  echo "==> keeping the previous site and config (first run only)"
  "${SSH[@]}" "$DEST_HOST" "cd '$DEST_DIR' && { [ -e site.pre-demo ] || [ ! -d site ] || cp -a site site.pre-demo; } && { [ -e http-config.json.pre-demo ] || [ ! -f http-config.json ] || cp -p http-config.json http-config.json.pre-demo; }"
fi

echo "==> $DEST_HOST:$SITE_DIR"
"${SYNC[@]}" -e "${SSH[*]}" "$STAGE/site/" "$DEST_HOST:$SITE_DIR/"
# Again on the server, in case anything there drifted.
"${SSH[@]}" "$DEST_HOST" "find '$SITE_DIR' -path '$SITE_DIR/.well-known' -prune -o -type d ! -perm 755 -exec chmod 755 {} + -o -type f ! -perm 644 -exec chmod 644 {} +"

if [ "$TARGET" = yoyo ]; then
  echo "==> config"
  rsync -a -e "${SSH[*]}" "$STAGE/users.htpasswd" "$DEST_HOST:$DEST_DIR/users.htpasswd"
  rsync -a -e "${SSH[*]}" "$STAGE/http-config.json" "$DEST_HOST:$DEST_DIR/http-config.json.new"
  # Checked under its new name first (same folder, so its relative paths resolve the same way):
  # a config the server would refuse never replaces the one in use.
  "${SSH[@]}" "$DEST_HOST" "cd '$DEST_DIR' && bin/photon check --config http-config.json.new && mv http-config.json.new http-config.json"
  # :443 needs the binary's file capability, which replacing the binary drops: put it back.
  echo "==> port 443 capability"
  "${SSH[@]}" "$DEST_HOST" "/usr/sbin/getcap '$DEST_DIR/bin/photon' | grep -q cap_net_bind_service || sudo -n setcap cap_net_bind_service=+ep '$DEST_DIR/bin/photon'; /usr/sbin/getcap '$DEST_DIR/bin/photon'"
  if [ -n "$RESTART" ]; then
    echo "==> restarting $UNIT"
    "${SSH[@]}" "$DEST_HOST" "systemctl --user restart '$UNIT' && sleep 1 && systemctl --user is-active '$UNIT'"
  fi
fi

fi   # not --check

echo "==> checking $URL"
failed=0
check() {   # check PATH EXPECTED-STATUS [curl options]
  local path="$1" want="$2" got
  shift 2
  got=$(curl -s -m 20 -o /dev/null -w '%{http_code}' "$@" "$URL$path" || true)
  if [ "$got" = "$want" ]; then echo "  $want $path"; else echo "  $path: got $got, expected $want" >&2; failed=1; fi
}
for path in / /load/ /playground/ /bench/ /assets/demo.css /assets/demo.js /assets/favicon.png /assets/logo.png \
            /bench/hello.txt /bench/page.html /bench/large.bin /bench/1k.bin /bench/1m.bin \
            /demo/small.json /demo/big.json /demo/sidecar.json /metrics; do
  check "$path" 200
done
if [ "$TARGET" = lumen ]; then check /bench/10m.bin 404; else check /bench/10m.bin 200; fi
# The pages need these from the server's config, whoever owns it: metrics at /metrics (above),
# Basic auth on /private with the demo account, and this site's own 404 page.
check /private/ 401
check /private/ 200 -u demo:photon
check /no/such/page 404
# lumen's config has no errorPages (its other site has no errors/404.html), so it sends
# Photon's generated page there.
if [ "$TARGET" != lumen ]; then
  curl -s -m 20 "$URL/no/such/page" | grep -q 'nothing at this path' || { echo "  the 404 page is not the site's errors/404.html" >&2; failed=1; }
fi
check /http-config.json 403
[ "$(curl -s -m 20 -o /dev/null -w '%header{server}' "$URL/")" = "Photon" ] || { echo "  no 'server: Photon' header" >&2; failed=1; }

protocol() {   # protocol LABEL EXPECTED-VERSION CURL [curl options]: the HTTP version that answers
  local label="$1" want="$2" tool="$3" got
  shift 3
  got=$("$tool" -s -m 20 -o /dev/null -w '%{http_version} %{http_code}' "$@" "$URL/bench/hello.txt" || true)
  if [ "$got" = "$want 200" ]; then echo "  $label: HTTP/$want"; else echo "  $label: got '$got', expected '$want 200'" >&2; failed=1; fi
}
protocol "HTTP/1.1" 1.1 curl --http1.1
case "$URL" in
  https://*)
    protocol "HTTP/2 (ALPN)" 2 curl --http2
    altsvc=$(curl -s -m 20 -o /dev/null -w '%header{alt-svc}' "$URL/")
    if [ -n "$altsvc" ]; then echo "  alt-svc: $altsvc"; else echo "  no alt-svc header: HTTP/3 is not offered" >&2; failed=1; fi
    H3CURL=""
    for candidate in /opt/homebrew/opt/curl/bin/curl /usr/local/opt/curl/bin/curl curl; do
      if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -V | grep -q HTTP3; then H3CURL="$candidate"; break; fi
    done
    if [ -n "$H3CURL" ]; then protocol "HTTP/3" 3 "$H3CURL" --http3-only
    else echo "  HTTP/3: not checked (no curl with HTTP/3 here; scripts/verify-server.sh says how to get one)"; fi ;;
  *) protocol "HTTP/2 (h2c)" 2 curl --http2-prior-knowledge ;;
esac

for coding in gzip br; do
  [ -f "site/demo/sidecar.json.${coding/gzip/gz}" ] || continue
  got=$(curl -s -m 20 -o /dev/null -H "Accept-Encoding: $coding" -w '%header{content-encoding} %{size_download}' "$URL/demo/sidecar.json")
  want="$coding $(wc -c < "site/demo/sidecar.json.${coding/gzip/gz}" | tr -d ' ')"
  if [ "$got" = "$want" ]; then echo "  sidecar: $got bytes"; else echo "  sidecar.json with $coding: got '$got', expected '$want'" >&2; failed=1; fi
done
[ "$failed" = 0 ] && echo "ok: $URL/" || exit 1
