# btsq.sh N (#0237): curl HTTP/3 GET of 100m.bin, sha256sum (about 0.3 s), then page.html on a new connection, N times; the second curl writes a client qlog (OpenSSL QLOGDIR) to q/N/.
G=100.127.100.49; W=$(mktemp -d); bad=0
for i in $(seq ${1:-5}); do
  curl -sk --http3-only -o $W/body -w "big %{http_code} %{time_total} %{local_port}\n" -m 60 https://$G:9441/100m.bin
  sha256sum $W/body > /dev/null; mkdir -p q/$i; out=$(QLOGDIR=$PWD/q/$i OSSL_QFILTER="*" curl -vsk --http3-only -o $W/body -w '%{http_code} %{time_total} %{local_port}' -m 12 https://$G:9441/page.html 2>$W/v.txt)
  echo "$(date +%T) small $out"
  case "$out" in 200*) ;; *) bad=$((bad+1)); cp $W/v.txt /srv/yoyo-data/Developer/PhotonHTTP-m20-0237-first-flight/r/fail-$i.txt;; esac
done
echo "failed $bad"; rm -rf $W
