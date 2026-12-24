#!/bin/bash
# No shared locks on the request path (docs/PRIORITY.md, #0195).
#
#   scripts/check-shared-locks.sh            fail on a lock in neither list (runs with the tests)
#   scripts/check-shared-locks.sh --strict   also fail on known shared locks (M20 exit gate)
#   scripts/check-shared-locks.sh --list     print every lock declaration found
#
# Lists every stored or local declaration of a lock or atomic (`Mutex`, `Atomic`,
# `SharedMutex`, `pthread_mutex_t`, `os_unfair_lock`, `OSAllocatedUnfairLock`, `NSLock`,
# `NSRecursiveLock`, `NSCondition`) and every `func withLock` in the server's targets, keyed
# `path|Type.symbol` (the innermost enclosing type, by indentation), and fails on any key
# that scripts/shared-locks-allowlist.txt does not list. Locks the audit found shared between
# connections are in scripts/shared-locks-findings.txt: reported, and fatal with --strict. It
# also fails on entries that no longer match a declaration, so the lists stay an audit of the
# code as it is.
#
# Each allowlist entry names the owner (per connection / per stream / per loop / per shard /
# startup-reload-shutdown / blocking-pool miss path / per process, off the request path) and
# why it is not shared between connections per request. A lock that is shared between
# connections per request or per connection does not go in the allowlist: remove the sharing
# (docs/PRIORITY.md rule 4). Anything else needs the owner's approval and a contention
# benchmark (scripts/bench-servers.sh at c=16 and c=64, keep-alive and close).
#
# Portable: bash, grep, awk, sort (macOS and Linux). Runs in well under a second; the
# IntegrationTests suite runs it with every `swift test` (SharedLocksCheckTests).

set -o pipefail
cd "$(dirname "$0")/.."

ALLOWLIST=scripts/shared-locks-allowlist.txt
FINDINGS=scripts/shared-locks-findings.txt

# Targets with request-path, connection-path or serving code. Not scanned: HTTPTestSupport
# and sws-bench (tests and benchmarks), and the C shims.
TARGETS="HTTPCore HTTP1 HTTP2 HTTP3 HTTPServer NetworkTransport StaticFiles ConfigFile
AccessLog Auth Compression Proxy WebSockets Router VirtualHosts HPACK QPACK HeaderCompression
HTTPClient ACME OpenIDConnect Photon"

LOCK_TYPES='Mutex|Atomic|SharedMutex|pthread_mutex_t|os_unfair_lock|OSAllocatedUnfairLock|NSLock|NSRecursiveLock|NSCondition'

declarations() {
  local dirs=()
  for t in $TARGETS; do [ -d "Sources/$t" ] && dirs+=("Sources/$t"); done
  find "${dirs[@]}" -name '*.swift' | LC_ALL=C sort | while read -r file; do
    awk -v file="$file" -v types="$LOCK_TYPES" '
      function indent(s) { match(s, /^[ \t]*/); return RLENGTH }
      {
        line = $0
        # Strip line comments (no lock declaration has "//" inside a string).
        sub(/\/\/.*/, "", line)
        if (line ~ /^[ \t]*$/ || line ~ /^[ \t]*#/) next
        # Continuations of a declaration: a `where` clause or an opening brace on its own line.
        if (line ~ /^[ \t]*(where[ \t]|\{[ \t]*$)/) next
        ind = indent(line)
        # A line at or left of a type declaration'"'"'s indentation ends that type.
        while (depth > 0 && ind <= tind[depth]) depth--
        if (line ~ /^[ \t]*((public|package|internal|private|fileprivate|final|open|indirect|nonisolated|@[A-Za-z_]+(\([^)]*\))?)[ \t]+)*(class|struct|enum|actor|extension|protocol)[ \t]+[A-Za-z_]/) {
          decl = line
          sub(/^.*(class|struct|enum|actor|extension|protocol)[ \t]+/, "", decl)
          match(decl, /^[A-Za-z_][A-Za-z0-9_.]*/)
          depth++; tind[depth] = ind; tname[depth] = substr(decl, 1, RLENGTH)
          next
        }
        scope = ""
        for (i = 1; i <= depth; i++) scope = scope (scope == "" ? "" : ".") tname[i]
        if (scope == "") scope = "<file>"
        if (line ~ ("(^|[^A-Za-z0-9_])(let|var)[ \t]+[A-Za-z_][A-Za-z0-9_]*.*(^|[^A-Za-z0-9_])(" types ")([^A-Za-z0-9_]|$)")) {
          match(line, /(let|var)[ \t]+[A-Za-z_][A-Za-z0-9_]*/)
          name = substr(line, RSTART, RLENGTH); sub(/^(let|var)[ \t]+/, "", name)
          print file "|" scope "." name
        } else if (line ~ /func[ \t]+withLock[^A-Za-z0-9_]/) {
          print file "|" scope ".withLock()"
        }
      }' "$file"
  done
}

found=$(declarations | LC_ALL=C sort -u) || { echo "check-shared-locks: scan failed" >&2; exit 2; }

case "${1:-}" in
  --list) echo "$found"; exit 0 ;;
  --strict) STRICT=1 ;;
  "") STRICT= ;;
  *) echo "usage: $0 [--list | --strict]" >&2; exit 2 ;;
esac

for f in "$ALLOWLIST" "$FINDINGS"; do
  [ -f "$f" ] || { echo "check-shared-locks: missing $f" >&2; exit 2; }
done

# Entry lines: `path|Type.symbol  owner: why`; `#` comments and blank lines are skipped.
entries() { grep -v '^[[:space:]]*#' "$1" | grep -v '^[[:space:]]*$'; }
keys() { entries "$1" | awk '{print $1}' | LC_ALL=C sort -u; }

allowed=$(keys "$ALLOWLIST")
known=$(keys "$FINDINGS")
listed=$(printf '%s\n%s\n' "$allowed" "$known" | grep . | LC_ALL=C sort -u)

new=$(LC_ALL=C comm -23 <(echo "$found") <(echo "$listed"))
stale=$(LC_ALL=C comm -13 <(echo "$found") <(echo "$listed"))
both=$(LC_ALL=C comm -12 <(echo "$allowed") <(echo "$known"))
# Every entry must carry an owner and a reason.
bare=$( { entries "$ALLOWLIST"; entries "$FINDINGS"; } | awk 'NF < 3 {print $1}')

status=0
report() {   # title, list
  [ -z "$2" ] && return
  echo "check-shared-locks: $1"
  echo "$2" | sed 's/^/  /'
  status=1
}
report "lock or atomic declarations in neither $ALLOWLIST nor $FINDINGS:" "$new"
if [ -n "$new" ]; then
  echo "  Remove the sharing (docs/PRIORITY.md). If the lock belongs to one connection, stream,"
  echo "  loop or shard, or runs only at startup, reload or shutdown, add it to the allowlist"
  echo "  with its owner and why no two connections take it per request."
fi
report "entries with no matching declaration (fixed or renamed: update the list):" "$stale"
report "entries in both the allowlist and the findings:" "$both"
report "entries without an owner and reason:" "$bare"

n_known=$(echo "$known" | grep -c .)
if [ "$n_known" -gt 0 ]; then
  if [ -n "$STRICT" ]; then
    report "shared between connections per request or per connection ($FINDINGS):" "$known"
  else
    echo "check-shared-locks: $n_known KNOWN SHARED LOCKs remain ($FINDINGS); --strict fails on them"
  fi
fi
[ $status -eq 0 ] && echo "check-shared-locks: $(echo "$found" | grep -c .) declarations checked, none unlisted"
exit $status
