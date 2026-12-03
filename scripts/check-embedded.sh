#!/bin/bash
# Compile the portable targets (HTTPWire, HTTP1Wire, MCUServer) for Embedded Swift, to catch
# code that the Mac build accepts and a microcontroller build does not.
#
#   scripts/check-embedded.sh [output-directory]
#
# The target is riscv32imac, which covers the ESP32-C5 and ESP32-C6. This only compiles: linking
# needs the device's libc and network stack. Xcode's toolchain has no RISC-V standard library;
# set SWIFTC, or the newest swift.org toolchain under ~/Library/Developer/Toolchains is used.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -z "${SWIFTC:-}" ]; then
  TC=$(ls -d "$HOME"/Library/Developer/Toolchains/swift-*-RELEASE.xctoolchain 2>/dev/null | sort -V | tail -1)
  [ -n "$TC" ] || { echo "no swift.org toolchain found; install one with swiftly" >&2; exit 1; }
  SWIFTC="$TC/usr/bin/swiftc"
fi
if [ $# -gt 0 ]; then
  OUT="$1"
  mkdir -p "$OUT"
else
  OUT=$(mktemp -d)
  trap 'rm -rf "$OUT"' EXIT
fi
TARGET=(-target riscv32-none-none-eabi -Xcc -march=rv32imac -Xcc -mabi=ilp32)
for module in HTTPWire HTTP1Wire MCUServer Check; do
  sources=(Sources/"$module"/*.swift)
  [ "$module" = Check ] && sources=(scripts/embedded/Check.swift)
  "$SWIFTC" "${TARGET[@]}" \
    -enable-experimental-feature Embedded -swift-version 6 -Osize -wmo -parse-as-library \
    -enable-upcoming-feature InternalImportsByDefault -enable-upcoming-feature ExistentialAny \
    -package-name photonhttp -module-name "$module" -I "$OUT" \
    -emit-module -emit-module-path "$OUT/$module.swiftmodule" \
    -c -o "$OUT/$module.o" "${sources[@]}"
  echo "$module: ok"
done
