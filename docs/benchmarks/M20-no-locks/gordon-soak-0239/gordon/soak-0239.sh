#!/bin/bash
# Soak (#0239 = #0236's soak-0236.sh = #0231's soak-0231.sh, the #0227 method): mixed h1 / h2 / h2c / h3 load on loopback
# against the running photon, a reload every RELOAD seconds, and the server's RSS, FDs, threads and
# CPU every 60 s.   soak-0239.sh SECONDS [OUTDIR]
# Only change from soak-0231.sh: reloads run by wall clock, RELOAD-60 s, 2 RELOAD-60 s, ... after
# the start (#0231 drifted 2 s per reload and its last reload came after the load ended), so a
# 1 h run gets 6 reloads, all under load.
# Changes from #0227's soak.sh: SWS_P12_PASSWORD is exported so `photon reload --config` can
# validate the configuration; an h3 active-migration client; the load average in samples.tsv.
T=$HOME/Services/photon-h3test; B=${B:-$HOME/Developer/PhotonHTTP-h3test/.build/release}
DUR=${1:-10800}; OUT=${2:-$T/soak-0239}; RELOAD=${RELOAD:-600}; H=127.0.0.1
export SWS_P12_PASSWORD=sws-test-password
mkdir -p $OUT; END=$(( $(date +%s) + DUR ))
PID=$(cat $T/run/photon.pid)
trap 'kill $(jobs -p) 2>/dev/null; exit' INT TERM
summ='import json,sys,time; r=json.load(sys.stdin); c=r["client"]; print(time.strftime("%H:%M:%S"), c["requests"], round(r["summary"]["requestsPerSec"]), "errors", sum(r["errorDistribution"].values()), json.dumps(r["errorDistribution"]), "handshakes", c["handshakes"], "resumed", c["resumed"], "rebinds", c.get("rebinds",0), "p99ms", round(r["latencyPercentiles"]["p99"]*1000,2), "maxms", round(r["latencyPercentiles"]["max"]*1000,1), "slow", r["latencyPercentiles"]["slow"], "statuses", json.dumps(r["statusCodeDistribution"]))'
h3() {   # name, then h3load options; 300 s runs until the end
  local name=$1; shift
  while [ $(date +%s) -lt $((END - 10)) ]; do
    local left=$(( END - $(date +%s) )); [ $left -gt 300 ] && left=300
    $B/sws-bench h3load -z $left --json "$@" https://$H:9441/${PATHNAME:-hello.txt} 2>>$OUT/$name.err \
      | python3 -c "$summ" >> $OUT/$name.log 2>&1
  done
}
curls() {   # name, curl protocol flags, base URL: 42 requests per connection, then a 1 MiB POST echo
  local name=$1 flags=$2 base=$3 ok=0 bad=0 i=0
  local args; args=()
  for n in $(seq 40); do args+=(-o /dev/null "$base/hello.txt?n=$n"); done
  args+=(-o /dev/null "$base/100k.bin" -o /dev/null "$base/page.html")
  head -c 1048576 /dev/urandom > $OUT/$name.post; local sum=$(shasum -a 256 < $OUT/$name.post | cut -c1-64)
  while [ $(date +%s) -lt $END ]; do
    i=$((i+1))
    codes=$(curl -sk $flags -w '%{http_code}\n' "${args[@]}" 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ',')
    case "$codes" in " 42 200,") ok=$((ok+42));; *) bad=$((bad+1)); echo "$(date +%T) $codes" >> $OUT/$name.bad;; esac
    got=$(curl -sk $flags --data-binary @$OUT/$name.post $base/echo/soak 2>/dev/null | shasum -a 256 | cut -c1-64)
    [ "$got" = "$sum" ] && ok=$((ok+1)) || { bad=$((bad+1)); echo "$(date +%T) post mismatch" >> $OUT/$name.bad; }
    [ $((i % 50)) = 0 ] && echo "$(date +%T) ok $ok bad $bad" >> $OUT/$name.log
    sleep 0.2
  done
  echo "$(date +%T) ok $ok bad $bad (end)" >> $OUT/$name.log
}
sampler() {
  printf 'time\telapsed_s\trss_kb\tfds\tthreads\tcpu_pct\tcpu_time\tload1\n' > $OUT/samples.tsv
  local start=$(date +%s)
  while [ $(date +%s) -lt $END ]; do
    kill -0 $PID 2>/dev/null || { echo "$(date +%T) photon $PID is gone" >> $OUT/events.log; break; }
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date +%T)" $(( $(date +%s) - start )) "$(ps -o rss= -p $PID | tr -d ' ')" \
      "$(lsof -p $PID 2>/dev/null | wc -l | tr -d ' ')" "$(( $(ps -M -p $PID | wc -l) - 1 ))" \
      "$(ps -o %cpu= -p $PID | tr -d ' ')" "$(ps -o time= -p $PID | tr -d ' ')" "$(sysctl -n vm.loadavg | awk '{print $2}')" >> $OUT/samples.tsv
    sleep 60
  done
}
reloader() {
  local n=0 start=$(date +%s)
  while [ $(( start + (n+1)*RELOAD - 60 )) -lt $((END - 30)) ]; do
    n=$((n+1)); while [ $(date +%s) -lt $(( start + n*RELOAD - 60 )) ]; do sleep 1; done
    r=$($B/photon reload --config $T/http-config.json 2>&1 | tail -1)
    sleep 2
    res=$($B/sws-bench h3load -c 1 -t 1 -n 20 --new-connection --resume --json https://$H:9441/hello.txt 2>/dev/null \
      | python3 -c 'import json,sys; r=json.load(sys.stdin); c=r["client"]; print("requests", c["requests"], "resumed", c["resumed"], "errors", sum(r["errorDistribution"].values()))' 2>&1)
    echo "$(date +%T) reload $n: $r | after: $res" >> $OUT/events.log
  done
}
echo "$(date +%T) soak start, $DUR s, photon $PID" >> $OUT/events.log
sampler &
reloader &
h3 h3-keepalive -c 8 -t 1 -p 2 --rate 1500 &
h3 h3-newconn -c 4 -t 1 --new-connection --rate 150 --log-slow &
h3 h3-resume -c 4 -t 1 --new-connection --resume --rate 150 --log-slow &
PATHNAME=100k.bin h3 h3-rebind-verify -c 2 -t 1 --rate 40 --rebind-every 25 --verify $T/root/100k.bin &
h3 h3-migrate -c 2 -t 1 --rate 20 --migrate-every 25 &
PATHNAME=10m.bin h3 h3-large -c 1 -t 1 --rate 1 --verify $T/root/10m.bin &
curls h1-tls "--http1.1" https://$H:9441 &
curls h1-clear "--http1.1" http://$H:9440 &
curls h2-tls "--http2" https://$H:9441 &
curls h2c "--http2-prior-knowledge" http://$H:9440 &
wait
echo "$(date +%T) soak end" >> $OUT/events.log
