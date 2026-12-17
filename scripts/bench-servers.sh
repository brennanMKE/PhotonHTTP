#!/bin/bash
# Compare Photon, Vapor 4, Vapor 5, nginx, Apache and Caddy serving the same files on loopback, on macOS
# or Linux. Prints one TSV row per server and case (medians), plus a header of machine facts.
#
#   scripts/bench-servers.sh [duration_seconds] [repeats] > result.tsv
#
# Every binary comes from the environment, so the script runs unchanged on the Mac, the Pi and
# the droplet (docs/benchmarks/compare-platforms.md says how each was built):
#   PHOTON   photon executable              VAPOR4 / VAPOR5  VaporBench executables
#   NGINX    nginx executable               APACHE           httpd / apache2 executable
#   APACHE_MODULES  directory of Apache's mod_*.so          OHA  oha executable
#   CADDY    caddy executable (only when SERVERS names caddy; it serves h1, h2c and h3)
#   INDEX_HTML  the 626-byte page (Root/Public/index.html)
#   SERVERS  subset to run (default: photon vapor4 vapor5 nginx apache)
#   CASES    default "small:keepalive:16 small:keepalive:64 page:keepalive:16 large:keepalive:16 page:close:16"
#   PROTO    h1 (default), h2c (HTTP/2 with prior knowledge, no TLS) or h3 (HTTP/3, TLS 1.3)
#            For h2c and h3 a case's middle field is pN: N parallel streams per connection
#            (oha -p), so c=16 with p8 keeps 128 requests in flight on 16 connections.
#   IDENTITY folder with cert.pem, key.pem and server.p12 (scripts/make-test-identity.sh), for h3
#   VAPOR5H3 Vapor 5 built with the UnstableHTTP3 trait (Benchmarks/vapor5-h3), for h3
#   PHOTON_HTTP3  Photon's "http3" value for h3 (default true), e.g. '{"engine": "ngtcp2"}' on
#            macOS (a build with the NGTCP2 trait) or '{"engineThreads": 4}' on Linux (#0186)
#   CONTENTION=1  the milestone contention gate (docs/PERFORMANCE.md, #0195): CASES become
#            keep-alive and Connection: close at c=16 and c=64 (small file). For h2c and h3
#            keep-alive is p1 (one stream per connection) and close opens a connection per
#            request. Read the cpu_us_req column: server CPU per request must not grow from
#            c=16 to c=64; if it does, something is contended (profile it, docs/PRIORITY.md).
#   H3CLIENT oha (default) or sws-bench: the HTTP/3 load client (#0218). oha reuses QUIC
#            connections even with --disable-keepalive; `sws-bench h3load` (SWSBENCH, an
#            sws-bench built with --traits default,NGTCP2) opens a new connection per request
#            for the newconn mode (and for close), full TLS 1.3 + QUIC handshake each time. With
#            CONTENTION=1 its cases are p1, newconn and resume at c=16 and c=64. resume is
#            newconn with TLS session resumption (`h3load --resume`, #0223): each client thread
#            offers the newest session ticket it received. nginx issues tickets by default
#            (ssl_session_tickets on, one key per SSL_CTX shared by its workers); the config
#            says so explicitly.
#   NGINX_SENDFILE  on (default) or off. Over HTTP/2 on Linux, nginx with sendfile on stalls
#            about 40 ms (a delayed ACK) on every small response, so h2c is run both ways.
#
# Neither Vapor serves HTTP/2 without TLS (Vapor 4: "Plaintext HTTP/2 (h2c) not yet supported";
# Vapor 5 throws tlsRequired), and only Photon, nginx and Vapor 5 serve HTTP/3, so the default
# SERVERS are photon nginx apache for h2c and photon nginx vapor5 for h3.
#
# Every server serves the same folder from disk: hello.txt (14 bytes), index.html (626 bytes)
# and large.bin (100 KiB), binds 127.0.0.1 on a free port, and logs no requests. nginx and
# Apache have their per-connection keep-alive request limits lifted (otherwise they close every
# 1000 / 100 requests and the client reconnects); nothing else is tuned. Each case runs
# `repeats` times with servers interleaved; the median run by req/s is reported.
#
# client_us_req is the load client's CPU time (user + system, from bash's time) per request.
# cpu_us_req is the server's CPU time (user + system, its worker processes included) during the
# run divided by the requests it answered, in microseconds; load1 is the 1-minute load average
# when the run ended. Both come from the median run. slow (sws-bench h3load only) is the number of
# requests that took 900 ms or more in the median run: a lost first-flight datagram (#0219, #0221).
set -o pipefail
DUR="${1:-10}"
REPS="${2:-3}"
PROTO="${PROTO:-h1}"
case $PROTO in
  h1) DEF_SERVERS="photon vapor4 vapor5 nginx apache"
      DEF_CASES="small:keepalive:16 small:keepalive:64 page:keepalive:16 large:keepalive:16 page:close:16" ;;
  h2c) DEF_SERVERS="photon nginx apache"
      DEF_CASES="small:p1:16 small:p1:64 page:p1:16 large:p1:16 small:p8:16" ;;
  h3) DEF_SERVERS="photon nginx vapor5"
      DEF_CASES="small:p1:16 small:p1:64 page:p1:16 large:p1:16 small:p8:16" ;;
  *) echo "PROTO must be h1, h2c or h3" >&2; exit 2 ;;
