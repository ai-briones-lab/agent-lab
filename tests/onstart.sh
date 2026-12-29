#!/usr/bin/env bash
# Tests a project's start script: an executable /work/.claude/scripts/on-start is run by the
# chat container's loop at each start, never blocks it, and ./lab status says how it went.
# Real setsid and timeout; stub docker (tests/containers.inc).
# Run: tests/onstart.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

# --- the container's side: on_start and write_status of worker/loop.sh, run on their own
fns="$(sed -n -e '/^  on_start() {$/,/^  }$/p' -e '/^  write_status() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"on_start() {"* && "$fns" == *"write_status() {"* ]] || fail "on_start or write_status not found in worker/loop.sh"
eval "$fns"
grep -q '^  on_start 2>>' "$SRC/worker/loop.sh" || fail "the chat loop never calls on_start"
# Only a chat agent's loop runs it: the call is inside the chat branch, which ends with "exit 0".
[ "$(grep -n '^  on_start 2>>' "$SRC/worker/loop.sh" | cut -d: -f1)" -gt "$(grep -n '^if \[ "\${MODE:-}" = chat \]; then$' "$SRC/worker/loop.sh" | cut -d: -f1)" ] \
  && [ "$(grep -n '^  on_start 2>>' "$SRC/worker/loop.sh" | cut -d: -f1)" -lt "$(grep -n '^  state stopped "container stopped"$' "$SRC/worker/loop.sh" | cut -d: -f1)" ] \
  || fail "on_start is not called in the chat agent's part of the loop"

W="$T/work"; LG="$T/logs"; HOOK="$W/.claude/scripts/on-start"; REC="$LG/on-start.json"
mkdir -p "$W/.claude/scripts" "$W/repo" "$LG" "$T/home"; git -C "$W/repo" init -q
start() { ( set +e +o pipefail; LOGS="$LG" ON_START="$HOOK" ON_START_TIMEOUT="${LIMIT:-20}" on_start ); }   # the loop runs without -e
ws() { ( set +e +o pipefail; HOME="$T/home" LOGS="$LG" WORK="$W/repo" ROOT="$W" PROJECT=demo CGROUP="$T/none" write_status ) || fail "write_status failed"; }
until_state() { # until_state <state>: wait up to 20 s for the record to say so
  local i; for i in $(seq 100); do [ "$(jq -r .state "$REC" 2>/dev/null)" = "$1" ] && return 0; sleep 0.2; done; return 1
}

start || fail "on_start failed in a project without a script"
[ ! -e "$REC" ] && [ ! -e "$LG/on-start.log" ] || fail "a project without a script got a record or a log"
ws; [ "$(jq -c 'has("on_start")' "$LG/status.json")" = false ] || fail "the status file of a project without a script names one: $(cat "$LG/status.json")"
printf '#!/bin/sh\necho ran > "%s/ran"\n' "$T" > "$HOOK"   # there, but not executable
start; sleep 0.5; [ ! -e "$T/ran" ] && [ ! -e "$REC" ] || fail "a script that is not executable was run"
mkdir "$T/dir"; ( HOOK="$T/dir"; start ) && [ ! -e "$REC" ] || fail "a folder at the script's place was taken for one"
ok "without an executable script nothing runs and nothing is recorded"

cat > "$HOOK" <<HOOKEOF
#!/bin/sh
echo "hello from the hook, args=\$# in \$(pwd)"
id -u > "$T/uid"
[ -t 0 ] && echo tty > "$T/tty"
setsid sh -c 'sleep 30 & echo \$! > "$T/daemon.pid"' > /dev/null 2>&1
exit 0
HOOKEOF
chmod +x "$HOOK"
t0="$(date +%s)"; start; until_state ok || fail "the script did not end as ok: $(cat "$REC" 2>/dev/null) $(cat "$LG/on-start.log" 2>/dev/null)"
[ "$(jq -c '[.state, .code, (.at >= '"$t0"'), (.seconds < 10)]' "$REC")" = '["ok",0,true,true]' ] || fail "the record of a good run: $(cat "$REC")"
grep -q "hello from the hook, args=0 in $W\$" "$LG/on-start.log" || fail "the output is not in the log, or it did not run without arguments from the project's folder: $(cat "$LG/on-start.log")"
[ "$(cat "$T/uid")" = "$(id -u)" ] && [ ! -e "$T/tty" ] || fail "the script did not run as the loop's user, without a terminal"
kill -0 "$(cat "$T/daemon.pid")" 2>/dev/null || fail "what the script left running detached did not outlive it"
kill "$(cat "$T/daemon.pid")" 2>/dev/null || true
ws; [ "$(jq -c '[.on_start.state, .on_start.code, .on_start.at == '"$(jq .at "$REC")"']' "$LG/status.json")" = '["ok",0,true]' ] || fail "the status file does not pass the run on: $(cat "$LG/status.json")"
ok "an executable script runs once: as the container's user, no arguments, no terminal, output to the log, and what it detached stays"

printf '#!/bin/sh\necho "no keeper here" >&2\nexit 3\n' > "$HOOK"
start; until_state failed || fail "a failing script is not recorded as failed: $(cat "$REC")"
[ "$(jq -r .code "$REC")" = 3 ] && grep -q 'no keeper here' "$LG/on-start.log" && grep -q 'hello from the hook' "$LG/on-start.log" || fail "a failure: $(cat "$REC") $(cat "$LG/on-start.log")"
printf '#!/no/such/interpreter\n' > "$HOOK"
start || fail "on_start failed on a script that cannot be run"; until_state failed || fail "a script that cannot be run: $(cat "$REC")"
printf '#!/bin/sh\nkill -9 $$\n' > "$HOOK"; start; until_state failed || fail "a script killed by something else is told as too slow: $(cat "$REC")"
echo '{"state":"ok","at":5} {"state":"ok"}' > "$REC"; ws; echo 'not json' > "$REC"; ws
[ "$(jq -r '.written' "$LG/status.json")" -ge "$t0" ] || fail "an odd record of the run stops the status file"
ok "a script that fails or cannot be run is recorded as failed, with its exit code, and breaks nothing"

printf '#!/bin/sh\nsleep 60 &\necho $! > "%s/child.pid"\nsleep 60\n' "$T" > "$HOOK"
t0="$(date +%s)"; ( LIMIT=1; start ) || fail "on_start failed with a slow script"
[ "$(( $(date +%s) - t0 ))" -le 1 ] || fail "starting a slow script took $(( $(date +%s) - t0 )) s: the container's start would wait for it"
[ "$(jq -r .state "$REC")" = running ] || fail "a script at work is not told as running: $(cat "$REC")"
ws; [ "$(jq -r .on_start.state "$LG/status.json")" = running ] || fail "the status file does not say that it runs"
until_state timeout || fail "a script past its time was not ended: $(cat "$REC")"
sleep 0.3; ! kill -0 "$(cat "$T/child.pid")" 2>/dev/null || fail "what a slow script had started without detaching was left running"
grep -q 'timeout (exit' "$LG/on-start.log" || fail "the log does not say that it was ended: $(cat "$LG/on-start.log")"
ok "a slow script never holds up the start, and is ended at its time limit with what it started"

rm "$HOOK"; start; [ ! -e "$REC" ] || fail "a script that was removed keeps its record at the next start"
head -c 1200000 /dev/zero | tr '\0' x > "$LG/on-start.log"; printf '#!/bin/sh\necho again\n' > "$HOOK"; chmod +x "$HOOK"
start; until_state ok; [ "$(stat -c %s "$LG/on-start.log")" -lt 300000 ] && grep -q again "$LG/on-start.log" || fail "the log grows without end"
ok "a removed script leaves no record, and the log is kept short"

# --- the lab's side: ./lab status says when it ran, and warns when it went wrong
mkdir -p "$T/lab"; cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$SRC/templates" "$T/lab/"; : > "$T/lab/lab.conf"
mkdir -p "$T/c" "$T/n"
# shellcheck source=/dev/null
. "$SRC/tests/containers.inc"
make_docker "$T/docker"
export CALLS="$T/calls" C="$T/c" N="$T/n" LAB_DOCKER="$T/docker"
lab() { "$T/lab/lab" "$@"; }
P="$T/lab/projects/demo"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
NOW="$(date +%s)"; mkdir -p "$P/logs/chat"
told() { jq -c --argjson w "$NOW" --argjson h "$1" '.written = $w | if $h == null then del(.on_start) else .on_start = $h end' "$LG/status.json" > "$P/logs/chat/status.json"; lab status demo 2>&1; }
plain="$(told null)"; [[ "$plain" != *"start script"* && "$plain" != *"WARNING"* ]] || fail "a project without a script is shown with one: $plain"
out="$(told "{\"state\":\"ok\",\"at\":$((NOW - 300)),\"code\":0,\"seconds\":1}")"
[[ "$out" == *"chat agent "*"start script ran 5m ago"* && "$out" != *"WARNING"* ]] || fail "status does not say when the script last ran: $out"
[ "$(sed 's/ · start script ran 5m ago//' <<<"$out")" = "$plain" ] || fail "a script that ran changes more of the status than its own words: $out"
out="$(told "{\"state\":\"failed\",\"at\":$((NOW - 7500)),\"code\":3,\"seconds\":1}")"
[[ "$out" == *"  WARNING start script: /work/.claude/scripts/on-start of demo failed (exit 3) when its container started 2h05m ago."*"/logs/on-start.log"*"./lab ask demo"* ]] || fail "status does not warn of a failed script: $out"
[ "$(grep -c 'start script' <<<"$out")" = 1 ] || fail "status says it twice: $out"
[[ "$(lab status 2>&1)" == *"WARNING start script: /work/.claude/scripts/on-start of demo failed"* ]] || fail "the status of all projects does not warn"
echo exited > "$C/lab-demo-chat/state"; gone="$(lab status demo 2>&1)"; echo running > "$C/lab-demo-chat/state"
[[ "$gone" != *"start script"* ]] || fail "a stopped chat agent is still shown with its start script: $gone"
out="$(told "{\"state\":\"timeout\",\"at\":$((NOW - 60)),\"code\":124,\"seconds\":120}")"
[[ "$out" == *"WARNING start script: /work/.claude/scripts/on-start of demo took too long and was ended when its container started 1m ago"* ]] || fail "status does not warn of a script that was ended: $out"
out="$(told "{\"state\":\"running\",\"at\":$((NOW - 20))}")"
[[ "$out" == *"start script running"* && "$out" != *"WARNING"* ]] || fail "a script at work: $out"
out="$(told "{\"state\":\"running\",\"at\":$((NOW - 4000))}")"
[[ "$out" == *"WARNING start script: /work/.claude/scripts/on-start of demo did not finish"* ]] || fail "a script that never came back: $out"
for odd in '"failed"' '{"state":"<b>bad</b>","at":1}' '{"state":"failed","at":"<b>x</b>","code":3}' '{"state":"failed"}' '[1]'; do
  out="$(told "$odd")" || fail "status fails on an odd record: $odd"
  [[ "$out" != *"start script"* && "$out" != *"<b>"* ]] || fail "an odd record is shown ($odd): $out"
done
out="$(told '{"state":"failed","at":1000,"code":"<b>x</b>","seconds":-4}')"
[[ "$out" == *"of demo failed when its container started"* && "$out" != *"<b>"* ]] || fail "an odd exit code is shown: $out"
ok "status says when the script last ran, warns on a line of its own when it failed, was ended or never finished, and shows nothing it did not check"

told "{\"state\":\"failed\",\"at\":$((NOW - 300)),\"code\":3,\"seconds\":1}" >/dev/null
page="$(cd "$T/lab" && LAB_ROOT="$T/lab" python3 -c '
import time, labstat, labdash
now = time.time()
print(labdash.attention(labstat.project_info(labstat.project_dir("demo"), now, rich=True), now))'
)" || fail "the dashboard's list of what needs attention failed: $page"
[[ "$page" == *"The start script /work/.claude/scripts/on-start of demo failed (exit 3)"* ]] || fail "the dashboard does not list a failed start script: $page"
ok "the dashboard lists a failed start script under what needs attention"

# --- everyone who has to know is told
fns="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' "$SRC/worker/loop.sh")"; eval "$fns"
told_agent() { ( set +e +o pipefail; HOME="$T/home" PROJECT=demo ROOT="$1" WORK="$T/work/repo" UPSTREAM="$T/none" OUTER="$T/none" FILES="$T/nofiles" KEYDIR="$T/nokeys" SERVICES="$T/nosvc" LAB_TOOLS="" "${@:2}" ); }
for root in /work /work/repo; do   # with a workspace, and a project from before workspaces
  told_agent "$root" lab_notes | grep -qF '`/work/.claude/scripts/on-start`' || fail "the block every session reads does not name the start script (ROOT=$root)"
  sk="$(told_agent "$root" lab_topic container)"
  for want in '`/work/.claude/scripts/on-start`' 'chmod +x' 'once at each start' 'safe to run twice' '/logs/on-start.log' '120 seconds' 'SessionStart'; do
    grep -qF -- "$want" <<<"$sk" || fail "the container skill does not say: $want (ROOT=$root)"
  done
  sed -n 's/^description: //p' <<<"$sk" | grep -q 'start script' || fail "the container skill's description does not bring it up for a start script"
done
for want in '/work/.claude/scripts/on-start' 'WARNING start script'; do
  for f in README.md .claude/skills/lab-chat-agent/SKILL.md; do grep -qF -- "$want" "$SRC/$f" || fail "$f does not mention $want"; done
done
grep -qF 'WARNING start script' "$SRC/CLAUDE.md" || fail "the control room is not told about the warning"
grep -q '`on_start` is optional' "$SRC/README.md" || fail "the status file's format does not list on_start"
ok "the agents, the control room and the README are told"

echo "PASS $passed/8"
