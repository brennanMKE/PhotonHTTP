#!/bin/bash
# rebind-window.sh N: N rounds of correctness.sh with, next to it, the soak's cross-host rebinding
# client (100k.bin, --rebind-every 25, 10/s) and a control without rebinding (same rate and file),
# each as back-to-back 5 s pieces with a timestamp, so a stall shows as a piece with few requests
# and can be lined up with correctness.sh's steps (bash -x trace, t-N.txt) and the pings.
D=/srv/yoyo-data/Developer/PhotonHTTP-m20-0239-confirm-soak; B=$D/.build/release/h3load; G=100.127.100.49
N=${1:-3}; O=$D/rebind-window; mkdir -p $O; export SWIFT_BACKTRACE=enable=no
s='import json,sys; r=json.load(sys.stdin); c=r["client"]; print(c["requests"], c.get("rebinds",0), json.dumps(r["errorDistribution"]), round(r["latencyPercentiles"]["max"]*1000))'
pieces() {   # name, end time, h3load options
  local name=$1 end=$2; shift 2
  while [ $(date +%s) -lt $end ]; do
    echo "$(date +%T) $name $($B -z 5 --json --remote -c 1 -t 1 --rate 10 "$@" https://$G:9441/100k.bin 2>/dev/null | python3 -c "$s")"
  done
}
ping -D -O -s 1172 -i 0.05 $G > $O/ping-tailnet.log 2>&1 & P=$!
for i in $(seq $N); do
  echo "round $i $(date +%T)"
  end=$(( $(date +%s) + 50 ))
  PS4='+ $(date +%T.%N | cut -c1-12) ' bash -x $D/correctness.sh > $O/c-$i.log 2> $O/t-$i.txt & J1=$!
  pieces rebind $end --rebind-every 25 --verify $D/xhost/100k.bin > $O/rebind-$i.txt & J2=$!
  pieces control $end --verify $D/xhost/100k.bin > $O/control-$i.txt & J3=$!
  wait $J1 $J2 $J3
  echo "  correctness: $(tail -1 $O/c-$i.log)"; grep FAIL $O/c-$i.log | sed 's/^/  /'
  awk '$3 < 40 || $0 ~ /"[a-z-]+": [0-9]/' $O/rebind-$i.txt $O/control-$i.txt | sed 's/^/  low: /'
done
kill $P
