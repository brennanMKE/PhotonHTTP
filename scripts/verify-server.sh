#!/bin/bash
# Shows which web server answers a URL and checks that it serves HTTP/1.1, HTTP/2 and
# HTTP/3 (QUIC) (#0245). Anyone can run it; it only sends GET requests with curl.
#
#   scripts/verify-server.sh [options] [URL]
#
#   URL             An https:// URL. Default: https://photon-http.sstools.co/
#   -k, --insecure  Accept a certificate that does not verify (a local test server).
#   --curl PATH     The curl to use. Default: the first curl found that supports HTTP/3
#                   (Homebrew's, then the one on PATH).
#   -h, --help      This help.
#
# Exit status: 0 when every protocol was checked and works, 1 when a check failed,
# 2 when HTTP/3 could not be checked because no curl with HTTP/3 support was found.
#
# HTTP/3 needs a curl built with HTTP/3: macOS's /usr/bin/curl is not. `brew install curl`
# installs one (/opt/homebrew/opt/curl/bin/curl); on Linux, a distribution's curl may or may
# not have it (`curl -V` lists HTTP3 in its features when it does).
set -uo pipefail

DEFAULT_URL="https://photon-http.sstools.co/"
URL=""
INSECURE=()
CURL=""
TIMEOUT=10

usage() { sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case "$1" in
    -k|--insecure) INSECURE=(--insecure) ;;
    --curl) CURL="${2:?--curl needs a path}"; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown option: $1 (see --help)" >&2; exit 64 ;;
    *) [ -z "$URL" ] || { echo "only one URL, please" >&2; exit 64; }; URL="$1" ;;
  esac
  shift
done
URL="${URL:-$DEFAULT_URL}"
case "$URL" in
  https://*) ;;
  http://*) echo "HTTP/2 and HTTP/3 need TLS here: give an https:// URL" >&2; exit 64 ;;
  *) URL="https://$URL" ;;
esac

HOSTPORT=${URL#https://}; HOSTPORT=${HOSTPORT%%/*}
HOST=${HOSTPORT%%:*}; PORT=443
[ "$HOSTPORT" != "$HOST" ] && PORT=${HOSTPORT##*:}

has_http3() { "$1" -V 2>/dev/null | grep -qiE '^Features:.*HTTP3'; }

if [ -z "$CURL" ]; then
  for candidate in /opt/homebrew/opt/curl/bin/curl /usr/local/opt/curl/bin/curl /home/linuxbrew/.linuxbrew/opt/curl/bin/curl "$(command -v curl 2>/dev/null)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    [ -z "$CURL" ] && CURL="$candidate"              # any curl, for HTTP/1.1 and HTTP/2
    if has_http3 "$candidate"; then CURL="$candidate"; break; fi
  done
fi
[ -n "$CURL" ] && [ -x "$CURL" ] || { echo "curl not found" >&2; exit 1; }

if [ -t 1 ]; then GREEN=$'\e[32m'; RED=$'\e[31m'; YELLOW=$'\e[33m'; BOLD=$'\e[1m'; RESET=$'\e[0m'
else GREEN=""; RED=""; YELLOW=""; BOLD=""; RESET=""; fi

FAILED=0
SKIPPED=0
pass() { printf '  %-10s %s%s%s  %s\n' "$1" "$GREEN" "pass" "$RESET" "$2"; }
fail() { printf '  %-10s %s%s%s  %s\n' "$1" "$RED" "FAIL" "$RESET" "$2"; FAILED=1; }
skip() { printf '  %-10s %s%s%s  %s\n' "$1" "$YELLOW" "skip" "$RESET" "$2"; SKIPPED=1; }

# One request: prints "<http_version> <status> <remote_ip>", headers to $2.
request() {
  local flag="$1" headers="$2"
  "$CURL" -sS ${INSECURE[@]+"${INSECURE[@]}"} "$flag" --max-time "$TIMEOUT" -o /dev/null -D "$headers" \
    -w '%{http_version} %{http_code} %{remote_ip}' "$URL" 2>"$headers.err"
}

header() { grep -i "^$1:" "$2" 2>/dev/null | tail -1 | cut -d: -f2- | tr -d '\r' | sed 's/^ *//'; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/verify-server.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

echo "${BOLD}$URL${RESET}"
echo "  curl: $CURL ($("$CURL" -V | head -1 | cut -d' ' -f1-2))"
echo

echo "${BOLD}Protocols${RESET}"
check() {
  local name="$1" flag="$2" want="$3" file="$TMP/h$3" out version status ip
  out=$(request "$flag" "$file") || {
    local why; why=$(tr -d '\n' < "$file.err" | sed 's/^curl: //')
    [ "$want" = 3 ] && case "$why" in *"timed out"*) why="$why: no QUIC answer (is UDP $PORT open, and is HTTP/3 on?)" ;; esac
    fail "$name" "$why"; return; }
  read -r version status ip <<<"$out"
  if [ "$version" != "$want" ]; then
    fail "$name" "the server answered with HTTP/$version (status $status)"
  elif [ "$status" -ge 400 ] 2>/dev/null; then
    fail "$name" "HTTP/$version, but status $status"
  else
    pass "$name" "HTTP/$version, status $status, from $ip"
  fi
}
check "HTTP/1.1" --http1.1 1.1
check "HTTP/2" --http2 2
if has_http3 "$CURL"; then
  check "HTTP/3" --http3-only 3
else
  skip "HTTP/3" "this curl has no HTTP/3 support (brew install curl, or pass --curl PATH)"
fi
echo

# The identity headers, from whichever response arrived (HTTP/2 first).
for file in "$TMP/h2" "$TMP/h1.1" "$TMP/h3"; do
  [ -s "$file" ] && { HEADERS="$file"; break; }
done
echo "${BOLD}Server${RESET}"
if [ -n "${HEADERS:-}" ]; then
  server=$(header server "$HEADERS")
  altsvc=$(header alt-svc "$HEADERS")
  via=$(header via "$HEADERS")
  printf '  %-10s %s\n' "server" "${server:-(none sent)}"
  printf '  %-10s %s\n' "alt-svc" "${altsvc:-(none: browsers will not find HTTP/3 on their own)}"
  [ -n "$via" ] && printf '  %-10s %s (a proxy or CDN is in front of the origin)\n' "via" "$via"
else
  echo "  no response"
fi

# The certificate, when openssl is available.
if command -v openssl >/dev/null 2>&1; then
  cert=$(echo | openssl s_client -connect "$HOST:$PORT" -servername "$HOST" 2>/dev/null \
         | openssl x509 -noout -issuer -enddate 2>/dev/null)
  if [ -n "$cert" ]; then
    issuer=$(echo "$cert" | sed -n 's/^issuer= *//p' | sed -n 's/.*O *= *\([^,/]*\).*/\1/p')
    [ -n "$issuer" ] && printf '  %-10s %s\n' "issuer" "$issuer"
    printf '  %-10s %s\n' "expires" "$(echo "$cert" | sed -n 's/^notAfter=//p')"
  fi
fi
echo

if [ "$FAILED" -ne 0 ]; then echo "${RED}Some checks failed.${RESET}"; exit 1; fi
if [ "$SKIPPED" -ne 0 ]; then echo "${YELLOW}HTTP/1.1 and HTTP/2 work; HTTP/3 was not checked.${RESET}"; exit 2; fi
echo "${GREEN}HTTP/1.1, HTTP/2 and HTTP/3 all work.${RESET}"
