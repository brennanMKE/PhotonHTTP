# big-then-small.sh N: curl HTTP/3 GET of 100m.bin, then page.html on a new connection, N times.
G=100.127.100.49; W=$(mktemp -d); bad=0
for i in $(seq ${1:-5}); do
  curl -sk --http3-only -o $W/body -w "big %{http_code} %{time_total} %{local_port}\n" -m 60 https://$G:9441/100m.bin
  sha256sum $W/body > /dev/null; out=$(curl -vsk --http3-only -o $W/body -w '%{http_code} %{time_total} %{local_port}' -m 40 https://$G:9441/page.html 2>$W/v.txt)
  echo "$(date +%T) small $out"
  case "$out" in 200*) ;; *) bad=$((bad+1)); cp $W/v.txt /tmp/bts-fail-$i.txt;; esac
done
echo "failed $bad"; rm -rf $W