esac
if [ -n "$CONTENTION" ]; then
  case $PROTO in
    h1) DEF_CASES="small:keepalive:16 small:keepalive:64 small:close:16 small:close:64" ;;
    *) DEF_CASES="small:p1:16 small:p1:64 small:close:16 small:close:64" ;;
  esac
  [ "$PROTO" = h3 ] && [ "${H3CLIENT:-oha}" = sws-bench ] && DEF_CASES="small:p1:16 small:p1:64 small:newconn:16 small:newconn:64 small:resume:16 small:resume:64"
fi
SERVERS="${SERVERS:-$DEF_SERVERS}"
CASES="${CASES:-$DEF_CASES}"
OHA="${OHA:-oha}"
H3CLIENT="${H3CLIENT:-oha}"
SWSBENCH="${SWSBENCH:-sws-bench}"
case $H3CLIENT in
  oha) ;;
  sws-bench) [ "$PROTO" = h3 ] || { echo "H3CLIENT=sws-bench needs PROTO=h3" >&2; exit 2; } ;;
  *) echo "H3CLIENT must be oha or sws-bench" >&2; exit 2 ;;
esac
WORK="$(mktemp -d "${TMPDIR:-/tmp}/bench-servers.XXXXXX")"
PIDS=()
OS="$(uname -s)"

cleanup() {
  for p in "${PIDS[@]}"; do kill -TERM "$p" 2>/dev/null; done
  sleep 1
  for p in "${PIDS[@]}"; do kill -KILL "$p" 2>/dev/null; done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM   # exit runs cleanup; a trap that returned would let the script go on

# A port free for both TCP and UDP (HTTP/3 listens on UDP, its TLS fallback on TCP).
free_port() { python3 -c '
import socket
while True:
    t = socket.socket(); t.bind(("127.0.0.1", 0)); p = t.getsockname()[1]
    u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    try:
        u.bind(("127.0.0.1", p))
    except OSError:
        t.close(); u.close(); continue
    t.close(); u.close(); print(p); break'; }
SCHEME=http; OHA_PROTO=()
case $PROTO in
  h2c) OHA_PROTO=(--http-version 2) ;;
  h3) SCHEME=https; OHA_PROTO=(--http-version 3 --insecure) ;;
esac
# fetch_ok port file: succeeds if the server returns the file over $PROTO. curl compares h1 and
# h2c bodies byte for byte (and fails h2c if the reply was not HTTP/2); for h3, oha checks
# status 200 and the size.
fetch_ok() {
  local url="$SCHEME://127.0.0.1:$1/$2"
  case $PROTO in
    h1) cmp -s <(curl -s --max-time 5 "$url") "$ROOT/$2" ;;
    h2c) [ "$(curl -s --max-time 5 --http2-prior-knowledge -o "$WORK/body" -w '%{http_version}' "$url")" = 2 ] &&
         cmp -s "$WORK/body" "$ROOT/$2" ;;
    h3) if [ "$H3CLIENT" = sws-bench ]; then
        "$SWSBENCH" h3load --json -n 1 -c 1 --grace 5 "$url" > "$WORK/one.json" 2>/dev/null
      else
        "$OHA" --no-tui --output-format json -n 1 -c 1 -t 5s "${OHA_PROTO[@]}" "$url" > "$WORK/one.json" 2>/dev/null
      fi &&
        python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
