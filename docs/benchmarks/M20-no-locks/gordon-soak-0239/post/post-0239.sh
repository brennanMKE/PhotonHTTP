#!/bin/bash
# post-0239.sh: after the soak, against the quiet server: correctness.sh 9 runs, then
# big-then-small.sh 24 (curl h3 100 MiB GET, then a fresh connection), then rebind-window.sh 4.
D=/srv/yoyo-data/Developer/PhotonHTTP-m20-0239-confirm-soak; O=$D/post; mkdir -p $O; cd $D
for n in $(seq 9); do
  t0=$(date +%s); bash correctness.sh > $O/correctness-$n.log 2>&1
  echo "$(date +%T) run $n: $(tail -1 $O/correctness-$n.log) ($(( $(date +%s) - t0 )) s)" >> $O/correctness.log
done
bash big-then-small.sh 24 > $O/big-then-small.txt 2>&1
bash rebind-window.sh 4 > $O/rebind-window.txt 2>&1
echo "$(date +%T) post done" >> $O/correctness.log
