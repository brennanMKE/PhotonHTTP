#!/bin/bash
# classify.sh XHOSTDIR: each cross-host h3 request >= 900 ms, matched with tailnet/LAN ping outages
# (a ping unanswered within 1 s before or after the request started).
cd $1
read up _ < /proc/uptime; now=$(date +%s.%N)
for f in x-newconn x-resume x-rebind-verify x-migrate; do
  grep -h ^slow $f.err 2>/dev/null | sed "s/.*opened=\([0-9]*\).*latency=\([0-9.]*\).*/\1 \2/" \
    | awk -v up=$up -v now=$now -v f=$f '{printf "%s %.3f %s\n", f, now-(up-$1/1e9), $2}'
done > slow-events.txt
for p in tailnet lan; do grep "no answer" ping-$p.log | sed 's/^\[\([0-9.]*\)\].*/\1/' > outage-$p.txt; done
python3 - <<'PY'
import bisect
def load(p):
    return sorted(float(l) for l in open(p) if l.strip())
t, l = load('outage-tailnet.txt'), load('outage-lan.txt')
def near(a, x, w=1.5):
    i = bisect.bisect_left(a, x - w)
    return i < len(a) and a[i] <= x + w
rows = [r.split() for r in open('slow-events.txt')]
both = only_t = none = 0
unexplained = []
for f, ts, lat in rows:
    x = float(ts)
    if near(t, x) and near(l, x): both += 1
    elif near(t, x): only_t += 1
    else: none += 1; unexplained.append((f, ts, lat))
print(f"slow requests {len(rows)}: with a tailnet+LAN ping outage {both}, tailnet-only outage {only_t}, no outage {none}")
print(f"pings lost: tailnet {len(t)}, LAN {len(l)}")
for u in unexplained: print("  unexplained", *u)
PY
