#!/bin/bash
# Correctness of Photon on gordon over the tailnet with curl: h3 compared with h1, h2 and h2c.
G=${G:-100.127.100.49}; TLS=https://$G:9441; CLEAR=http://$G:9440
W=$(mktemp -d); trap 'rm -rf $W' EXIT
declare -A SHA=(
 [empty.txt]=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
 [hello.txt]=c98c24b677eff44860afea6f493bbaec5bb1c4cbb209c6fc2bbb47f66ff2ad31
 [100k.bin]=a12a8adae409003000002f6e81a8d98c566f7f01e53c3c6a689e0e1a4baf6609
 [10m.bin]=a43bca6c2b03adcce3f876f7beacfffbbc5991373e70140987b60990239a21ec
 [100m.bin]=083f2bc74f98dc3c1a5f72d348ec36481332da5060d2f9b913b384ec9edf00fd
 [page.html]=efa7b97e8a63132b63e8b6ae75290257a9e8edc8c0abcde2d4160f3764448a5b )
PASS=0; FAIL=0
ok() { PASS=$((PASS+1)); printf 'PASS %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf "FAIL %s %s\n" "$(date +%T.%N | cut -c1-12)" "$*"; }
proto() { case $1 in h3) echo "--http3-only $TLS";; h2) echo "--http2 $TLS";; h1) echo "--http1.1 $TLS";; h2c) echo "--http2-prior-knowledge $CLEAR";; esac; }
for p in h3 h2 h1 h2c; do
  set -- $(proto $p); flag=$1; base=$2
  for f in empty.txt hello.txt 100k.bin 10m.bin 100m.bin page.html; do
    out=$(curl -sk $flag -o $W/body -w '%{http_code} %{http_version} %{size_download} %{time_total} %{local_port}' -m 60 $base/$f)
    sum=$(sha256sum $W/body | cut -c1-64)
    [ "$sum" = "${SHA[$f]}" ] && [ "${out%% *}" = 200 ] && ok "$p GET $f ($out)" || bad "$p GET $f ($out sha $sum)"
  done
  # HEAD: status, length header, no body
  h=$(curl -sk $flag -I -o /dev/null -w '%{http_code} %{size_download}' $base/10m.bin); cl=$(curl -sk $flag -I $base/10m.bin | tr -d '\r' | awk -F': ' 'tolower($1)=="content-length"{print $2}')
  [ "$h" = "200 0" ] && [ "$cl" = 10485760 ] && ok "$p HEAD 10m.bin ($h, length $cl)" || bad "$p HEAD ($h, length $cl)"
  # Range
  r=$(curl -sk $flag -r 1000-1999 -o $W/range -w '%{http_code} %{size_download}' $base/100k.bin)
  curl -sk --http1.1 $TLS/100k.bin -o $W/full; exp=$(dd if=$W/full bs=1 skip=1000 count=1000 2>/dev/null | sha256sum | cut -c1-64)
  [ "$r" = "206 1000" ] && [ "$(sha256sum $W/range | cut -c1-64)" = "$exp" ] && ok "$p Range 1000-1999 ($r)" || bad "$p Range ($r)"
  # If-None-Match
  etag=$(curl -sk $flag -I $base/100k.bin | tr -d '\r' | awk -F': ' 'tolower($1)=="etag"{print $2}')
  c=$(curl -sk $flag -H "If-None-Match: $etag" -o /dev/null -w '%{http_code}' $base/100k.bin)
  [ -n "$etag" ] && [ "$c" = 304 ] && ok "$p If-None-Match ($etag -> $c)" || bad "$p If-None-Match ($etag -> $c)"
  # 404
  c=$(curl -sk $flag -o /dev/null -w '%{http_code}' $base/no-such-file)
  [ "$c" = 404 ] && ok "$p 404" || bad "$p 404 ($c)"
  # POST through the proxy to the echo upstream: 10 MiB echoed
  curl -sk --http1.1 $TLS/10m.bin -o $W/up10m
  out=$(curl -sk $flag -H 'Content-Type: application/octet-stream' --data-binary @$W/up10m -o $W/echo -w '%{http_code} %{size_download}' $base/echo/upload)
  [ "$(sha256sum $W/echo | cut -c1-64)" = "${SHA[10m.bin]}" ] && ok "$p POST 10 MiB echo via proxy ($out)" || bad "$p POST echo ($out)"
  # PUT: the upstream answers with the body length
  out=$(curl -sk $flag -X PUT --data-binary @$W/up10m -w ' %{http_code}' $base/echo/put)
  case "$out" in *10485760*200) ok "$p PUT 10 MiB via proxy ($out)";; *) bad "$p PUT ($out)";; esac
  # Large request headers: one 6000-byte header and 40 of 200 bytes (about 14.6 KB, under the
  # 16 KiB default), then 20 KB, which must get 431 on every protocol
  big=$(head -c 6000 /dev/zero | tr '\0' 'a'); hs=(); for i in $(seq 40); do hs+=(-H "X-Field-$i: $(head -c 200 /dev/zero | tr '\0' 'b')"); done
  c=$(curl -sk $flag -H "X-Big: $big" "${hs[@]}" -o $W/body -w '%{http_code}' $base/hello.txt)
  [ "$c" = 200 ] && [ "$(sha256sum $W/body | cut -c1-64)" = "${SHA[hello.txt]}" ] && ok "$p large request headers, 14.6 KB ($c)" || bad "$p large headers ($c)"
  huge=$(head -c 20000 /dev/zero | tr '\0' 'a')
  c=$(curl -sk $flag -H "X-Huge: $huge" -o /dev/null -w '%{http_code}' $base/hello.txt)
  [ "$c" = 431 ] && ok "$p 20 KB request header -> 431" || bad "$p 20 KB header ($c)"
  # Compression: br and gzip, decoded body must match
  for enc in br gzip; do
    size=$(curl -sk $flag -H "Accept-Encoding: $enc" -D $W/hdr -o $W/enc -w '%{size_download}' $base/page.html)
    ce=$(tr -d '\r' < $W/hdr | awk -F': ' 'tolower($1)=="content-encoding"{print $2}')
    curl -sk $flag --compressed -H "Accept-Encoding: $enc" -o $W/dec $base/page.html   # curl decodes br and gzip
    [ "$ce" = $enc ] && [ "$(sha256sum $W/dec | cut -c1-64)" = "${SHA[page.html]}" ] && ok "$p Accept-Encoding $enc ($size bytes on the wire)" || bad "$p $enc (content-encoding '$ce', $size bytes)"
  done
done
# Many parallel requests: h3 multiplexed on one connection
urls=(); for i in $(seq 200); do urls+=($TLS/hello.txt?n=$i); done
res=$(curl -sk --http3-only --parallel --parallel-max 100 -w '%{http_code} %{num_connects}\n' -o /dev/null "${urls[@]/#/}" 2>&1 | sort | uniq -c | tr '\n' ' ')
case "$res" in *"200 1"*) ;; esac
n200=$(echo "$res" | grep -o '[0-9]* 200' | awk '{s+=$1} END{print s}')
[ "$n200" = 200 ] && ok "h3 200 parallel requests (counts: $res)" || bad "h3 parallel ($res)"
res=$(curl -sk --http2 --parallel --parallel-max 100 -w '%{http_code} %{num_connects}\n' -o /dev/null "${urls[@]}" 2>&1 | sort | uniq -c | tr '\n' ' ')
n200=$(echo "$res" | grep -o '[0-9]* 200' | awk '{s+=$1} END{print s}')
[ "$n200" = 200 ] && ok "h2 200 parallel requests (counts: $res)" || bad "h2 parallel ($res)"
echo "passed $PASS failed $FAIL"
