#!/usr/bin/env bash
# Tests "./lab control" with a stub tmux that records what it is asked.
# Run: tests/control.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab" "$T/bin"
cp -r "$SRC/lab" "$T/lab/"
: > "$T/lab/lab.conf"
# The stub's session exists while the file $CALLS.session does.
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  has-session) [ -e "$CALLS.session" ] ;;
  new-session) touch "$CALLS.session" ;;
  kill-session) rm -f "$CALLS.session" ;;
esac
STUB
chmod +x "$T/bin/tmux"
export CALLS="$T/calls" PATH="$T/bin:$PATH"
unset LAB_ROOT
lab() { "$T/lab/lab" "$@"; }
wait_for() { local i; for i in $(seq 100); do grep -q -- "$1" "$CALLS" 2>/dev/null && return 0; sleep 0.1; done; return 1; }

out="$(lab control 2>&1)" || fail "lab control failed: $out"
grep -q "^new-session -d -s lab-control $T/lab/lab control --foreground" "$CALLS" || fail "the control room was not started in tmux: $(cat "$CALLS")"
ok "starts the control room in a tmux session"

: > "$CALLS"
out="$(lab control 2>&1)" || fail "second lab control failed: $out"
[[ "$out" == *"already running"* ]] && ! grep -q '^new-session' "$CALLS" || fail "a second control room was started: $out"
ok "does not start a second one"

: > "$CALLS"
out="$(lab control --restart 2>&1)" || fail "lab control --restart failed: $out"
[[ "$out" == *"every session open with it closes"* ]] || fail "--restart does not say that sessions close: $out"
! grep -q '^kill-session' "$CALLS" || fail "the control room was ended before the command answered"
wait_for '^new-session' || fail "the control room was not started again: $(cat "$CALLS")"
[ "$(grep -n '^kill-session -t lab-control' "$CALLS" | cut -d: -f1)" -lt "$(grep -n '^new-session -d -s lab-control' "$CALLS" | cut -d: -f1)" ] \
  || fail "not ended before being started again: $(cat "$CALLS")"
[ -e "$CALLS.session" ] || fail "no control room left after --restart"
ok "--restart answers first, then ends the control room and starts it again"

rm -f "$CALLS.session"; : > "$CALLS"
out="$(lab control --restart 2>&1)" || fail "--restart without a control room failed: $out"
grep -q '^new-session' "$CALLS" && ! grep -q '^kill-session' "$CALLS" || fail "--restart without a control room did not just start one"
ok "--restart starts the control room when none runs"

# What the Claude app shows: a fake claude records how Remote Control is started.
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s"\nsleep 30\n' "$T/claude-args" > "$T/bin/claude"
chmod +x "$T/bin/claude"
mkdir -p "$T/home"
(HOME="$T/home" timeout 5 "$T/lab/lab" control --foreground >/dev/null 2>&1) || true
args="$(cat "$T/claude-args" 2>/dev/null)" || fail "Remote Control was not started"
grep -A1 -x -- '--name' <<<"$args" | grep -x 'Control room' >/dev/null || fail "sessions are not named \"Control room\": $args"
grep -A1 -x -- '--remote-control-session-name-prefix' <<<"$args" | grep -x 'control-room' >/dev/null || fail "new sessions do not start with control-room: $args"
# The project in which the lab is developed is named like the lab's folder: neither name may title a session.
! grep -i -x -e 'agent[ -]lab' -e 'lab' -e "$(basename "$T/lab")" <<<"$args" >/dev/null || fail "a session title can be mistaken for a project's chat agent: $args"
ok "its sessions show in the Claude app as \"Control room\", not under a project's name"

if lab control --bogus >/dev/null 2>&1; then fail "unknown option accepted"; fi
ok "refuses unknown options"

echo "PASS $passed/6"
