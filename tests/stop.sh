#!/usr/bin/env bash
# Tests what "./lab stop", "./lab start" and "./lab chat-stop" touch and say, and how "./lab status" tells a
# stopped chat container from none, with a stub docker that keeps its containers as files.
# Run: tests/stop.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab" "$T/c"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"

# A container is a file $C/<name> holding "<lab.agent> <state> <lab.auth>". "ps" answers in
# the formats lab and labstat.py ask for (labstat.py sends a real tab); "stop" and "rm" take names, as lab gives them.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
cmd="$1"; shift
case "$cmd" in
  run)
    name="" agent="" auth=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift ;;
        --label) case "$2" in lab.agent=*) agent="${2#lab.agent=}" ;; lab.auth=*) auth="${2#lab.auth=}" ;; esac; shift ;;
      esac
      shift
    done
    echo "$agent running $auth" > "$C/$name" ;;
  ps)
    all="$*"
    for f in "$C"/*; do
      [ -e "$f" ] || continue
      read -r agent state auth < "$f"; n="${f##*/}"
      [[ "$all" != *"label=lab.auth"* ]] || [ -n "$auth" ] || continue
      case "$all" in
        *'{{.Names}}\t{{.Label "lab.agent"}}'*) printf '%s\t%s\n' "$n" "$agent" ;;
        *'{{.Label "lab.agent"}}'?'{{.Names}}'*) printf '%s\t%s\t%s\t%s\t%s\t\n' "$agent" "$n" "$state" "$([ "$state" = running ] && echo "Up 2 hours" || echo "Exited (0) 3 hours ago")" "$auth" ;;
        *'{{.Label "lab.agent"}}'*) echo "$agent" ;;
        *) echo "$n" ;;
      esac
    done ;;
  stop) for a in "$@"; do [ ! -e "$C/$a" ] || { read -r agent _ auth < "$C/$a"; echo "$agent exited $auth" > "$C/$a"; }; done ;;
  start) read -r agent _ auth < "$C/$1"; echo "$agent running $auth" > "$C/$1" ;;
  rm) for a in "$@"; do [ "$a" = -f ] || rm -f "$C/$a"; done ;;
  inspect)
    [ "$1" = -f ] && [ -e "$C/$3" ] || exit 1
    case "$2" in *Mounts*) printf '%s\n' /login /work ;; *) read -r _ state _ < "$C/$3"; echo "$state" ;; esac ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" C="$T/c" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
. "$SRC/tests/origins.inc"
P="$T/lab/projects/demo"

lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
old_origins "$P"   # a worker team works in this project: it has the shared repositories
[ "$(cat "$C/lab-demo-chat")" = "chat running " ] || fail "the stub did not record the chat container: $(cat "$C"/* 2>&1)"
echo draft > "$P/work/draft.md"
# Two workers beside it, one of them from before containers carried lab.auth.
echo "1 running plan" > "$C/lab-demo-1"; echo "2 running " > "$C/lab-demo-2"
rules() { echo "$(git --git-dir "$1" config --get receive.denyNonFastForwards) $(git --git-dir "$1" config --get receive.denyDeletes)"; }

# stop: the worker team goes, the chat agent is not touched.
: > "$CALLS"
out="$(lab stop demo 2>&1)" || fail "lab stop failed: $out"
[ ! -e "$C/lab-demo-1" ] && [ ! -e "$C/lab-demo-2" ] || fail "lab stop left worker containers: $(ls "$C")"
[ "$(cat "$C/lab-demo-chat" 2>/dev/null)" = "chat running " ] || fail "lab stop touched the chat container: $(cat "$C/lab-demo-chat" 2>&1)"
! grep '^stop \|^rm \|^kill \|^restart ' "$CALLS" | grep -q 'lab-demo-chat' || fail "lab stop named the chat container in a command that ends it: $(cat "$CALLS")"
[ "$(cat "$P/work/draft.md")" = draft ] || fail "lab stop changed the chat agent's folder"
[[ "$out" == *"stopping 2 worker agent(s)"* && "$out" == *"stopped the worker agents of demo"* ]] || fail "lab stop does not say what it stopped: $out"
[[ "$out" == *"chat agent is left as it is (running)"* && "$out" == *"./lab chat-stop demo"* ]] || fail "lab stop does not say that the chat agent stays, and what ends it: $out"
[ "$(rules "$P/upstream.git")" = "false false" ] || fail "with the workers gone, the repositories still refuse force-pushes"
ok "stop removes the worker containers and leaves the chat agent, its sessions and its folder"

: > "$CALLS"
out="$(lab stop demo 2>&1)" || fail "lab stop failed without workers: $out"
[[ "$out" == *"demo has no worker containers: nothing to stop"* && "$out" == *"chat agent is left as it is"* ]] || fail "lab stop without workers: $out"
! grep -q '^stop \|^rm ' "$CALLS" && [ -e "$C/lab-demo-chat" ] || fail "lab stop without workers stopped something: $(cat "$CALLS")"
ok "stop in a project with only a chat agent stops nothing and says so"