ok = d.get("statusCodeDistribution", {}).get("200", 0) == 1
sys.exit(0 if ok and d["summary"].get("sizePerRequest") == int(sys.argv[2]) else 1)' "$WORK/one.json" "$(wc -c < "$ROOT/$2" | tr -d ' ')" ;;
  esac
}
wait_port() { for _ in $(seq 1 150); do fetch_ok "$1" hello.txt && return 0; sleep 0.1; done; echo "server on $1 did not start ($PROTO)" >&2; return 1; }

ROOT="$WORK/root"
mkdir -p "$ROOT" "$WORK/logs"
if [ "$PROTO" = h3 ]; then
  : "${IDENTITY:?set IDENTITY to a folder with cert.pem, key.pem and server.p12}"
  export SWS_P12_PASSWORD="${SWS_P12_PASSWORD:-sws-test-password}"
fi
printf 'Hello, World!\n' > "$ROOT/hello.txt"
cp "${INDEX_HTML:?set INDEX_HTML}" "$ROOT/index.html"
head -c 102400 /dev/zero | tr '\0' 'a' > "$ROOT/large.bin"

start_photon() {
  local p=$1 d="$WORK/photon"; mkdir -p "$d"
  case $PROTO in
    h1) printf '{"root": "%s", "host": "127.0.0.1", "port": %s}\n' "$ROOT" "$p" ;;
    h2c) printf '{"root": "%s", "host": "127.0.0.1", "port": %s, "http2": {"cleartext": true}}\n' "$ROOT" "$p" ;;
    h3) printf '{"root": "%s", "host": "127.0.0.1", "port": %s, "tls": {"identity": "%s", "passwordEnv": "SWS_P12_PASSWORD", "port": %s}, "http3": %s}\n' \
          "$ROOT" "$(free_port)" "$IDENTITY/server.p12" "$p" "${PHOTON_HTTP3:-true}" ;;
  esac > "$d/config.json"
  (cd "$d" && exec "$PHOTON" --config config.json) > "$WORK/logs/photon.log" 2>&1 &
  PIDS+=($!); PID_photon=$!
}
start_vapor() {   # version port
  local bin=VAPOR$1
  if [ "$PROTO" = h3 ]; then
    "$VAPOR5H3" "$2" static "$ROOT/" "$IDENTITY/cert.pem" "$IDENTITY/key.pem" > "$WORK/logs/vapor$1.log" 2>&1 &
  else
    "${!bin}" "$2" static "$ROOT/" > "$WORK/logs/vapor$1.log" 2>&1 &
  fi
  PIDS+=($!); eval "PID_vapor$1=$!"
}
start_nginx() {
  local p=$1 d="$WORK/nginx" listen; mkdir -p "$d/logs" "$d/tmp"
  # nginx 1.25.1 replaced "listen ... http2" with "http2 on"; a cleartext http2 listener speaks
  # HTTP/2 with prior knowledge only. HTTP/3 uses reuseport on Linux so each QUIC connection
  # stays on one worker.
  case $PROTO in
    h1) listen="listen 127.0.0.1:$p;" ;;
    h2c) if [ "$(printf '%s\n1.25.1\n' "$NGINX_VERSION" | sort -V | head -1)" != 1.25.1 ]; then
           listen="listen 127.0.0.1:$p http2;"
         else listen="listen 127.0.0.1:$p; http2 on;"; fi ;;
    h3) listen="listen 127.0.0.1:$p quic $NGINX_REUSEPORT; listen 127.0.0.1:$p ssl; http3 on;
    ssl_certificate $IDENTITY/cert.pem; ssl_certificate_key $IDENTITY/key.pem; ssl_protocols TLSv1.3;
    ssl_session_tickets on;" ;;
  esac
  cat > "$d/nginx.conf" <<EOF
