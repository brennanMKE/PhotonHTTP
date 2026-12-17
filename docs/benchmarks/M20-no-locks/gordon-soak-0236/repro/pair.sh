# pair.sh N K: N rounds of K simultaneous curl HTTP/3 GETs (new connections) from this host.
G=100.127.100.49; N=${1:-30}; K=${2:-2}; bad=0; slow=0
for i in $(seq $N); do
  for k in $(seq $K); do curl -sk --http3-only -o /dev/null -m 8 -w "%{http_code} %{time_total} %{local_port}\n" https://$G:9441/hello.txt > /tmp/pair-$k.out & done
  wait
  for k in $(seq $K); do r=$(cat /tmp/pair-$k.out); case "$r" in 200*) t=${r#200 }; t=${t%% *}; awk -v t=$t 'BEGIN{exit !(t>0.9)}' && slow=$((slow+1));; *) bad=$((bad+1)); echo "$(date +%T) round $i: $r";; esac; done
done
rm -f /tmp/pair-*.out
echo "rounds $N x $K: failed $bad, >0.9 s $slow"
