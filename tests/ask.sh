#!/usr/bin/env bash
# Tests "./lab ask": a message handed to a project's chat agent, and its answer. The stub
# docker runs what would run in the chat container right here, with a fake "claude".
# Run: tests/ask.sh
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

mkdir -p "$T/lab/secrets/chat-login" "$T/bin" "$T/work"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
echo '{"fake":"login"}' > "$T/lab/secrets/chat-login/.credentials.json"
P="$T/lab/projects/demo"

# The fake claude records how it was called, then answers as $FAKE says.
cat > "$T/bin/claude" <<'FAKE'
#!/usr/bin/env bash
{ echo "args: $*"; echo "cwd: $PWD"; echo "api key: ${ANTHROPIC_API_KEY:-none}"; echo "token: ${CLAUDE_CODE_OAUTH_TOKEN:-none}"; cat; } > "$SEEN"
case "$(cat "$FAKE")" in
  slow) sleep 2; echo '{"result":"done after a while","is_error":false}' ;;
  broken) echo "Not logged in" >&2; exit 1 ;;
  *) echo '{"result":"I renamed the file and pushed.","is_error":false}' ;;
esac
FAKE
chmod +x "$T/bin/claude"

cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  inspect) [ -e "$CALLS.created" ] || exit 1; case "$3" in *Mounts*) echo /login ;; *) echo running ;; esac ;;
  exec)   # exec -d <container> bash -c <script> lab-ask <id> <limit>: the container's /logs is the project's logs/chat
    [ "$2 $4 $5" = "-d bash -c" ] || exit 1
    shift 3
    MODEL=chat-model ANTHROPIC_API_KEY=worker-key CLAUDE_CODE_OAUTH_TOKEN=worker-token PATH="$BIN:$PATH" \
      LAB_ASK_DIR="$LOGS/asks" LAB_ASK_WORK="$WORK" LAB_ASK_HOME="$WORK" "$@" >/dev/null 2>&1 &
    ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker" BIN="$T/bin" WORK="$T/work" LOGS="$P/logs/chat" SEEN="$T/seen" FAKE="$T/fake"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
echo quick > "$FAKE"

lab chat demo --model chat-model >/dev/null 2>&1 || fail "lab chat failed"
out="$(lab ask demo --result 2>&1)" && fail "--result succeeded although nothing was asked"
[[ "$out" == *"nothing was asked of demo yet"* ]] || fail "--result before any request should say so: $out"
rm "$CALLS.created"
out="$(lab ask demo "rename it" 2>&1)" && fail "asked a chat agent that is not running: $out"
[[ "$out" == *"no chat agent running"*"./lab chat demo"* ]] || fail "no clear reason when the chat agent is down: $out"
touch "$CALLS.created"
ok "says why it cannot deliver when the chat agent is not running"

out="$(lab ask demo 'Rename notes.txt to "NOTES.md"; then push' 2>&1)" || fail "lab ask failed: $out"
[[ "$out" == *"answer from the chat agent of demo"* && "$out" == *"I renamed the file and pushed."* ]] || fail "the answer did not come back: $out"
grep -q 'Rename notes.txt to "NOTES.md"; then push' "$SEEN" || fail "the message did not reach the agent unchanged: $(cat "$SEEN")"
grep -q "control room" "$SEEN" || fail "the agent is not told where the message comes from"
ok "delivers the message and prints the agent's answer"

grep -q '^args: -p --permission-mode bypassPermissions .*--model chat-model' "$SEEN" || fail "not a headless session on the chat model: $(head -n 1 "$SEEN")"
grep -q "^cwd: $T/work" "$SEEN" || fail "the agent does not work in the project's clone"
grep -q '^api key: none' "$SEEN" && grep -q '^token: none' "$SEEN" || fail "a worker credential reached the session: it must use the claude.ai login"
exec_line="$(grep '^exec ' "$CALLS" | tail -n 1)"
[[ "$exec_line" == "exec -d lab-demo-chat bash -c"* ]] || fail "not run in the chat container, detached: ${exec_line:0:80}"
[[ "$exec_line" != *"Rename notes.txt"* ]] || fail "the message is on a command line (it belongs in a file)"
ok "runs beside the human's sessions: same container, same clone, the claude.ai login"