daemon off;
worker_processes $NGINX_WORKERS;
pid $d/nginx.pid;
error_log $d/logs/error.log error;
events { worker_connections 4096; }
http {
  types { text/html html; text/plain txt; application/octet-stream bin; }
  default_type application/octet-stream;
  access_log off;
  sendfile ${NGINX_SENDFILE:-on};
  tcp_nopush on;
  keepalive_timeout 65;
  keepalive_requests 10000000;
  client_body_temp_path $d/tmp/body; proxy_temp_path $d/tmp/proxy; fastcgi_temp_path $d/tmp/fastcgi;
  uwsgi_temp_path $d/tmp/uwsgi; scgi_temp_path $d/tmp/scgi;
  server { $listen root $ROOT; index index.html; }
}
EOF
  "$NGINX" -p "$d" -e "$d/logs/error.log" -c "$d/nginx.conf" > "$WORK/logs/nginx.log" 2>&1 &
  PIDS+=($!); PID_nginx=$!
}
start_apache() {
  local p=$1 d="$WORK/apache"; mkdir -p "$d/logs"
  cat > "$d/httpd.conf" <<EOF
ServerRoot "$d"
DefaultRuntimeDir "$d"
PidFile "$d/httpd.pid"
Listen 127.0.0.1:$p
ServerName localhost
<IfModule !mpm_event_module>
  LoadModule mpm_event_module $APACHE_MODULES/mod_mpm_event.so
</IfModule>
<IfModule !unixd_module>
  LoadModule unixd_module $APACHE_MODULES/mod_unixd.so
</IfModule>
<IfModule !authz_core_module>
  LoadModule authz_core_module $APACHE_MODULES/mod_authz_core.so
</IfModule>
<IfModule !dir_module>
  LoadModule dir_module $APACHE_MODULES/mod_dir.so
</IfModule>
<IfModule !mime_module>
  LoadModule mime_module $APACHE_MODULES/mod_mime.so
</IfModule>
$([ "$PROTO" = h2c ] && printf '<IfModule !http2_module>\n  LoadModule http2_module %s/mod_http2.so\n</IfModule>\nProtocols h2c http/1.1\nH2Direct on\n' "$APACHE_MODULES")
ErrorLog "$d/logs/error.log"
LogLevel error
TypesConfig /dev/null
AddType text/html .html
AddType text/plain .txt
AddType application/octet-stream .bin
DocumentRoot "$ROOT"
<Directory "$ROOT">
  Require all granted
</Directory>
DirectoryIndex index.html
KeepAlive On
MaxKeepAliveRequests 0
KeepAliveTimeout 65
EnableSendfile On
EOF
  "$APACHE" -f "$d/httpd.conf" -DFOREGROUND > "$WORK/logs/apache.log" 2>&1 &
  PIDS+=($!); PID_apache=$!
}

# Caddy: admin API, config persistence and automatic HTTPS off, its data and config under $WORK
# (HOME and XDG_* point there), and skip_install_trust so it never touches the system trust
# store. h3 uses the test identity's PEM files. Go's runtime runs on every core.
start_caddy() {
  local p=$1 d="$WORK/caddy" site protos tls=""; mkdir -p "$d"
  case $PROTO in
    h1) protos="h1"; site="http://127.0.0.1:$p" ;;
    h2c) protos="h1 h2c"; site="http://127.0.0.1:$p" ;;
    h3) protos="h1 h2 h3"; site="https://127.0.0.1:$p"; tls="tls $IDENTITY/cert.pem $IDENTITY/key.pem" ;;
  esac
  cat > "$d/Caddyfile" <<CADDYFILE
{
  admin off
  persist_config off
  auto_https off
  skip_install_trust
  storage file_system $d/data
  servers {
    protocols $protos
  }
}
$site {
  bind 127.0.0.1
  $tls
  root * $ROOT
  file_server
}
CADDYFILE
  HOME="$d" XDG_DATA_HOME="$d/data" XDG_CONFIG_HOME="$d/config" \
    "$CADDY" run --config "$d/Caddyfile" --adapter caddyfile > "$WORK/logs/caddy.log" 2>&1 &
  PIDS+=($!); PID_caddy=$!
}

NGINX_VERSION="$("$NGINX" -v 2>&1 | sed 's/.*nginx\///; s/ .*//')"
NGINX_REUSEPORT=""; [ "$OS" = Darwin ] || NGINX_REUSEPORT=reuseport
# Without reuseport (Linux only) the kernel spreads a QUIC connection's packets over all workers,
# which cannot decrypt each other's packets, so HTTP/3 on macOS needs a single nginx worker.
NGINX_WORKERS=auto; [ "$PROTO" = h3 ] && [ "$OS" = Darwin ] && NGINX_WORKERS=1
for s in $SERVERS; do
  p=$(free_port); eval "P_$s=$p"
  case $s in
    photon) start_photon "$p" ;;
    vapor4) start_vapor 4 "$p" ;;
    vapor5) start_vapor 5 "$p" ;;
    nginx) start_nginx "$p" ;;
    apache) start_apache "$p" ;;
    caddy) start_caddy "$p" ;;
  esac
