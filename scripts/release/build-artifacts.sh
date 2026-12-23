#!/bin/bash
# Builds the release files for a PhotonHTTP version into dist/VERSION/ (#0251):
#
#   photon-VERSION-macos-universal.tar.gz   macOS 15+, Apple Silicon and Intel
#   photon-VERSION-linux-x86_64.tar.gz      glibc 2.38+ (Ubuntu 24.04, Debian 13, Fedora 39+)
#   photon-VERSION-linux-aarch64.tar.gz
#   photon_VERSION_amd64.deb, photon_VERSION_arm64.deb, photon-VERSION-1.x86_64.rpm, ...aarch64.rpm
#   SHA256SUMS
#
#   scripts/release/build-artifacts.sh VERSION [--skip-linux-build]
#
# Run from a clean checkout of the tag. Each tarball holds photon-VERSION-PLATFORM/{photon,
# LICENSE,README.md}. The macOS binary is ad-hoc signed (no keychain); scripts/release/notarize.sh
# notarizes it with a Developer ID when the owner runs it. The Linux binaries come from
# scripts/linux/build-ubuntu.sh (--skip-linux-build reuses ones already built). Needs nfpm
# (brew install nfpm) for the packages.
set -euo pipefail
cd "$(dirname "$0")/../.."
VERSION="${1:?usage: $0 VERSION [--skip-linux-build]}"
SKIP_LINUX="${2:-}"

grep -q "static let current = \"$VERSION\"" Sources/Photon/Version.swift \
    || { echo "Sources/Photon/Version.swift does not say $VERSION" >&2; exit 1; }
command -v nfpm >/dev/null || { echo "nfpm not found (brew install nfpm)" >&2; exit 1; }

OUT="dist/$VERSION"
rm -rf "$OUT"; mkdir -p "$OUT"

package() {   # package PLATFORM BINARY
    local dir="photon-$VERSION-$1" stage
    stage=$(mktemp -d "${TMPDIR:-/tmp}/photon-release.XXXXXX")
    mkdir "$stage/$dir"; chmod 755 "$stage/$dir"
    install -m 755 "$2" "$stage/$dir/photon"
    install -m 644 LICENSE README.md "$stage/$dir/"
    COPYFILE_DISABLE=1 tar -C "$stage" --no-xattrs --no-mac-metadata --no-acls --uid 0 --gid 0 --uname root --gname root -czf "$OUT/$dir.tar.gz" "$dir"
    rm -rf "$stage"
    echo "  $OUT/$dir.tar.gz"
}

echo "==> macOS (arm64 + x86_64)"
swift build -c release -j "${JOBS:-2}" --arch arm64 --arch x86_64 --product photon
MAC=$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path 2>/dev/null | tail -1)/photon
archs=$(lipo -archs "$MAC"); [[ "$archs" == *arm64* && "$archs" == *x86_64* ]] || { echo "macOS binary is $archs, not universal" >&2; exit 1; }
codesign --force --sign - --options runtime "$MAC"     # ad-hoc: no keychain identity
[ "$("$MAC" --version)" = "photon $VERSION" ] || { echo "macOS binary reports $("$MAC" --version)" >&2; exit 1; }
package macos-universal "$MAC"

for arch in x86_64 aarch64; do
    echo "==> Linux $arch"
    [ "$SKIP_LINUX" = --skip-linux-build ] || scripts/linux/build-ubuntu.sh "$arch" release
    BIN=.build/ubuntu-24.04-$arch/out/Products/Release-linux-$arch/photon
    [ -x "$BIN" ] || BIN=$(ls .build/ubuntu-24.04-$arch/*/release/photon 2>/dev/null | head -1)
    [ -x "$BIN" ] || { echo "no Linux $arch binary found" >&2; exit 1; }
    package "linux-$arch" "$BIN"
    deb_arch=$([ "$arch" = x86_64 ] && echo amd64 || echo arm64)
    mkdir -p dist/.nfpm; install -m 755 "$BIN" dist/.nfpm/photon
    for packager in deb rpm; do
        PHOTON_VERSION="$VERSION" PHOTON_ARCH="$deb_arch" \
            nfpm package --config packaging/nfpm.yaml --packager "$packager" --target "$OUT/" | sed 's/^/  /'
    done
done

rm -rf dist/.nfpm
(cd "$OUT" && shasum -a 256 * > SHA256SUMS && cat SHA256SUMS)
