#!/usr/bin/env bash
# Tests "./lab chat" with a stub docker that records how the container is created.
# Run: tests/chat.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab"
cp -r "$SRC/lab" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"

# The stub knows no container until "run" was called, then reports it as running.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  inspect) [ "$2" = -f ] && { [ -e "$CALLS.created" ] && echo running || exit 1; } ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
P="$T/lab/projects/demo"

out="$(lab chat demo 2>&1)" || fail "lab chat failed without a worker token: $out"
grep -q '^AGENTS=0' "$P/project.env" || fail "a chat-only project must have no worker agents"
grep -q '^CHAT_MODEL=claude-fable-5-2' "$P/project.env" || fail "default chat model not recorded"
ok "creates a chat-only project without needing a worker token"

run="$(grep '^run ' "$CALLS")"
[ "$(printf '%s\n' "$run" | wc -l)" = 1 ] || fail "expected exactly one container, got: $run"
[[ "$run" == *"--name lab-demo-chat"* && "$run" == *"-e MODE=chat"* && "$run" == *"-e MODEL=claude-fable-5-2"* ]] \
  || fail "chat container not started as expected: $run"
[[ "$run" == *"$P/chat-home:/home/chat"* ]] || fail "the login directory is not mounted"
[ "$(stat -c %a "$P/chat-home")" = 700 ] || fail "the login directory must be private"
ok "starts one chat container with a private, persistent home"

[[ "$run" != *"--env-file"* && "$run" != *"secrets"* ]] || fail "worker secrets reached the chat container: $run"
ok "keeps the worker secrets out of the chat container"

[[ "$out" == *"chat-login demo"* ]] || fail "no hint to sign in: $out"
ok "tells the human to sign in the first time"

: > "$CALLS"
lab chat demo >/dev/null 2>&1 || fail "second lab chat failed"
! grep -q '^run ' "$CALLS" || fail "a second container was created"
ok "running it again does not create a second container"

if lab chat demo --model 'x; rm -rf /' >/dev/null 2>&1; then fail "bad model name accepted"; fi
lab chat demo --model opus >/dev/null 2>&1 || fail "--model refused"
grep -q '^CHAT_MODEL=opus' "$P/project.env" || fail "--model not recorded"
ok "validates and records --model"

echo "PASS $passed/6"
