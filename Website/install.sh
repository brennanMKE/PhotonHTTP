#!/bin/bash
# Installs the `photon` web server.
#
#   curl -fsSL https://photon-http.sstools.co/install.sh | bash
#   curl -fsSL https://photon-http.sstools.co/install.sh | bash -s -- --prefix ~/.local
#   scripts/install.sh --source        # from a checkout: builds that checkout
#
# Options:
#   --prefix DIR    install to DIR/bin (default: /usr/local, so /usr/local/bin/photon)
#   --version VER   release to install (default: the latest), or with --source a git tag or
#                   branch to build (default: main)
#   --source        build from source with the Swift toolchain instead of downloading a binary
#   --help          this text
#
# Downloads the release binary for this machine (macOS 15+ on Apple Silicon or Intel; Linux
# x86_64 or aarch64 with glibc 2.38+, such as Ubuntu 24.04 or Debian 13) from GitHub, checks it
# against the release's SHA256SUMS, then copies it into place, with sudo only when DIR/bin is
# not writable (it asks for your password). Uninstall: sudo rm /usr/local/bin/photon
# On Debian, Ubuntu or Fedora servers the .deb/.rpm from the release page also install a
# systemd service; on macOS and Linux, Homebrew: brew install brennanMKE/tap/photon

set -euo pipefail

REPO="https://github.com/brennanMKE/PhotonHTTP.git"
RELEASES="${PHOTON_INSTALL_RELEASES:-https://github.com/brennanMKE/PhotonHTTP/releases}"   # override: tests
PREFIX="/usr/local"
VERSION=""
FROM_SOURCE=""

usage() { sed -n '2,21p' "${BASH_SOURCE[0]:-/dev/null}" 2>/dev/null | sed 's/^# \{0,1\}//' || true; }
fail() { echo "install: $*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix) [[ $# -ge 2 ]] || fail "missing value for --prefix"; PREFIX="$2"; shift 2 ;;
        --prefix=*) PREFIX="${1#*=}"; shift ;;
        --version) [[ $# -ge 2 ]] || fail "missing value for --version"; VERSION="$2"; shift 2 ;;
        --version=*) VERSION="${1#*=}"; shift ;;
        --source) FROM_SOURCE=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "unknown argument '$1' (try --help)" ;;
    esac
done

WORK=""
cleanup() { [[ -n "$WORK" ]] && rm -rf "$WORK"; }
trap cleanup EXIT

OS="$(uname -s)"
MACHINE="$(uname -m)"
case "$OS" in
    Darwin)
        major="$(sw_vers -productVersion | cut -d. -f1)"
        (( major >= 15 )) || fail "macOS 15 or later is required (this Mac runs $(sw_vers -productVersion))"
        PLATFORM="macos-universal" ;;
    Linux)
        case "$MACHINE" in
            x86_64|amd64) PLATFORM="linux-x86_64" ;;
            aarch64|arm64) PLATFORM="linux-aarch64" ;;
            *) fail "no release binary for Linux on $MACHINE; build from source: https://photon-http.sstools.co/docs/linux.html" ;;
        esac ;;
    *) fail "no release binary for $OS" ;;
esac

# A checkout run with --source builds itself unless another version was asked for.
built=""
if [[ -z "$FROM_SOURCE" ]]; then
    command -v curl >/dev/null 2>&1 || fail "curl was not found"
    if [[ "$OS" == Linux ]]; then
        glibc="$(getconf GNU_LIBC_VERSION 2>/dev/null | awk '{print $2}')"
        if [[ -z "$glibc" ]] || [[ "$(printf '%s\n2.38\n' "$glibc" | sort -V | head -1)" != 2.38 ]]; then
            fail "the Linux binary needs glibc 2.38 or later (this system has ${glibc:-none}); build from source: https://photon-http.sstools.co/docs/linux.html"
        fi
    fi
    if [[ -z "$VERSION" ]]; then
        VERSION="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$RELEASES/latest" | sed 's|.*/tag/||')"
        [[ -n "$VERSION" && "$VERSION" != *"/"* ]] || fail "could not find the latest release at $RELEASES"
    fi
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/photon-install.XXXXXX")"
    name="photon-$VERSION-$PLATFORM"
    echo "==> Downloading photon $VERSION ($PLATFORM)"
    curl -fsSL -o "$WORK/$name.tar.gz" "$RELEASES/download/$VERSION/$name.tar.gz" \
        || fail "could not download $name.tar.gz from $RELEASES/tag/$VERSION"
    curl -fsSL -o "$WORK/SHA256SUMS" "$RELEASES/download/$VERSION/SHA256SUMS" \
        || fail "could not download SHA256SUMS for $VERSION"
    want="$(awk -v f="$name.tar.gz" '$2 == f || $2 == "*"f {print $1}' "$WORK/SHA256SUMS")"
    if command -v sha256sum >/dev/null 2>&1; then got="$(sha256sum "$WORK/$name.tar.gz" | awk '{print $1}')"
    else got="$(shasum -a 256 "$WORK/$name.tar.gz" | awk '{print $1}')"; fi
    [[ -n "$want" && "$want" == "$got" ]] || fail "checksum mismatch for $name.tar.gz (expected ${want:-none}, got $got)"
    tar -xzf "$WORK/$name.tar.gz" -C "$WORK" || fail "could not unpack $name.tar.gz"
    built="$WORK/$name/photon"
    [[ -x "$built" ]] || fail "$name.tar.gz has no photon binary"
