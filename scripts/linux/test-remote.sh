#!/bin/bash
# Build and test the current commit natively on a Linux host with its swiftly toolchain (#0157).
#
#   scripts/linux/test-remote.sh HOST [swift test args...]
#
# Copies `git archive HEAD` (committed files only) to ~/Developer/PhotonHTTP on HOST, keeping
# its .build for incremental builds, then runs `swift build` and `swift test` with limited
# parallelism under a timeout. Prints the build errors and the test summary.
set -euo pipefail
cd "$(dirname "$0")/../.."
HOST="${1:?usage: test-remote.sh HOST [swift test args...]}"; shift
SSH=(ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST")
git archive --format=tar HEAD | "${SSH[@]}" 'mkdir -p ~/Developer/PhotonHTTP && cd ~/Developer/PhotonHTTP && rm -rf Sources Tests && tar xf -'
"${SSH[@]}" ". ~/.local/share/swiftly/env.sh && export SWIFT_BACKTRACE=enable=no && cd ~/Developer/PhotonHTTP && \
  timeout 3600 swift build -j ${JOBS:-3} 2>&1 | grep -E 'error:|Build complete' ; \
  timeout 3600 swift test -j ${JOBS:-3} $* 2>&1 | grep -E '✘|Test run with|error:|failed' | tail -60"
