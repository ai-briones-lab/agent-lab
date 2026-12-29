#!/usr/bin/env bash
# Item 8: "lab prune --keep N" removes worker images and session logs beyond the N newest.
# Contract: `docker images` (stub) lists lab-worker:<tag> newest first; :latest and :previous
# are never removed; of the others the first N stay, the rest go via `docker rmi`.
# Session logs: of projects/*/logs/*/*.jsonl (with their .stderr) the N newest per folder stay.
# Without --keep a default is used (and more than 3 of anything is kept). Stub docker only.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

mkdir -p "$T/lab"; cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"; : > "$T/lab/lab.conf"
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  images) printf 'lab-worker:latest\nlab-worker:previous\nlab-worker:claude-previous\nlab-worker:20261105\nlab-worker:20261104\nlab-worker:20261103\nlab-worker:20261102\n' ;;
  ps) ;;
esac
exit 0
STUB
chmod +x "$T/docker"; : > "$T/calls"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
lab() { "$T/lab/lab" "$@"; }

L="$T/lab/projects/demo/logs/agent-1"; mkdir -p "$L"
for i in 1 2 3 4 5; do
  echo "{}" > "$L/2026110${i}-100000_x.jsonl"; echo e > "$L/2026110${i}-100000_x.stderr"
  touch -d "2026-11-0$i 10:00" "$L/2026110${i}-100000_x.jsonl"
done

lab prune --keep 2 > "$T/out" 2>&1 || { cat "$T/out"; fail "lab prune --keep 2 failed"; }
grep -q "rmi.*20261103" "$T/calls" || fail "surplus image 20261103 not removed"
grep -q "rmi.*20261102" "$T/calls" || fail "surplus image 20261102 not removed"
for k in latest previous claude-previous 20261105 20261104; do
  ! grep -q "rmi.*lab-worker:$k\b" "$T/calls" || fail "kept image $k was removed"
done
ok "only surplus images removed"
[ ! -e "$L/20261101-100000_x.jsonl" ] && [ ! -e "$L/20261103-100000_x.jsonl" ] || fail "old logs remain"
[ ! -e "$L/20261101-100000_x.stderr" ] || fail "stderr of removed log remains"
[ -e "$L/20261104-100000_x.jsonl" ] && [ -e "$L/20261105-100000_x.jsonl" ] || fail "newest logs were removed"
ok "logs beyond 2 removed, newest kept"
lab prune --keep 2 > "$T/out" 2>&1 || fail "second prune failed"
[ -e "$L/20261105-100000_x.jsonl" ] || fail "second prune removed too much"
lab prune --keep x >/dev/null 2>&1 && fail "non-numeric --keep accepted"
ok "rotation"
