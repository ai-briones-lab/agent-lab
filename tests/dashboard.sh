#!/usr/bin/env bash
# Tests "./lab status" and the web dashboard against a fake lab (tests/fixtures.py):
# no Docker and no agents needed. Run: tests/dashboard.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
PORT="${PORT:-8799}"
trap 'kill "${SERVER:-}" 2>/dev/null || true; rm -rf "$T"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

python3 "$SRC/tests/fixtures.py" "$T/lab" --evil
export LAB_ROOT="$T/lab" LAB_DOCKER="$T/lab/docker"
stat() { python3 "$SRC/labstat.py" "$@"; }

# --- status reads the main branch (the shared repo's HEAD is parked elsewhere)
out="$(stat status)"
grep -q '■ pixel-quest \[running\] tasks 23/41' <<<"$out" || fail "status: pixel-quest progress missing"
grep -q '■ invoice-parser \[stuck\]' <<<"$out" || fail "status: invoice-parser should be stuck"
grep -q '■ tiny-db \[done\] tasks 30/30' <<<"$out" || fail "status: tiny-db should be done"
grep -q '■ markdown-lsp \[running\] bootstrapping' <<<"$out" || fail "status: markdown-lsp should be bootstrapping"
grep -q '1 message from you not handled yet' <<<"$out" || fail "status: pending message missing"
ok "status shows progress, states and pending messages"

stat status --json | python3 -c '
import json, sys
p = {x["name"]: x for x in json.load(sys.stdin)}
assert "history" not in p["pixel-quest"], "status --json should stay cheap"
assert sum(t["status"] == "doing" for t in p["pixel-quest"]["tasks"]["items"]) == 3
' || fail "status --json"
ok "status --json lists tasks, without the dashboard-only extras"

# --- the dashboard
python3 "$SRC/labstat.py" serve --port "$PORT" 2>/dev/null &
SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "localhost:$PORT/app.js" && break; sleep 0.1; done
get() { curl -sf "localhost:$PORT$1"; }

for path in / /p/pixel-quest /p/invoice-parser /p/tiny-db /p/markdown-lsp /p/evil /log/pixel-quest/1 /log/evil/1 \
            /log/pixel-quest/99 /app.js /api/status; do
  get "$path" > /dev/null || fail "GET $path"
done
ok "every page answers 200"

[ "$(curl -s -o /dev/null -w '%{http_code}' "localhost:$PORT/p/nope")" = 404 ] || fail "unknown project should be 404"
[ "$(curl -s -o /dev/null -w '%{http_code}' "localhost:$PORT/p/..%2f..")" = 404 ] || fail "odd path should be 404"
ok "unknown paths answer 404"

hdr="$(curl -s -D - -o /dev/null "localhost:$PORT/" | tr -d '\r')"
grep -q "^Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'self'; connect-src 'self'" <<<"$hdr" \
  || fail "missing or weaker Content-Security-Policy"
grep -q '^X-Frame-Options: DENY' <<<"$hdr" || fail "missing X-Frame-Options"
ok "security headers are set"

# Agent-controlled text (tasks, commits, notes, state, logs) must never reach the page as markup.
for path in / /p/evil /log/evil/1; do
  get "$path" > "$T/page"
  ! grep -q '<script>alert\|<img src=x' "$T/page" || fail "$path: unescaped agent text"
  [ "$(grep -o '<script' "$T/page" | wc -l)" = 1 ] || fail "$path: expected exactly one script tag (app.js)"
done
get /p/evil | grep -q '&lt;script&gt;alert(1)' || fail "/p/evil: the escaped text should be visible"
ok "agent-controlled text is escaped"

get / > "$T/page"
grep -q 'invoice-parser</a></b> · Stuck' "$T/page" || fail "overview: stuck project not flagged"
grep -q 'Agent 4 is running but has written nothing' "$T/page" || fail "overview: silent agent not flagged"
grep -q '<title>(' "$T/page" || fail "overview: title should count what needs attention"
ok "overview flags what needs attention"

get /p/pixel-quest > "$T/page"
for want in 'Tasks done over time' 'Last 24 hours' 'In progress · 3' 'Up next · 15' 'Done · 23' 'Your messages' \
            "class='seg live'" 'class=cm' 'class=hit'; do
  grep -q "$want" "$T/page" || fail "project page: missing $want"
done
ok "project page has the chart, timeline, tasks and messages"

get /p/markdown-lsp | grep -q 'bootstrapping' || fail "bootstrapping project page"
get /api/status | python3 -c '
import json, sys
p = {x["name"]: x for x in json.load(sys.stdin)}
q = p["pixel-quest"]
assert q["history"][-1]["done"] == 23 and q["history"][-1]["total"] == 41, q["history"][-1]
assert q["eta_seconds"] and q["activity"] and len(q["messages"]) == 2
assert p["tiny-db"]["done"] and p["markdown-lsp"]["tasks"] is None
' || fail "/api/status"
ok "/api/status carries history, pace and messages"

echo "PASS $passed"
