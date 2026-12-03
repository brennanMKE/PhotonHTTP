#!/bin/bash
# Build OpenSSL 3.5 (Apache-2.0) from source as static libraries for a Linux target, on the Mac
# (cross, with the swift.org toolchain's clang and a Linux SDK sysroot) or on Linux (native).
#
#   scripts/linux/build-openssl.sh <x86_64|aarch64> <sysroot|native> <prefix>
#
# Photon links it statically on Linux for HTTPS and for QUIC (ngtcp2's OpenSSL backend needs the
# QUIC TLS API that OpenSSL 3.5 added; Ubuntu 24.04 ships 3.0). The result is <prefix>/include,
# <prefix>/lib/{libssl,libcrypto}.a and <prefix>/lib/pkgconfig/openssl.pc. It reads CA
# certificates from /etc/ssl (Debian/Ubuntu's layout), not from the build machine.
#
# The tarball is checked against the SHA-256 published with the release. No sudo; nothing is
# installed outside <prefix>.
set -euo pipefail

ARCH="${1:?usage: $0 <x86_64|aarch64> <sysroot|native> <prefix>}"
SYSROOT="${2:?sysroot or native}"
PREFIX="${3:?prefix}"
VERSION="${OPENSSL_VERSION:-3.5.10}"
case "$ARCH" in
  x86_64) TARGET=linux-x86_64; TRIPLE=x86_64-unknown-linux-gnu ;;
  aarch64) TARGET=linux-aarch64; TRIPLE=aarch64-unknown-linux-gnu ;;
  *) echo "unknown arch $ARCH" >&2; exit 2 ;;
esac
if [ -e "$PREFIX/lib/libssl.a" ] && grep -q "Version: $VERSION" "$PREFIX/lib/pkgconfig/openssl.pc" 2>/dev/null; then
  echo "$PREFIX"; exit 0
fi

WORK="$(dirname "$PREFIX")/openssl-src-$ARCH"
rm -rf "$WORK"; mkdir -p "$WORK"
URL="https://github.com/openssl/openssl/releases/download/openssl-$VERSION/openssl-$VERSION.tar.gz"
curl -fsSL -o "$WORK/openssl.tar.gz" "$URL"
EXPECTED=$(curl -fsSL "$URL.sha256" | awk '{print $1}')
ACTUAL=$(shasum -a 256 "$WORK/openssl.tar.gz" 2>/dev/null | awk '{print $1}' || sha256sum "$WORK/openssl.tar.gz" | awk '{print $1}')
[ -n "$EXPECTED" ] && [ "$EXPECTED" = "$ACTUAL" ] || { echo "SHA-256 mismatch for $URL" >&2; exit 1; }
tar -xzf "$WORK/openssl.tar.gz" -C "$WORK"
cd "$WORK/openssl-$VERSION"

if [ "$SYSROOT" = native ]; then
  CC_ARGS=(CC="${CC:-cc}")
else
  TOOLCHAIN="${TOOLCHAIN:?TOOLCHAIN (swift.org toolchain path) is needed to cross-compile}"
  CLANG="$TOOLCHAIN/usr/bin/clang"
  CC_ARGS=(CC="$CLANG --target=$TRIPLE --sysroot=$SYSROOT" AR="$TOOLCHAIN/usr/bin/llvm-ar" RANLIB="$TOOLCHAIN/usr/bin/llvm-ranlib")
fi
# no-shared: static libraries only. -fPIC: they go into a position-independent executable.
# no-apps/no-docs/no-tests: libraries only. --openssldir=/etc/ssl: the target's CA store.
./Configure "$TARGET" no-shared no-apps no-docs no-tests no-legacy -fPIC \
  --prefix="$PREFIX" --libdir=lib --openssldir=/etc/ssl "${CC_ARGS[@]}" >/dev/null
make -j "${JOBS:-3}" build_libs >/dev/null
make install_dev >/dev/null
cp LICENSE.txt "$PREFIX/LICENSE.txt"
rm -rf "$WORK"
echo "$PREFIX"
