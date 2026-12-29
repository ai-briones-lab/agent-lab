#!/usr/bin/env bash
# Item 4: "lab status" lists each open chat session (also those opened with --new),
# and "lab chat-close <name> <id>" closes a single one. Stub docker, no real container.
# Contract: status prints one line per session with its id, title and link; chat-close
# ends that session's process in the chat container (docker exec ... <id>) and the session
# is gone from the list afterwards; other sessions stay. An unknown id fails.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }

mkdir -p "$T/lab"; cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"; : > "$T/lab/lab.conf"
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  exec)
    if [[ "$*" == *" lab-new "* ]]; then
      all="$*"; id="${all##* lab-new }"; n=$(( $(cat "$CALLS.n" 2>/dev/null || echo 0) + 1 )); echo $n > "$CALLS.n"
      mkdir -p "$STUB_LOGS/sessions"; echo "https://claude.ai/code/session_Test$n" > "$STUB_LOGS/sessions/$id.url"
    fi ;;
  ps) [ -e "$CALLS.created" ] && printf "chat\tlab-demo-chat\trunning\tUp 1 minute\t\t\n" ;;
  inspect) [ "$2" = -f ] && { [ -e "$CALLS.created" ] || exit 1; case "$3" in *Mounts*) echo /login ;; *) echo running ;; esac; } ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker" LAB_NEW_WAIT=3
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
P="$T/lab/projects/demo"; export STUB_LOGS="$P/logs/chat"

mkdir -p "$T/lab/secrets/chat-login"; echo "{}" > "$T/lab/secrets/chat-login/.credentials.json"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
# the chat agent is signed in and has a clone, as in tests/chat.sh
mkdir -p "$T/lab/secrets/chat-login"; echo "{}" > "$T/lab/secrets/chat-login/.credentials.json"
out1="$(lab chat demo --new --title "alpha topic" 2>&1)" || fail "chat --new (1) failed: $out1"
out2="$(lab chat demo --new --title "beta topic" 2>&1)" || fail "chat --new (2) failed: $out2"

st="$(lab status demo 2>&1)"
[[ "$st" == *"alpha topic"* && "$st" == *"beta topic"* ]] || fail "status does not list both sessions by title: $st"
[[ "$st" == *"session_Test1"* && "$st" == *"session_Test2"* ]] || fail "status does not show the sessions' links: $st"
ok "status lists each session opened with --new, with title and link"

line="$(grep 'alpha topic' <<<"$st" | head -n1)"
id="$(grep -oE '[0-9]{8}-[0-9]{6}-[0-9]+' <<<"$line" | head -n1)" || true
[ -n "$id" ] || fail "the session's id is not on its status line: $line"

out="$(lab chat-close demo "$id" 2>&1)" || fail "chat-close failed: $out"
grep -q "exec.*$id" "$CALLS" || fail "chat-close did not reach into the chat container for $id"
st="$(lab status demo 2>&1)"
[[ "$st" != *"alpha topic"* ]] || fail "closed session is still listed: $st"
[[ "$st" == *"beta topic"* ]] || fail "closing one session removed the other: $st"
ok "chat-close closes a single session and leaves the others"

if lab chat-close demo 19990101-000000-1 >/dev/null 2>&1; then fail "chat-close accepted an unknown id"; fi
ok "chat-close rejects an unknown id"
