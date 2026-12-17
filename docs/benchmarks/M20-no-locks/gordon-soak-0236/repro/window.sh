# window.sh N: N rounds of the soak's window start: the 4 cross-host h3load clients (15 s each)
# and correctness.sh started together, as xhost-0236.sh does every 15 min.
D=/srv/yoyo-data/Developer/PhotonHTTP-m20-0236-confirm-soak; B=$D/.build/release/h3load; G=100.127.100.49
N=${1:-5}; O=$D/window; mkdir -p $O; export SWIFT_BACKTRACE=enable=no
s='import json,sys; r=json.load(sys.stdin); print(r["client"]["requests"], json.dumps(r["errorDistribution"]))'
for i in $(seq $N); do
  echo "round $i $(date +%T)"
  PS4='+ $(date +%T.%N | cut -c1-12) ' bash -x $D/correctness.sh > $O/c-$i.log 2> $O/t-$i.txt &
  $B -z 15 --json --remote -c 2 -t 1 --new-connection --rate 20 https://$G:9441/hello.txt 2>/dev/null | python3 -c "$s" | sed 's/^/  newconn /' &
  $B -z 15 --json --remote -c 2 -t 1 --new-connection --resume --rate 10 https://$G:9441/hello.txt 2>/dev/null | python3 -c "$s" | sed 's/^/  resume /' &
  $B -z 15 --json --remote -c 1 -t 1 --rate 10 --rebind-every 25 --verify $D/xhost/100k.bin https://$G:9441/100k.bin 2>/dev/null | python3 -c "$s" | sed 's/^/  rebind /' &
  $B -z 15 --json --remote -c 1 -t 1 --rate 10 --migrate-every 25 https://$G:9441/hello.txt 2>/dev/null | python3 -c "$s" | sed 's/^/  migrate /' &
  wait
  echo "  correctness: $(tail -1 $O/c-$i.log)"; grep FAIL $O/c-$i.log | sed 's/^/  /'
done
