#!/bin/bash
# Cross-compile photon (and optionally other products) for Linux on the Mac with the Swift
# Static Linux SDK: a fully static binary (musl) with no runtime dependencies (#0157).
#
#   scripts/linux/build-static.sh [aarch64|x86_64] [debug|release] [product...]
#
# One-time setup (user-level, no sudo, no shell-profile edits):
#   1. swiftly (https://www.swift.org/install/macos/), then
#      ~/.swiftly/bin/swiftly init --no-modify-profile --skip-install
#      ~/.swiftly/bin/swiftly install <version>      # must match the SDK version exactly
#   2. <that swift> sdk install <static-linux SDK URL> --checksum <sha256>
#      (URL and checksum: https://www.swift.org/documentation/articles/static-linux-getting-started.html)
# The static SDK has no OpenSSL, so these builds leave out the OpenSSL trait: no TLS (#0159);
# build natively on the host for HTTPS.
# Xcode's toolchain cannot use the SDK. Set SWIFT to the toolchain's swift, or the newest
# swift.org toolchain under ~/Library/Developer/Toolchains is used.
set -euo pipefail
cd "$(dirname "$0")/../.."
ARCH="${1:-aarch64}"
CONF="${2:-release}"
shift $(( $# > 2 ? 2 : $# ))
PRODUCTS=("${@:-photon}")
if [ -z "${SWIFT:-}" ]; then
  TC=$(ls -d "$HOME"/Library/Developer/Toolchains/swift-*-RELEASE.xctoolchain 2>/dev/null | sort -V | tail -1)
  [ -n "$TC" ] || { echo "no swift.org toolchain found; install one with swiftly (see header)" >&2; exit 1; }
  SWIFT="$TC/usr/bin/swift"
fi
VERSION=$("$SWIFT" --version 2>&1 | sed -n 's/.*Swift version \([0-9.]*\).*/\1/p' | head -1)
"$SWIFT" sdk list | grep -q "swift-$VERSION-RELEASE_static-linux" || {
  echo "Static Linux SDK for Swift $VERSION is not installed (see header)" >&2; exit 1; }
# musl gives every thread it creates (libdispatch's workers, which run Swift's tasks) a 128 KiB
# stack unless the binary's PT_GNU_STACK asks for more; glibc's default is 8 MiB. Debug frames
# overflowed it in `photon check` (#0167), and deep request paths could in release. Ask for 8 MiB
# (virtual: pages are touched only as used).
STACK=(-Xlinker -z -Xlinker stack-size=8388608)
for product in "${PRODUCTS[@]}"; do
  "$SWIFT" build -c "$CONF" -j "${JOBS:-2}" --swift-sdk "$ARCH-swift-linux-musl" --traits HTTP2,HTTP3 "${STACK[@]}" --product "$product"
done
BIN=$("$SWIFT" build -c "$CONF" --swift-sdk "$ARCH-swift-linux-musl" --traits HTTP2,HTTP3 "${STACK[@]}" --show-bin-path)
for product in "${PRODUCTS[@]}"; do echo "$BIN/$product"; done
