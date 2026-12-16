#!/bin/sh
# Prepares a static OpenSSL for macOS builds with the NGTCP2 trait (#0186), so `photon` does
# not need Homebrew's OpenSSL at run time:
#
#   eval "$(scripts/macos/openssl-static.sh)"     # sets PKG_CONFIG_PATH
#   swift build -c release --traits NGTCP2
#
# It copies libssl.a and libcrypto.a from Homebrew's openssl@3 (3.5 or later, for the QUIC TLS
# API) into .build/openssl-static with a pkg-config file naming only them, and prints the
# PKG_CONFIG_PATH line. Nothing outside the repository is changed.
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
PREFIX=$(brew --prefix openssl@3 2>/dev/null || true)
if [ -z "$PREFIX" ] || [ ! -f "$PREFIX/lib/libssl.a" ]; then
  echo "openssl-static.sh: Homebrew openssl@3 not found (brew install openssl@3)" >&2
  exit 1
fi
VERSION=$("$PREFIX/bin/openssl" version | awk '{print $2}')
case "$VERSION" in
  3.[5-9]*|3.[1-9][0-9]*|[4-9]*) ;;
  *) echo "openssl-static.sh: OpenSSL $VERSION is older than 3.5 (no QUIC TLS API)" >&2; exit 1 ;;
esac
OUT="$ROOT/.build/openssl-static"
rm -rf "$OUT"
mkdir -p "$OUT/lib/pkgconfig"
cp "$PREFIX/lib/libssl.a" "$PREFIX/lib/libcrypto.a" "$OUT/lib/"
ln -s "$PREFIX/include" "$OUT/include"
cat > "$OUT/lib/pkgconfig/openssl.pc" <<PC
prefix=$OUT
Name: OpenSSL
Description: OpenSSL $VERSION, static (PhotonHTTP #0186)
Version: $VERSION
Libs: -L\${prefix}/lib -lssl -lcrypto
Cflags: -I\${prefix}/include
PC
echo "export PKG_CONFIG_PATH=\"$OUT/lib/pkgconfig\""
