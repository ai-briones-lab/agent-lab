#!/usr/bin/env bash
# Item 5: lab status shows idle containers (left by finished or stopped projects); ./lab prune removes them.
# Runs against a stub docker that keeps its containers in a file. Run: tests/idle.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

python3 "$SRC/tests/fixtures.py" "$T/lab"
# containers: name, project, agent, state, status
printf '%s\n' \
  'lab-pixel-quest-1	pixel-quest	1	running	Up 3 hours' \
  'lab-old-proj-1	old-proj	1	exited	Exited (0) 2 days ago' \
  'lab-old-proj-2	old-proj	2	exited	Exited (137) 2 days ago' \
  'lab-old-proj-chat	old-proj	chat	exited	Exited (0) 1 day ago' > "$T/containers"
cat > "$T/docker" <<'S'
#!/bin/sh
d="$(dirname "$0")"
case "$1" in
  ps) cat "$d/containers" ;;
  rm) grep -v "^$2	" "$d/containers" > "$d/c.new" || true; mv "$d/c.new" "$d/containers"; echo "$2" ;;
esac
S
chmod +x "$T/docker"
export LAB_ROOT="$T/lab" LAB_DOCKER="$T/docker"

out="$(python3 "$SRC/labstat.py" status)"
grep >/dev/null 'idle containers (2' <<<"$out" || fail "status: no idle section for 2 containers: $out"
grep >/dev/null -F 'lab-old-proj-1 [old-proj]' <<<"$out" || fail "status: idle worker missing"
idle="$(awk '/^idle containers/{on=1} on' <<<"$out")"
! grep >/dev/null -F 'pixel-quest-1' <<<"$idle" || fail "status: running container listed as idle"
! grep >/dev/null -F 'chat' <<<"$idle" || fail "status: chat container listed as idle"
ok "status lists idle worker containers only"

LAB=("$SRC/lab")
"${LAB[@]}" prune --dry-run >/dev/null 2>&1 || true
[ "$(wc -l < "$T/containers")" = 4 ] || fail "--dry-run removed something"
"${LAB[@]}" prune >"$T/prune.out" 2>&1 || { cat "$T/prune.out"; fail "prune failed"; }
left="$(cut -f1 "$T/containers" | tr '\n' ' ')"
[ "$left" = "lab-pixel-quest-1 lab-old-proj-chat " ] || fail "after prune left: $left"
ok "prune removes idle workers, keeps running and chat containers"

out="$(python3 "$SRC/labstat.py" status)"
! grep >/dev/null 'idle containers' <<<"$out" || fail "status still shows idle containers"
ok "status shows no idle section afterwards"
echo "PASS $passed"
