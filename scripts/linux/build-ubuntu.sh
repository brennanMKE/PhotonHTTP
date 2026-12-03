#!/bin/bash
# Cross-compile photon WITH TLS (system OpenSSL 3) for Ubuntu 24.04 on the Mac (M19 #0159).
#
#   scripts/linux/build-ubuntu.sh [x86_64|aarch64] [release|debug]
#
# The result runs on stock Ubuntu 24.04 (and Debian 13): it links the distribution's
# libssl.so.3/libcrypto.so.3, libcurl.so.4, zlib and glibc, and carries the Swift runtime inside
# (--static-swift-stdlib), so the host needs no Swift and no extra packages.
#
# How (one-time, cached under .build/linux-sdk; no sudo, no Docker, no profile edits):
#   1. swiftlang's swift-sdk-generator (pinned to the toolchain's release tag) makes a Swift SDK
#      for Ubuntu 24.04 from swift.org's Ubuntu toolchain and Ubuntu's base packages.
#   2. Ubuntu 24.04's own libssl-dev and libssl3t64 packages (noble-updates, else noble) are
#      unpacked into the SDK's sysroot: the headers and libssl.so.3 the server already has.
#   3. swift build --swift-sdk <that SDK> --static-swift-stdlib --product photon.
#   4. The binary's NEEDED libraries and glibc symbol versions are checked against Ubuntu 24.04.
#
# Needs: a swift.org toolchain matching SWIFT_VERSION (swiftly; Xcode's cannot use Linux SDKs),
# curl, xz and zstd (Homebrew) to unpack .deb files.
set -euo pipefail

ARCH="${1:-x86_64}"
CONF="${2:-release}"
SWIFT_VERSION="${SWIFT_VERSION:-6.4.3}"
case "$ARCH" in
  x86_64) DEB_ARCH=amd64; TRIPLE=x86_64-unknown-linux-gnu; MIRROR=http://archive.ubuntu.com/ubuntu ;;
  aarch64) DEB_ARCH=arm64; TRIPLE=aarch64-unknown-linux-gnu; MIRROR=http://ports.ubuntu.com/ubuntu-ports ;;
  *) echo "usage: $0 [x86_64|aarch64] [release|debug]" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CACHE="$ROOT/.build/linux-sdk"
TOOLCHAIN="${TOOLCHAIN:-$HOME/Library/Developer/Toolchains/swift-$SWIFT_VERSION-RELEASE.xctoolchain}"
SWIFT="$TOOLCHAIN/usr/bin/swift"
OBJDUMP="$TOOLCHAIN/usr/bin/llvm-objdump"
[ -x "$SWIFT" ] || { echo "no swift.org toolchain at $TOOLCHAIN (swiftly install $SWIFT_VERSION)" >&2; exit 1; }
for tool in curl xz zstd ar; do command -v $tool >/dev/null || { echo "needs $tool" >&2; exit 1; }; done
mkdir -p "$CACHE"

SDK_NAME="photon-$SWIFT_VERSION-ubuntu-24.04-$ARCH-openssl"
SDKS="$CACHE/sdks"            # installed SDKs live here, not in ~/Library
BUNDLE="$SDKS/$SDK_NAME.artifactbundle"