done
for s in $SERVERS; do
  pv=P_$s; wait_port "${!pv}" || { tail -5 "$WORK"/logs/* "$WORK"/*/logs/* 2>/dev/null >&2; exit 1; }
done

# Sanity: identical bodies everywhere, and no server listens beyond loopback.
for s in $SERVERS; do
  pv=P_$s
  for f in hello.txt index.html large.bin; do
    fetch_ok "${!pv}" "$f" || { echo "$s: /$f body mismatch over $PROTO" >&2; exit 1; }
  done
done

# Resident memory of a server and its child processes (nginx and Apache fork workers), MB.
# A sum of RSS counts shared pages once per process, so it overstates multi-process servers.
rss_mb() {
  local pids="$1 $(pgrep -P "$1" | tr '\n' ' ')" total=0 kb
  for p in $pids; do kb=$(ps -o rss= -p "$p" 2>/dev/null | tr -d ' '); total=$((total + ${kb:-0})); done
  awk -v k="$total" 'BEGIN{printf "%.1f", k/1024}'
}
procs() { echo $((1 + $(pgrep -P "$1" | wc -l))); }

time_wait() {
  if [ "$OS" = Darwin ]; then netstat -an -p tcp | grep -c TIME_WAIT; else ss -tan state time-wait | tail -n +2 | wc -l; fi
}
# After a new-connection-per-request run, let TIME_WAIT sockets clear so the next run does not
# start short of ports. Linux with tcp_tw_reuse (2 = loopback, the default) reuses them anyway.
drain() {
  if [ "$OS" != Darwin ] && [ "$(cat /proc/sys/net/ipv4/tcp_tw_reuse 2>/dev/null || echo 0)" != 0 ]; then
    sleep 2; return
  fi
  for _ in $(seq 1 120); do [ "$(time_wait)" -lt 500 ] && break; sleep 1; done
  sleep 2
}

# CPU seconds (user + system) used so far by a server and its child processes (nginx and
# Apache workers). Linux reads /proc (ps rounds to whole seconds there); macOS parses ps's
# [[DD-]HH:]MM:SS.ss.
cpu_seconds() {
  local pids="$1 $(pgrep -P "$1" | tr '\n' ' ')" p
  if [ "$OS" = Darwin ]; then
    for p in $pids; do ps -o time= -p "$p" 2>/dev/null; done | awk '
      { t = $1; d = 0; if (index(t, "-")) { split(t, a, "-"); d = a[1]; t = a[2] }
        n = split(t, f, ":"); v = 0; for (i = 1; i <= n; i++) v = v * 60 + f[i]; sum += v + d * 86400 }
      END { printf "%.3f", sum }'
  else
    local hz; hz=$(getconf CLK_TCK)
    for p in $pids; do cat "/proc/$p/stat" 2>/dev/null; done | awk -v hz="$hz" '
      { sub(/^.*\) /, ""); sum += $12 + $13 } END { printf "%.3f", sum / hz }'
  fi
}
load1() { uptime | sed 's/.*load averages*: //; s/,/ /g' | awk '{print $1}'; }

# one run: server case conns mode -> "rps p50 p99 p999 ok errs cpu_us_req load1 client_us_req slow" (ms)
one() {
  local s=$1 cs=$2 c=$3 mode=$4 extra=() path pv=P_$1 pidv=PID_$1 cpu0 cpu1 client=()
  case $cs in small) path=/hello.txt ;; page) path=/index.html ;; large) path=/large.bin ;; esac
  if [ "$H3CLIENT" = sws-bench ]; then
    # newconn (and close): a new QUIC connection per request, handshake included (#0218).
    case $mode in close|newconn) extra+=(--new-connection) ;; resume) extra+=(--new-connection --resume) ;;
      p*) extra+=(-p "${mode#p}") ;; esac
    client=("$SWSBENCH" h3load --json -z "${DUR}s" -c "$c" "${extra[@]}")
  else
    case $mode in newconn|resume) echo "mode $mode needs H3CLIENT=sws-bench (oha reuses QUIC connections)" >&2; exit 2 ;; esac
    # close: a new connection per request (h2c and h3 too: one request per connection).
    [ "$mode" = close ] && extra+=("${OHA_PROTO[@]}" --disable-keepalive)
    case $mode in p*) extra+=("${OHA_PROTO[@]}" -p "${mode#p}") ;; esac
    client=("$OHA" --no-tui --output-format json -z "${DUR}s" -c "$c" "${extra[@]}")
  fi
  cpu0=$(cpu_seconds "${!pidv}")
  local TIMEFORMAT='%U %S'
  { time "${client[@]}" "$SCHEME://127.0.0.1:${!pv}$path" > "$WORK/r.json" 2>/dev/null; } 2> "$WORK/client.time"
  cpu1=$(cpu_seconds "${!pidv}")
  python3 - "$WORK/r.json" "$cpu0" "$cpu1" "$(load1)" "$WORK/client.time" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); s = d["summary"]; p = d["latencyPercentiles"]
ok = d.get("statusCodeDistribution", {}).get("200", 0); errs = sum(d.get("errorDistribution", {}).values())
cpu = (float(sys.argv[3]) - float(sys.argv[2])) * 1e6 / ok if ok else 0
try:
    client = sum(float(x) for x in open(sys.argv[5]).read().split()[-2:]) * 1e6 / ok if ok else 0
except (OSError, ValueError):
    client = 0
print(f"{s['requestsPerSec']:.0f} {p['p50']*1000:.3f} {p['p99']*1000:.3f} {p.get('p99.9',0)*1000:.3f} {ok} {errs} {cpu:.1f} {sys.argv[4]} {client:.1f} {p.get('slow', '-')}")
PY
  if [ "$mode" = close ]; then drain; else sleep 1; fi
}

if [ "$OS" = Darwin ]; then
  CPU="$(sysctl -n machdep.cpu.brand_string)"; CORES=$(sysctl -n hw.ncpu); MEM=$(( $(sysctl -n hw.memsize) / 1073741824 ))
  OSV="macOS $(sw_vers -productVersion)"
else
  CPU="$(lscpu | awk -F: '/Model name/{gsub(/^ +/,"",$2); print $2; exit}')"; CORES=$(nproc)
  MEM=$(awk '/MemTotal/{printf "%.1f", $2/1048576}' /proc/meminfo); OSV="$(. /etc/os-release; echo "$PRETTY_NAME")"
fi
echo "# machine	$(uname -m) | $CPU | $CORES cores | $MEM GB | $OSV"
CADDY_VERSION=""; case " $SERVERS " in *" caddy "*) CADDY_VERSION=" | caddy $("$CADDY" version | awk '{print $1}')" ;; esac
echo "# versions	nginx $("$NGINX" -v 2>&1 | sed 's/.*nginx\///') | apache $("$APACHE" -v | head -1 | sed 's/.*Apache\///; s/ .*//') | oha $("$OHA" --version 2>/dev/null | awk '{print $2}') | h3client $H3CLIENT$CADDY_VERSION"
echo "# load_before	$(uptime | sed 's/.*load averages*: //')"
echo "# run	${DUR}s x ${REPS}"
echo "# proto	$PROTO"
echo "server	case	conn	c	rps	p50_ms	p99_ms	p999_ms	spread_pct	errors	rss_mb	procs	cpu_us_req	load1	client_us_req	slow"
for cdef in $CASES; do
  IFS=: read -r cs mode c <<< "$cdef"
  for s in $SERVERS; do eval "RUNS_$s=''"; done
  for r in $(seq 1 "$REPS"); do
    for s in $SERVERS; do
      echo "$(date +%H:%M:%S) $cs $mode c=$c $s run $r" >&2
      line="$(one "$s" "$cs" "$c" "$mode")"; eval "RUNS_$s+=\"\$line\"\$'\\n'"
    done
  done
  for s in $SERVERS; do
    pidv=PID_$s; rv=RUNS_$s; runs="${!rv}"
    med=$(printf "%s" "$runs" | sort -n | awk '{a[NR]=$0} END{print a[int((NR+1)/2)]}')
    spread=$(printf "%s" "$runs" | awk 'NR==1{mn=$1;mx=$1} {if($1<mn)mn=$1; if($1>mx)mx=$1} END{printf "%.0f", (mx>0 ? (mx-mn)*100/mx : 0)}')
    read -r rps p50 p99 p999 ok errs cpu load ccpu slow <<< "$med"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$cs" "$mode" "$c" "$rps" "$p50" "$p99" "$p999" "$spread" "$errs" "$(rss_mb "${!pidv}")" "$(procs "${!pidv}")" "$cpu" "$load" "$ccpu" "$slow"
  done
done
echo "# load_after	$(uptime | sed 's/.*load averages*: //')"