else
    [[ "$OS" == Darwin ]] || fail "--source here builds on macOS; for Linux see https://photon-http.sstools.co/docs/linux.html"
    command -v swift >/dev/null 2>&1 || fail "the Swift toolchain was not found: install Xcode or the toolchain from https://swift.org/install"
    command -v git >/dev/null 2>&1 || fail "git was not found: run 'xcode-select --install'"
    SOURCE=""
    script="${BASH_SOURCE[0]:-}"
    if [[ -n "$script" && -f "$script" ]]; then
        checkout="$(cd "$(dirname "$script")/.." && pwd)"
        if [[ -f "$checkout/Package.swift" ]] && grep -q '"photon"' "$checkout/Package.swift" && [[ -z "$VERSION" ]]; then
            SOURCE="$checkout"
        fi
    fi
    if [[ -z "$SOURCE" ]]; then
        WORK="$(mktemp -d "${TMPDIR:-/tmp}/photon-install.XXXXXX")"
        echo "==> Downloading PhotonHTTP ${VERSION:-main}"
        git clone --quiet --depth 1 --branch "${VERSION:-main}" "$REPO" "$WORK/PhotonHTTP" \
            || fail "could not clone $REPO at '${VERSION:-main}'"
        SOURCE="$WORK/PhotonHTTP"
    fi
    echo "==> Building photon (release; this takes a few minutes the first time)"
    (cd "$SOURCE" && swift build -c release --product photon) || fail "the build failed; see the output above"
    built="$(cd "$SOURCE" && swift build -c release --show-bin-path)/photon"
    [[ -x "$built" ]] || fail "the build did not produce $built"
fi

BIN="$PREFIX/bin"
# Only the copy is privileged. PHOTON_INSTALL_SUDO overrides the command (tests).
SUDO=""
if [[ -d "$BIN" && -w "$BIN" ]] || { [[ ! -e "$BIN" ]] && mkdir -p "$BIN" 2>/dev/null; }; then
    :
else
    SUDO="${PHOTON_INSTALL_SUDO:-sudo}"
    echo "==> $BIN is not writable by $(id -un); using sudo to install there (it may ask for your password)"
    if [[ "$SUDO" == "sudo" ]] && ! sudo -n true 2>/dev/null && [[ ! -r /dev/tty ]]; then
        fail "sudo needs a password but there is no terminal; run the installer from a terminal or pass --prefix DIR for a writable DIR"
    fi
    $SUDO mkdir -p "$BIN" || fail "could not create $BIN"
fi
# Replace atomically, so a running photon keeps its binary.
$SUDO install -m 755 "$built" "$BIN/.photon.new" || fail "could not copy photon into $BIN"
$SUDO mv -f "$BIN/.photon.new" "$BIN/photon" || fail "could not move photon into place in $BIN"

echo "==> Installed $BIN/photon ($("$BIN/photon" --version 2>/dev/null || echo photon))"
found="$(command -v photon 2>/dev/null || true)"
case ":$PATH:" in
    *":$BIN:"*)
        if [[ -n "$found" && "$found" != "$BIN/photon" ]]; then
            echo
            echo "Note: 'photon' runs $found, which comes earlier on your PATH."
            echo "Remove it to use the new one: rm \"$found\""
        fi
        ;;
    *)
        echo
        echo "$BIN is not on your PATH. To run photon by name, add this line to your shell's"
        echo "startup file (for zsh, ~/.zshrc):"
        echo "  export PATH=\"$BIN:\$PATH\""
        ;;
esac
echo
echo "Serve a folder as a website (index.html for / and every directory):"
echo "  cd ~/Sites/my-site && photon serve        # http://127.0.0.1:8080/"
echo "Docs: https://photon-http.sstools.co/docs/"
