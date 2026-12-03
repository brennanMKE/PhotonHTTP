#!/bin/bash
# Copy a statically linked photon to a Linux host over ssh and optionally start it (#0157).
#
#   scripts/linux/deploy.sh HOST [--run ROOT_DIR PORT SECONDS]
#
# Builds with scripts/linux/build-static.sh (aarch64, release) unless PHOTON_BIN names a
# binary. Installs to ~/photon/bin/photon on HOST. With --run, serves ROOT_DIR (a path on
# HOST) on 127.0.0.1:PORT for SECONDS under `timeout`, so nothing is left running.
# HOST is an ssh alias (for yoyo: `ssh yoyo`, over Tailscale). Never a LAN address from the Mac
# (AGENTS.md: Local Network privacy prompt).
set -euo pipefail
cd "$(dirname "$0")/../.."
HOST="${1:?usage: deploy.sh HOST [--run ROOT_DIR PORT SECONDS]}"; shift
BIN="${PHOTON_BIN:-$(scripts/linux/build-static.sh aarch64 release photon | tail -1)}"
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST")
"${SSH[@]}" 'mkdir -p ~/photon/bin'
scp -q -o BatchMode=yes "$BIN" "$HOST:photon/bin/photon.new"
"${SSH[@]}" 'mv ~/photon/bin/photon.new ~/photon/bin/photon && ~/photon/bin/photon --version 2>/dev/null || true; ls -l ~/photon/bin/photon'
if [ "${1:-}" = "--run" ]; then
  ROOT="${2:?root}"; PORT="${3:?port}"; SECS="${4:?seconds}"
  "${SSH[@]}" "timeout --signal=TERM ${SECS}s ~/photon/bin/photon --host 127.0.0.1 --port $PORT --root $ROOT"
fi