echo slow > "$FAKE"
out="$(lab ask demo "a long job" --wait 0 2>&1)" || fail "lab ask --wait 0 failed: $out"
[[ "$out" == *"is working on it"* ]] || fail "no acknowledgement for a request still running: $out"
id="$(sed -n 's/.*--result \([0-9-]*\).*/\1/p' <<<"$out")"
[ -n "$id" ] || fail "the acknowledgement does not say how to get the answer: $out"
for _ in $(seq 60); do [ -e "$P/logs/chat/asks/$id.rc" ] && break; sleep 0.2; done
out="$(lab ask demo --result "$id" 2>&1)" || fail "--result failed: $out"
[[ "$out" == *"done after a while"* ]] || fail "--result did not print the answer: $out"
[[ "$(lab ask demo --result 2>&1)" == *"done after a while"* ]] || fail "--result without an id should show the latest request"
ok "acknowledges a long request and gives its answer later"

echo broken > "$FAKE"
out="$(lab ask demo "anything" 2>&1)" && fail "a failed request reported success: $out"
[[ "$out" == *"failed (exit 1"* && "$out" == *"Not logged in"* ]] || fail "a failed request should show why: $out"
ok "a failed request exits non-zero and shows the reason"

if lab ask demo --result '../../../etc/passwd' >/dev/null 2>&1; then fail "an odd request id was accepted"; fi
if lab ask nope "hello" >/dev/null 2>&1; then fail "asked a project that does not exist"; fi
if lab ask demo >/dev/null 2>&1; then fail "an empty message was accepted"; fi
# The answer files are written inside the container: a link must not be followed.
echo quick > "$FAKE"; id2=20990101-000000-1; echo x > "$P/logs/chat/asks/$id2.msg"; echo 0 > "$P/logs/chat/asks/$id2.rc"
echo TOPSECRET > "$T/outside"; ln -s "$T/outside" "$P/logs/chat/asks/$id2.out"
[[ "$(lab ask demo --result "$id2" 2>&1 || true)" != *TOPSECRET* ]] || fail "followed a link planted in the answer files"
rm "$P/logs/chat/asks/$id2.rc" "$P/logs/chat/asks/$id2.out"; echo 0 > "$T/rc"; ln -s "$T/rc" "$P/logs/chat/asks/$id2.rc"
echo "an answer" > "$P/logs/chat/asks/$id2.out"
[[ "$(lab ask demo --result "$id2" 2>&1 || true)" != *"answer from"* ]] || fail "followed a link planted as the exit status"
rm "$P/logs/chat/asks/$id2".*
mv "$P/logs/chat/asks" "$T/asks-moved"; mkdir "$T/elsewhere"; ln -s "$T/elsewhere" "$P/logs/chat/asks"
if lab ask demo "write somewhere else" >/dev/null 2>&1; then fail "wrote a request through a folder replaced by a link"; fi
[ -z "$(ls "$T/elsewhere")" ] || fail "a file was written outside the project: $(ls "$T/elsewhere")"
rm "$P/logs/chat/asks"; mv "$T/asks-moved" "$P/logs/chat/asks"
ok "refuses odd ids and does not follow links left by the agent"

if out="$(lab steer demo "use tabs" 2>&1)"; then fail "lab steer left a message in a project nobody reads NOTES.md in: $out"; fi
[[ "$out" == *"no worker team"*"./lab ask demo"* ]] || fail "steer should point to ask for a chat-only project: $out"
ok "steer on a chat-only project points to ask"

echo "PASS $passed"