# 1. The Ubuntu SDK.
if [ ! -d "$BUNDLE" ]; then
  GEN="$CACHE/swift-sdk-generator"
  if [ ! -d "$GEN" ]; then
    git clone -q --depth 1 --branch "swift-$SWIFT_VERSION-RELEASE" https://github.com/swiftlang/swift-sdk-generator.git "$GEN"
  fi
  echo "==> generating the Ubuntu 24.04 $ARCH SDK (downloads the Swift Ubuntu toolchain; a few minutes)"
  (cd "$GEN" && "$SWIFT" run -c release -j "${JOBS:-3}" swift-sdk-generator make-linux-sdk \
      --target "$TRIPLE" --distribution-name ubuntu --distribution-version 24.04 \
      --swift-version "$SWIFT_VERSION-RELEASE" --sdk-name "$SDK_NAME")
  GENERATED="$GEN/Bundles/$SDK_NAME.artifactbundle"
  [ -d "$GENERATED" ] || GENERATED=$(ls -d "$GEN"/Bundles/*.artifactbundle | head -1)
  mkdir -p "$SDKS"
  cp -R "$GENERATED" "$BUNDLE"
fi
SYSROOT=$(find "$BUNDLE" -type d -path "*/usr/include" -prune -print | head -1)
SYSROOT="${SYSROOT%/usr/include}"
[ -d "$SYSROOT/usr/lib" ] || { echo "no sysroot found in $BUNDLE" >&2; exit 1; }

# 2. Ubuntu 24.04's own packages into the sysroot: OpenSSL (headers, libssl.so.3) and
#    libcurl.so.4. FoundationNetworking (URLSession, used by the ACME client for Let's Encrypt)
#    links libcurl; the SDK has libcurl-dev's libcurl.so symlink but not its target, and the
#    linker's fallback to libcurl.a would need curl's whole dependency tree. Linked dynamically,
#    libcurl.so.4 comes from the server's own libcurl4t64 (installed with Ubuntu's curl).
MULTIARCH="$ARCH-linux-gnu"
PACKAGES=()
[ -e "$SYSROOT/usr/include/openssl/ssl.h" ] || PACKAGES+=(libssl-dev)
[ -e "$SYSROOT/usr/lib/$MULTIARCH/libssl.so.3" ] || PACKAGES+=(libssl3t64)
[ -e "$SYSROOT/usr/lib/$MULTIARCH/libcurl.so.4" ] || PACKAGES+=(libcurl4t64)
if [ ${#PACKAGES[@]} -gt 0 ]; then
  DEBS="$CACHE/debs-$ARCH"; mkdir -p "$DEBS"
  for suite in noble-updates noble; do
    curl -fsSL "$MIRROR/dists/$suite/main/binary-$DEB_ARCH/Packages.xz" | xz -d > "$DEBS/Packages-$suite"
  done
  fetch() {   # newest Filename of package $1: noble-updates first, then noble
    local file=""
    for suite in noble-updates noble; do
      file=$(awk -v p="$1" '$1=="Package:"{ok=($2==p)} ok&&$1=="Filename:"{print $2}' "$DEBS/Packages-$suite" | tail -1)
      [ -n "$file" ] && break
    done
    [ -n "$file" ] || { echo "package $1 not found" >&2; exit 1; }
    echo "==> $file" >&2
    curl -fsSL -o "$DEBS/$1.deb" "$MIRROR/$file"
  }
  for package in "${PACKAGES[@]}"; do
    fetch $package
    work="$DEBS/$package"; rm -rf "$work"; mkdir -p "$work"
    (cd "$work" && ar x "../$package.deb")
    data=$(ls "$work"/data.tar.* | head -1)
    case "$data" in
      *.zst) zstd -dq -c "$data" | tar -x -C "$SYSROOT" ;;
      *) tar -x -f "$data" -C "$SYSROOT" ;;
    esac
  done
fi
[ -e "$SYSROOT/usr/include/openssl/ssl.h" ] || { echo "OpenSSL headers missing in the sysroot" >&2; exit 1; }

# 3. Build (default traits: HTTP2, HTTP3, OpenSSL).
# pkg-config must describe the Ubuntu OpenSSL in the sysroot, never the Mac's (Homebrew's).
export PKG_CONFIG_PATH="$SYSROOT/usr/lib/$MULTIARCH/pkgconfig"
export PKG_CONFIG_LIBDIR="$PKG_CONFIG_PATH"
export PKG_CONFIG_SYSROOT_DIR="$SYSROOT"
SDK_ID=$("$SWIFT" sdk list --swift-sdks-path "$SDKS" 2>/dev/null | grep -F "$SDK_NAME" | head -1 || true)
[ -n "$SDK_ID" ] || SDK_ID="$SDK_NAME"
echo "==> building photon ($CONF, $ARCH, Swift SDK $SDK_ID)"
cd "$ROOT"
SCRATCH="$ROOT/.build/ubuntu-24.04-$ARCH"   # own module cache: never shares one with Mac builds
"$SWIFT" build --scratch-path "$SCRATCH" -c "$CONF" -j "${JOBS:-3}" --swift-sdks-path "$SDKS" --swift-sdk "$SDK_ID" \
  --static-swift-stdlib --product photon
BIN="$("$SWIFT" build --scratch-path "$SCRATCH" -c "$CONF" --swift-sdks-path "$SDKS" --swift-sdk "$SDK_ID" --static-swift-stdlib --show-bin-path)/photon"

# 4. Check what it needs at run time.
echo "==> $BIN"
file "$BIN"
echo "NEEDED:"; "$OBJDUMP" -p "$BIN" | awk '/NEEDED/ {print "  " $2}'
GLIBC=$("$OBJDUMP" -T "$BIN" | grep -o 'GLIBC_[0-9.]*' | sort -uV | tail -1)
echo "highest glibc symbol version: $GLIBC (Ubuntu 24.04 has 2.39)"
for lib in $("$OBJDUMP" -p "$BIN" | awk '/NEEDED/ {print $2}'); do
  case "$lib" in
    libssl.so.3|libcrypto.so.3|libcurl.so.4|libz.so.1|libc.so.6|libm.so.6|libstdc++.so.6|libgcc_s.so.1|ld-linux*|libdl.so.2|libpthread.so.0|librt.so.1|libutil.so.1) ;;
    *) echo "warning: $lib is not in a stock Ubuntu 24.04 install" >&2 ;;
  esac
done
"$OBJDUMP" -p "$BIN" | grep -q 'NEEDED.*libssl.so.3' || { echo "error: photon does not link OpenSSL (no TLS)" >&2; exit 1; }
echo "$BIN"
