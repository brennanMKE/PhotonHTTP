#!/bin/bash
# Compare Photon, Vapor 4, Vapor 5, nginx and Apache serving the same files on loopback, on macOS
# or Linux. Prints one TSV row per server and case (medians), plus a header of machine facts.
#
#   scripts/bench-servers.sh [duration_seconds] [repeats] > result.tsv
#
# Every binary comes from the environment, so the script runs unchanged on the Mac, the Pi and
# the droplet (docs/benchmarks/compare-platforms.md says how each was built):
#   PHOTON   photon executable              VAPOR4 / VAPOR5  VaporBench executables
#   NGINX    nginx executable               APACHE           httpd / apache2 executable
#   APACHE_MODULES  directory of Apache's mod_*.so          OHA  oha executable
#   INDEX_HTML  the 626-byte page (Root/Public/index.html)
#   SERVERS  subset to run (default: photon vapor4 vapor5 nginx apache)
#   CASES    default "small:keepalive:16 small:keepalive:64 page:keepalive:16 large:keepalive:16 page:close:16"
#
# Every server serves the same folder from disk: hello.txt (14 bytes), index.html (626 bytes)
# and large.bin (100 KiB), binds 127.0.0.1 on a free port, and logs no requests. nginx and
# Apache have their per-connection keep-alive request limits lifted (otherwise they close every
# 1000 / 100 requests and the client reconnects); nothing else is tuned. Each case runs
# `repeats` times with servers interleaved; the median run by req/s is reported.
set -o pipefail
DUR="${1:-10}"
REPS="${2:-3}"
SERVERS="${SERVERS:-photon vapor4 vapor5 nginx apache}"
CASES="${CASES:-small:keepalive:16 small:keepalive:64 page:keepalive:16 large:keepalive:16 page:close:16}"
OHA="${OHA:-oha}"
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

free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }
wait_port() { for _ in $(seq 1 150); do curl -s -o /dev/null "http://127.0.0.1:$1/hello.txt" && return 0; sleep 0.1; done; echo "server on $1 did not start" >&2; return 1; }

ROOT="$WORK/root"
mkdir -p "$ROOT" "$WORK/logs"
printf 'Hello, World!\n' > "$ROOT/hello.txt"
cp "${INDEX_HTML:?set INDEX_HTML}" "$ROOT/index.html"
head -c 102400 /dev/zero | tr '\0' 'a' > "$ROOT/large.bin"

start_photon() {
  local p=$1 d="$WORK/photon"; mkdir -p "$d"
  printf '{"root": "%s", "host": "127.0.0.1", "port": %s}\n' "$ROOT" "$p" > "$d/config.json"
  (cd "$d" && exec "$PHOTON" --config config.json) > "$WORK/logs/photon.log" 2>&1 &
  PIDS+=($!); PID_photon=$!
}
start_vapor() {   # version port
  local bin=VAPOR$1
  "${!bin}" "$2" static "$ROOT/" > "$WORK/logs/vapor$1.log" 2>&1 &
  PIDS+=($!); eval "PID_vapor$1=$!"
}
start_nginx() {
  local p=$1 d="$WORK/nginx"; mkdir -p "$d/logs" "$d/tmp"
  cat > "$d/nginx.conf" <<EOF
daemon off;
worker_processes auto;
pid $d/nginx.pid;
error_log $d/logs/error.log error;
events { worker_connections 4096; }
http {
  types { text/html html; text/plain txt; application/octet-stream bin; }
  default_type application/octet-stream;
  access_log off;
  sendfile on;
  tcp_nopush on;
  keepalive_timeout 65;
  keepalive_requests 10000000;
  client_body_temp_path $d/tmp/body; proxy_temp_path $d/tmp/proxy; fastcgi_temp_path $d/tmp/fastcgi;
  uwsgi_temp_path $d/tmp/uwsgi; scgi_temp_path $d/tmp/scgi;
  server { listen 127.0.0.1:$p; root $ROOT; index index.html; }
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

for s in $SERVERS; do
  p=$(free_port); eval "P_$s=$p"
  case $s in
    photon) start_photon "$p" ;;
    vapor4) start_vapor 4 "$p" ;;
    vapor5) start_vapor 5 "$p" ;;
    nginx) start_nginx "$p" ;;
    apache) start_apache "$p" ;;
  esac
done
for s in $SERVERS; do
  pv=P_$s; wait_port "${!pv}" || { tail -5 "$WORK"/logs/* "$WORK"/*/logs/* 2>/dev/null >&2; exit 1; }
done

# Sanity: identical bodies everywhere, and no server listens beyond loopback.
for s in $SERVERS; do
  pv=P_$s
  for f in hello.txt index.html large.bin; do
    cmp -s <(curl -s "http://127.0.0.1:${!pv}/$f") "$ROOT/$f" || { echo "$s: /$f body mismatch" >&2; exit 1; }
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

# one run: server case conns mode -> "rps p50 p99 p999 ok errs" (ms)
one() {
  local s=$1 cs=$2 c=$3 mode=$4 extra=() path pv=P_$1
  case $cs in small) path=/hello.txt ;; page) path=/index.html ;; large) path=/large.bin ;; esac
  [ "$mode" = close ] && extra+=(--disable-keepalive)
  "$OHA" --no-tui --output-format json -z "${DUR}s" -c "$c" "${extra[@]}" "http://127.0.0.1:${!pv}$path" > "$WORK/r.json" 2>/dev/null
  python3 - "$WORK/r.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); s = d["summary"]; p = d["latencyPercentiles"]
ok = d.get("statusCodeDistribution", {}).get("200", 0); errs = sum(d.get("errorDistribution", {}).values())
print(f"{s['requestsPerSec']:.0f} {p['p50']*1000:.3f} {p['p99']*1000:.3f} {p.get('p99.9',0)*1000:.3f} {ok} {errs}")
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
echo "# versions	nginx $("$NGINX" -v 2>&1 | sed 's/.*nginx\///') | apache $("$APACHE" -v | head -1 | sed 's/.*Apache\///; s/ .*//') | oha $("$OHA" --version | awk '{print $2}')"
echo "# load_before	$(uptime | sed 's/.*load averages*: //')"
echo "# run	${DUR}s x ${REPS}"
echo "server	case	conn	c	rps	p50_ms	p99_ms	p999_ms	spread_pct	errors	rss_mb	procs"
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
    read -r rps p50 p99 p999 ok errs <<< "$med"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$s" "$cs" "$mode" "$c" "$rps" "$p50" "$p99" "$p999" "$spread" "$errs" "$(rss_mb "${!pidv}")" "$(procs "${!pidv}")"
  done
done
echo "# load_after	$(uptime | sed 's/.*load averages*: //')"
