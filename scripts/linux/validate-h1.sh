#!/bin/bash
# HTTP/1.1 proof-of-concept checks for photon on a Linux host (#0158). Runs ON the host:
#   scripts/linux/validate-h1.sh [PHOTON_BIN] [ROOT_DIR]
# Serves a temporary copy of ROOT_DIR (default Root/Public) plus a 256 MiB file on
# 127.0.0.1 and checks responses with curl. Everything is torn down on exit.
set -uo pipefail
BIN="${1:-$HOME/photon/bin/photon}"
SRC="${2:-$(dirname "$0")/../../Root/Public}"
WORK="$(mktemp -d)"; PORT=$((20000 + RANDOM % 20000)); PID=""
cleanup() { [ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null; sleep 0.5; [ -n "$PID" ] && kill -KILL "$PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
cp -R "$SRC" "$WORK/root"
head -c $((256 << 20)) /dev/urandom > "$WORK/root/big.bin"
pass=0; fail=0
check() { if eval "$2"; then echo "PASS $1"; pass=$((pass+1)); else echo "FAIL $1"; fail=$((fail+1)); fi; }

"$BIN" --host 127.0.0.1 --port "$PORT" --root "$WORK/root" > "$WORK/out.log" 2> "$WORK/err.log" &
PID=$!
for _ in $(seq 1 50); do grep -q "^listening" "$WORK/out.log" && break; sleep 0.1; done
check "listening line" 'grep -q "^listening 127.0.0.1:$PORT" "$WORK/out.log"'
B="http://127.0.0.1:$PORT"
rss() { awk '/VmRSS/{print $2}' /proc/$PID/status; }

check "GET / 200 text/html" '[ "$(curl -s -o /dev/null -w "%{http_code} %{content_type}" $B/)" = "200 text/html; charset=utf-8" ] || curl -s -o /dev/null -w "%{http_code} %{content_type}" $B/ | grep -q "^200 text/html"'
check "body matches index.html" 'curl -s $B/index.html | cmp -s - "$WORK/root/index.html"'
check "HEAD has no body, has length" '[ "$(curl -sI $B/index.html | grep -ic "^content-length: $(stat -c %s "$WORK/root/index.html")")" = 1 ] && [ -z "$(curl -s -X HEAD --max-time 2 $B/index.html)" ]'
check "404 for a missing file" '[ "$(curl -s -o /dev/null -w "%{http_code}" $B/nope.html)" = 404 ]'
check "405 with Allow for POST" 'curl -s -i -X POST --data x $B/index.html | grep -qi "^allow:"'
ETAG=$(curl -sI $B/index.html | awk -F": " "tolower(\$1)==\"etag\"{print \$2}" | tr -d "\r")
check "If-None-Match -> 304" '[ "$(curl -s -o /dev/null -w "%{http_code}" -H "If-None-Match: $ETAG" $B/index.html)" = 304 ]'
check "Range -> 206 with the right bytes" '[ "$(curl -s -r 100-199 $B/big.bin | cmp -s - <(tail -c +101 "$WORK/root/big.bin" | head -c 100) && echo ok)" = ok ] && [ "$(curl -s -o /dev/null -w "%{http_code}" -r 0-9 $B/big.bin)" = 206 ]'
check "keep-alive reuses one connection for 3 requests" '[ "$(curl -sv -o /dev/null -o /dev/null -o /dev/null $B/ $B/index.html $B/ 2>&1 | grep -ci "re-\{0,1\}using existing")" -ge 2 ]'
check "pipelined requests both answered" '[ "$(exec 3<>/dev/tcp/127.0.0.1/$PORT; printf "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /index.html HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n" >&3; timeout 5 cat <&3 | grep -c "^HTTP/1.1 200")" = 2 ]'
RSS0=$(rss)
check "256 MiB download intact" '[ "$(curl -s $B/big.bin | sha256sum | cut -d" " -f1)" = "$(sha256sum "$WORK/root/big.bin" | cut -d" " -f1)" ]'
RSS1=$(rss)
echo "     RSS before/after 256 MiB download: ${RSS0} kB / ${RSS1} kB"
check "flat memory on the large file (<64 MiB growth)" '[ $((RSS1 - RSS0)) -lt 65536 ]'
check "slow-header client is closed by the server" '[ "$(exec 3<>/dev/tcp/127.0.0.1/$PORT; printf "GET / HTTP/1.1\r\nHo" >&3; S=$(date +%s); timeout 70 cat <&3 >/dev/null; echo $(( $(date +%s) - S )))" -lt 65 ]'
check "2000 requests, 50 in parallel, all 200" '[ "$(seq 1 2000 | xargs -P 50 -I{} curl -s -o /dev/null -w "%{http_code}\n" $B/index.html | grep -c ^200)" = 2000 ]'
FDS=$(ls /proc/$PID/fd | wc -l)
echo "     open descriptors after load: $FDS"
check "no descriptor leak (<64 open)" '[ "$FDS" -lt 64 ]'
kill -TERM $PID; wait $PID; CODE=$?; PID=""
check "SIGTERM exits 0" '[ "$CODE" = 0 ]'
echo "---- stderr ----"; cat "$WORK/err.log"
echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