# status: running, container stopped, no container.
echo '{"state": "running", "detail": "", "since": 1}' > "$P/logs/chat/state.json"   # what the container last wrote: it says nothing once it is gone
stat() { LAB_ROOT="$T/lab" python3 "$T/lab/labstat.py" status demo; }
out="$(stat)"; grep 'chat agent running' <<<"$out" >/dev/null || fail "status of a running chat agent: $out"
echo "chat exited " > "$C/lab-demo-chat"
out="$(stat)"
grep 'chat agent stopped (container stopped, Exited (0) 3 hours ago: ./lab chat starts it again)' <<<"$out" >/dev/null || fail "status does not say that the chat container exists and is stopped: $out"
! grep 'no container' <<<"$out" >/dev/null || fail "status says 'no container' of a stopped one: $out"
json="$(LAB_ROOT="$T/lab" python3 "$T/lab/labstat.py" status demo --json)"
python3 - "$json" <<'PY' || fail "status --json of a stopped chat container"
import json, sys
c = json.loads(sys.argv[1]); c = (c[0] if isinstance(c, list) else c.get("projects", [c])[0])["chat"]
assert c["state"] == "stopped" and c["container"] and c["container"]["state"] == "exited", c
PY

# chat-stop: a stopped container is removed and named as such; none is said to be none.
: > "$CALLS"
out="$(lab chat-stop demo 2>&1)" || fail "chat-stop of a stopped container failed: $out"
[[ "$out" == *"chat container of demo was not running (exited): removed it"* && "$out" == *"projects/demo/work"* ]] || fail "chat-stop of a stopped container: $out"
[[ "$out" != *"sessions are closed"* ]] || fail "chat-stop claims to have closed sessions of a container that was not running: $out"
[ ! -e "$C/lab-demo-chat" ] || fail "chat-stop left the stopped container"
out="$(stat)"
grep 'chat agent stopped (no container: ./lab chat creates one)' <<<"$out" >/dev/null || fail "status does not say that there is no chat container: $out"
! grep 'container stopped' <<<"$out" >/dev/null || fail "status says 'container stopped' where there is none: $out"
ok "status tells a stopped chat container from none"

: > "$CALLS"
out="$(lab chat-stop demo 2>&1)" || fail "chat-stop without a container failed: $out"
[[ "$out" == *"demo has no chat container: nothing to stop"* && "$out" != *"removed"* && "$out" != *"stopped the chat agent"* ]] || fail "chat-stop without a container: $out"
! grep -q '^stop \|^rm ' "$CALLS" || fail "chat-stop without a container ran: $(cat "$CALLS")"
out="$(lab stop demo 2>&1)" || fail "lab stop failed in a project without containers: $out"
[[ "$out" != *"chat agent"* ]] || fail "lab stop speaks of a chat agent where there is no container: $out"
[ "$(cat "$P/work/draft.md")" = draft ] || fail "the chat agent's folder did not stay"
ok "chat-stop says which of the three it found: running, stopped, or no container"

# start: the worker team comes up, the chat agent is not started (the mirror of stop).
: > "$CALLS"
out="$(lab start demo 2>&1)" || fail "lab start failed in a project with only a chat agent: $out"
[[ "$out" == *"demo has no worker team: nothing to start"* ]] || fail "lab start without a team does not say that there is nothing to start: $out"
[[ "$out" == *"chat agent is not started by this (no container): ./lab chat demo starts that one"* ]] || fail "lab start does not say that the chat agent stays down, and what starts it: $out"
! grep -q '^run \|^start ' "$CALLS" && [ -z "$(ls "$C")" ] || fail "lab start created a container in a project without a team: $(cat "$CALLS")"
echo "chat exited " > "$C/lab-demo-chat"
mkdir -p "$T/lab/secrets"; (umask 077; echo "ANTHROPIC_API_KEY=test-key" > "$T/lab/secrets/worker.env")
: > "$CALLS"
out="$(lab start demo --agents 2 2>&1)" || fail "lab start --agents 2 failed: $out"
[ "$(cat "$C/lab-demo-1" 2>/dev/null)" = "1 running api" ] && [ "$(cat "$C/lab-demo-2" 2>/dev/null)" = "2 running api" ] || fail "lab start did not start the two workers: $(ls "$C") $out"
[ "$(cat "$C/lab-demo-chat")" = "chat exited " ] || fail "lab start started the stopped chat container: $(cat "$C/lab-demo-chat")"
! grep '^run \|^start \|^restart ' "$CALLS" | grep -q 'lab-demo-chat' || fail "lab start named the chat container in a command that starts it: $(cat "$CALLS")"
[[ "$out" == *"started agent 2"* && "$out" == *"chat agent is not started by this (exited): ./lab chat demo starts that one"* ]] || fail "lab start with a stopped chat container: $out"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed on a stopped chat container"
[ "$(cat "$C/lab-demo-chat")" = "chat running " ] || fail "lab chat did not start the stopped chat container"
: > "$CALLS"
out="$(lab start demo 2>&1)" || fail "lab start failed beside a running chat agent: $out"
[[ "$out" != *"chat agent"* ]] || fail "lab start speaks of a chat agent that is running: $out"
! grep -q 'lab-demo-chat' <(grep '^run \|^start \|^stop \|^rm ' "$CALLS") || fail "lab start touched the running chat container: $(cat "$CALLS")"
if out="$(lab start demo --chat-model opus 2>&1)"; then fail "lab start took an option it does not have: $out"; fi
[[ "$out" == *"usage: lab start <name> [--agents N]"* ]] || fail "lab start with an unknown option: $out"
ok "start brings up the worker team only: the chat agent is started by chat and by nothing else"

echo "PASS $passed/5"
