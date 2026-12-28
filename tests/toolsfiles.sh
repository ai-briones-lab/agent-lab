#!/usr/bin/env bash
# Item 3: ./lab status and the dashboard show each project's extra tools and what is in its /files folder.
# Runs against the fake lab of tests/fixtures.py. Run: tests/toolsfiles.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export CLAUDE_CONFIG_DIR="$T/no-claude"   # this machine's own login, and its end date, are not under test
SERVER=""
trap '[ -z "$SERVER" ] || kill "$SERVER" 2>/dev/null; rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

python3 "$SRC/tests/fixtures.py" "$T/lab"
export LAB_ROOT="$T/lab" LAB_DOCKER="$T/lab/docker"
P="$T/lab/projects"
printf 'chromium\nzzz-tool-two\n' > "$P/pixel-quest/tools"
mkdir -p "$P/pixel-quest/files"
echo x > "$P/pixel-quest/files/zzz-brief.pdf"; echo y > "$P/pixel-quest/files/zzz-data.csv"
# tiny-db has neither: nothing of pixel-quest's may show up under it.

block() { awk -v n="$2" '/^■ /{on=index($0,"■ " n " ")==1} on' <<<"$1"; }

out="$(python3 "$SRC/labstat.py" status)"
pq="$(block "$out" pixel-quest)"
for s in chromium zzz-tool-two zzz-brief.pdf zzz-data.csv; do
  grep >/dev/null -F "$s" <<<"$pq" || fail "status: '$s' missing under pixel-quest: $pq"
done
td="$(block "$out" tiny-db)"
! grep >/dev/null 'chromium\|zzz-' <<<"$td" || fail "status: tools or files of another project under tiny-db: $td"
ok "status shows each project's tools and its /files contents"

PORT=$((20000 + RANDOM % 20000))
python3 "$SRC/labstat.py" serve --port "$PORT" 2>/dev/null &
SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "localhost:$PORT/app.js" && break; sleep 0.1; done
page="$(curl -sf "localhost:$PORT/p/pixel-quest")"
for s in chromium zzz-tool-two zzz-brief.pdf zzz-data.csv; do
  grep >/dev/null -F "$s" <<<"$page" || fail "dashboard: '$s' missing on the project page"
done
other="$(curl -sf "localhost:$PORT/p/tiny-db")"
! grep >/dev/null 'zzz-' <<<"$other" || fail "dashboard: files of another project on tiny-db's page"
ok "the project page shows tools and /files contents"

echo "PASS $passed"
