# big-then-h3load.sh N: curl HTTP/3 GET of 100m.bin, sha256 of it, then h3load's one new connection.
D=/srv/yoyo-data/Developer/PhotonHTTP-m20-0236-confirm-soak; G=100.127.100.49; W=$(mktemp -d); export SWIFT_BACKTRACE=enable=no
for i in $(seq ${1:-5}); do
  curl -sk --http3-only -o $W/body -m 60 https://$G:9441/100m.bin; sha256sum $W/body > /dev/null
  t0=$(date +%s.%N)
  r=$($D/.build/release/h3load --json --remote -c 1 -t 1 -n 1 --new-connection https://$G:9441/hello.txt 2>/dev/null | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r["client"]["requests"], json.dumps(r["errorDistribution"]), round(r["latencyPercentiles"]["max"]*1000,1))')
  echo "$(date +%T) h3load $r ($(echo "$(date +%s.%N) - $t0" | bc | cut -c1-5) s)"
done; rm -rf $W
