#!/bin/bash
# Cross-host part of the #0239 soak (= #0236's xhost-0236.sh = #0231's xhost-0231.sh with this checkout's path), run on yoyo against gordon over the tailnet: low-rate h3
# new connections (stall check), resumption, NAT rebinding with body verification, active
# migration, correctness.sh (66 checks) every 15 min, and tailnet and LAN pings.   xhost-0239.sh SECONDS OUTDIR
D=/srv/yoyo-data/Developer/PhotonHTTP-m20-0239-confirm-soak; B=$D/.build/release/h3load; G=100.127.100.49
DUR=${1:-10800}; OUT=${2:-$D/xhost}; mkdir -p $OUT; END=$(( $(date +%s) + DUR ))
trap 'kill $(jobs -p) 2>/dev/null; exit' INT TERM
[ -s $OUT/100k.bin ] || curl -sk --http1.1 https://$G:9441/100k.bin -o $OUT/100k.bin
summ='import json,sys,time; r=json.load(sys.stdin); c=r["client"]; print(time.strftime("%H:%M:%S"), c["requests"], round(r["summary"]["requestsPerSec"]), "errors", sum(r["errorDistribution"].values()), json.dumps(r["errorDistribution"]), "handshakes", c["handshakes"], "resumed", c["resumed"], "rebinds", c.get("rebinds",0), "p99ms", round(r["latencyPercentiles"]["p99"]*1000,2), "maxms", round(r["latencyPercentiles"]["max"]*1000,1), "slow", r["latencyPercentiles"]["slow"], "statuses", json.dumps(r["statusCodeDistribution"]))'
h3() {
  local name=$1; shift
  while [ $(date +%s) -lt $((END - 10)) ]; do
    local left=$(( END - $(date +%s) )); [ $left -gt 300 ] && left=300
    $B -z $left --json --remote "$@" https://$G:9441/${PATHNAME:-hello.txt} 2>>$OUT/$name.err \
      | python3 -c "$summ" >> $OUT/$name.log 2>&1
  done
}
correct() {
  local n=0
  while [ $(date +%s) -lt $((END - 120)) ]; do
    local t0=$(date +%s); n=$((n+1))
    bash $D/correctness.sh > $OUT/correctness-$n.log 2>&1
    echo "$(date +%T) run $n: $(tail -1 $OUT/correctness-$n.log) ($(( $(date +%s) - t0 )) s)" >> $OUT/correctness.log
    local next=$(( t0 + 900 )); while [ $(date +%s) -lt $next ]; do sleep 5; done
  done
}
echo "$(date +%T) xhost start, $DUR s" >> $OUT/events.log
# Network monitors (#0231): 1200-byte ICMP every 50 ms over the tailnet and over the LAN, so a
# stall can be matched with an outage of the path itself.
ping -D -O -s 1172 -i 0.05 -w $DUR $G > $OUT/ping-tailnet.log 2>&1 &
ping -D -O -s 1172 -i 0.05 -w $DUR ${LAN:-192.168.4.185} > $OUT/ping-lan.log 2>&1 &
correct &
h3 x-newconn -c 2 -t 1 --new-connection --rate 20 --log-slow &
h3 x-resume -c 2 -t 1 --new-connection --resume --rate 10 --log-slow &
PATHNAME=100k.bin h3 x-rebind-verify -c 1 -t 1 --rate 10 --rebind-every 25 --verify $OUT/100k.bin --log-slow &
h3 x-migrate -c 1 -t 1 --rate 10 --migrate-every 25 --log-slow &
wait
echo "$(date +%T) xhost end" >> $OUT/events.log
