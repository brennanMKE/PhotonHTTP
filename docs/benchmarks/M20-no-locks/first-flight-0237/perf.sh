#!/bin/sh
# perf.sh LABEL BIN: keep-alive c=64 and newconn c=16, 10 s each, twice, loopback.
T=$HOME/Services/photon-h3test; B=$T/bin/sws-bench; U=https://127.0.0.1:9441/hello.txt
$T/r0237/ctl.sh stop >/dev/null 2>&1; $T/r0237/ctl.sh start $2 > /dev/null; sleep 1
for r in 1 2; do
  ka=$($B h3load --json -c 64 -t 4 -p 1 -z 10 $U 2>/dev/null | python3 -c "import json,sys; r=json.load(sys.stdin); print(round(r[\"client\"][\"requests\"]/10), \"req/s errors\", r[\"errorDistribution\"])")
  nc=$($B h3load --json --new-connection -c 16 -t 4 -z 10 $U 2>/dev/null | python3 -c "import json,sys; r=json.load(sys.stdin); print(round(r[\"client\"][\"requests\"]/10), \"req/s errors\", r[\"errorDistribution\"])")
  echo "$1 r$r keepalive64 $ka | newconn16 $nc | load $(sysctl -n vm.loadavg)"
done
$T/r0237/ctl.sh stop >/dev/null
