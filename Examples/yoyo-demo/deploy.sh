#!/bin/bash
# Deploys the yoyo demo (this folder) to the Photon server on yoyo and checks every page.
#
#   Examples/yoyo-demo/deploy.sh [--dry-run] [--no-restart] [--check]
#
#   --dry-run     Show what rsync would change in the site folder; change nothing on the host.
#   --no-restart  Upload, but leave the running server alone (it reloads what it can when the
#                 config file changes; listener and protocol keys need a restart).
#   --check       Upload nothing: only run the checks against DEPLOY_URL (a local server too).
#
# On the host the layout is the one the photon.service user unit already uses:
#
#   ~/photon/http-config.json   replaced by this folder's (checked with `photon check` first)
#   ~/photon/users.htpasswd     the demo account for /private/
#   ~/photon/site/              replaced by site/ (rsync --delete)
#
# The first run keeps what was there as http-config.json.pre-demo and site.pre-demo/.
# Environment: DEPLOY_HOST (default yoyo), DEPLOY_DIR (default photon, relative to the home
# folder), DEPLOY_URL (default http://yoyo.sawfish-byzantine.ts.net:8090), DEPLOY_UNIT
# (default photon, a systemd user unit).
#
# File modes: macOS's rsync (openrsync) has no --chmod, and a checkout made under a 077 umask
# has 0600 files, so the upload goes from a staged copy with directories 755 and files 644
# (as scripts/deploy-website.sh does).
set -euo pipefail
cd "$(dirname "$0")"

DEST_HOST="${DEPLOY_HOST:-yoyo}"
DEST_DIR="${DEPLOY_DIR:-photon}"
URL="${DEPLOY_URL:-http://yoyo.sawfish-byzantine.ts.net:8090}"
UNIT="${DEPLOY_UNIT:-photon}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15)
DRY=""
RESTART=1
CHECK=""
for argument in "$@"; do
  case "$argument" in
    --dry-run) DRY=1 ;;
    --no-restart) RESTART="" ;;
    --check) CHECK=1 ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $argument (see --help)" >&2; exit 64 ;;
  esac
done

echo "==> fixtures"
./make-fixtures.sh

if [ -z "$CHECK" ]; then

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/deploy-yoyo-demo.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
cp -Rp site "$STAGE/site"          # -p keeps times: rsync sends only changed files, ETags stay
cp -p http-config.json users.htpasswd "$STAGE/"
find "$STAGE/site" -type d -exec chmod 755 {} +
find "$STAGE/site" -type f -exec chmod 644 {} +
chmod 644 "$STAGE/http-config.json"
chmod 600 "$STAGE/users.htpasswd"
find "$STAGE" -name .DS_Store -delete

if [ -n "$DRY" ]; then
  echo "==> $DEST_HOST:$DEST_DIR/site (dry run)"
  rsync -a --delete --dry-run --itemize-changes -e "${SSH[*]}" "$STAGE/site/" "$DEST_HOST:$DEST_DIR/site/"
  echo "(dry run: http-config.json and users.htpasswd would be replaced too; nothing was changed)"
  exit 0
fi

echo "==> keeping the previous site and config (first run only)"
"${SSH[@]}" "$DEST_HOST" "cd '$DEST_DIR' && { [ -e site.pre-demo ] || [ ! -d site ] || cp -a site site.pre-demo; } && { [ -e http-config.json.pre-demo ] || [ ! -f http-config.json ] || cp -p http-config.json http-config.json.pre-demo; }"

echo "==> $DEST_HOST:$DEST_DIR/site"
rsync -a --delete -e "${SSH[*]}" "$STAGE/site/" "$DEST_HOST:$DEST_DIR/site/"
"${SSH[@]}" "$DEST_HOST" "find '$DEST_DIR/site' -type d ! -perm 755 -exec chmod 755 {} + -o -type f ! -perm 644 -exec chmod 644 {} +"

echo "==> config"
rsync -a -e "${SSH[*]}" "$STAGE/users.htpasswd" "$DEST_HOST:$DEST_DIR/users.htpasswd"
rsync -a -e "${SSH[*]}" "$STAGE/http-config.json" "$DEST_HOST:$DEST_DIR/http-config.json.new"
# Checked under its new name first (same folder, so its relative paths resolve the same way):
# a config the server would refuse never replaces the one in use.
"${SSH[@]}" "$DEST_HOST" "cd '$DEST_DIR' && bin/photon check --config http-config.json.new && mv http-config.json.new http-config.json"

if [ -n "$RESTART" ]; then
  echo "==> restarting $UNIT"
  "${SSH[@]}" "$DEST_HOST" "systemctl --user restart '$UNIT' && sleep 1 && systemctl --user is-active '$UNIT'"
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
            /bench/hello.txt /bench/page.html /bench/large.bin /bench/1k.bin /bench/1m.bin /bench/10m.bin \
            /demo/small.json /demo/big.json /demo/sidecar.json /metrics; do
  check "$path" 200
done
check /private/ 401
check /private/ 200 -u demo:photon
check /no/such/page 404
check /http-config.json 403
check /bench/hello.txt 200 --http2-prior-knowledge
[ "$(curl -s -m 20 -o /dev/null -w '%header{server}' "$URL/")" = "Photon" ] || { echo "  no 'server: Photon' header" >&2; failed=1; }
for coding in gzip br; do
  [ -f "site/demo/sidecar.json.${coding/gzip/gz}" ] || continue
  got=$(curl -s -m 20 -o /dev/null -H "Accept-Encoding: $coding" -w '%header{content-encoding} %{size_download}' "$URL/demo/sidecar.json")
  want="$coding $(wc -c < "site/demo/sidecar.json.${coding/gzip/gz}" | tr -d ' ')"
  if [ "$got" = "$want" ]; then echo "  sidecar: $got bytes"; else echo "  sidecar.json with $coding: got '$got', expected '$want'" >&2; failed=1; fi
done
[ "$failed" = 0 ] && echo "ok: $URL/" || exit 1
