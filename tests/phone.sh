#!/usr/bin/env bash
# Item 2: the dashboard's main and project views carry the viewport tag and a phone layout.
# (The 390px screenshots without sideways scroll belong to tests/screenshots.sh.)
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; PORT="${PORT:-8798}"
export CLAUDE_CONFIG_DIR="$T/no-claude"   # this machine's own login, and its end date, are not under test
trap 'kill "${SERVER:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
python3 "$SRC/tests/fixtures.py" "$T/lab" --evil
export LAB_ROOT="$T/lab" LAB_DOCKER="$T/lab/docker"
python3 "$SRC/labstat.py" serve --port "$PORT" 2>/dev/null &
SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "localhost:$PORT/app.js" && break; sleep 0.1; done
for path in / /p/pixel-quest; do
  curl -sf "localhost:$PORT$path" > "$T/page" || fail "$path: no page"
  grep -Eq "<meta name=.?viewport.? content=.?width=device-width,initial-scale=1" "$T/page" || fail "$path: viewport tag missing"
  # a phone rule: some max-width media query of at most 600px... or the 760px tiles rule
  grep -Eq '@media \(max-width:[0-9]{3}px\)' "$T/page" || fail "$path: no max-width media query for phones"
  # nothing may force a width above 390px: no fixed width/min-width of 391px+ outside a min-width media query
  sed -E 's/@media \(min-width:[0-9]+px\)\{[^}]*\{[^}]*\}\}//g' "$T/page" | tr '}' '\n' \
    | grep -E '(^|[;{])(min-)?width:[0-9]{3,}px' | grep -vE 'max-width|minmax|spark|tip' | grep -E '(^|[;{])(min-)?width:(39[1-9]|[4-9][0-9]{2}|[0-9]{4,})px' \
    && fail "$path: a fixed width wider than a 390px phone" || true
  echo "ok   $path: viewport tag and phone layout"
done
grep -Eq 'grid-template-columns:repeat\(2,1fr\)' "$T/page" || fail "phone: tiles do not drop to 2 columns"
