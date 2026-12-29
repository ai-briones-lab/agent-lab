#!/usr/bin/env bash
# Tests the cores and memory a container may use: by default all cores and the machine's
# memory less a reserve, "./lab limits" for one project's own values, applied to running
# containers without a restart, and how many chats may be open at once. Stub docker that keeps containers as files
# (tests/containers.inc), and a made-up /proc/meminfo. Run: tests/limits.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR LAB_ROOT LAB_CPUS LAB_MEMORY LAB_MEMORY_RESERVE

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets" "$T/c" "$T/n"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$SRC/templates" "$T/lab/"
cp "$SRC/lab.conf" "$T/lab/lab.conf"   # the settings as published
echo 'ANTHROPIC_API_KEY=test' > "$T/lab/secrets/worker.env"
# shellcheck source=/dev/null
. "$SRC/tests/containers.inc"
make_docker "$T/docker"
# A machine with 12 cores and 20 GB, of which 16 are free.
printf 'MemTotal:       20971520 kB\nMemFree:         1000000 kB\nMemAvailable:   16777216 kB\n' > "$T/meminfo"
export CALLS="$T/calls" C="$T/c" N="$T/n" LAB_DOCKER="$T/docker" LAB_SERVICE_WAIT=0 LAB_MEMINFO="$T/meminfo" LAB_NCPU=12
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
L="$T/lab"; P="$L/projects/demo"
run_of() { grep "^run .*--name $1 " "$CALLS" | tail -n 1; }

lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
r="$(run_of lab-demo-chat)"
[[ "$r" == *" --memory 15360m --memory-swap 15360m --oom-score-adj 500 "* ]] || fail "the chat container does not get the machine's memory less the reserve, without swap, marked to be ended first: $r"
[[ "$r" != *"--cpus"* ]] || fail "the chat container has a core limit by default: $r"
lab new team --spec "$SRC/templates/SPEC.example.md" --agents 2 >/dev/null 2>&1 || fail "lab new failed"
r="$(run_of lab-team-1)"
[[ "$r" == *" --memory 15360m --memory-swap 15360m --oom-score-adj 500 "* && "$r" != *"--cpus"* ]] || fail "a worker does not get the same: $r"
ok "by default a container may use all cores and the machine's memory less the reserve"

out="$(lab limits 2>&1)" || fail "lab limits failed: $out"
for want in "this machine has 12 cores and 20.0 GB of memory, of which 16.0 GB are free right now" "default for each agent container: all cores and 15.0 GB of memory (the machine's less a reserve of 5g" \
            "LAB_CPUS, LAB_MEMORY, LAB_MEMORY_RESERVE" "lab-demo-chat" "running   all cores, 15.0 GB" "lab-team-2" \
            "the running containers may use 45.0 GB together, 25.0 GB more than the machine has" "the kernel ends a process of an agent first"; do
  [[ "$out" == *"$want"* ]] || fail "lab limits does not say '$want': $out"
done
out="$(lab limits demo 2>&1)" || fail "lab limits demo failed: $out"
[[ "$out" == *"demo: each agent container may use all cores and 15.0 GB of memory (the lab's default)"*"./lab limits demo --cpus N --memory SIZE"* ]] || fail "lab limits demo: $out"
[[ "$out" == *"lab-demo-chat"*"the running containers may use 15.0 GB together, which the machine has"* && "$out" != *"lab-team-1"* ]] || fail "lab limits demo does not show its containers alone: $out"
ok "lab limits tells what the machine has, what is free, and what each container may use"

: > "$CALLS"
out="$(lab limits demo --cpus 8 --memory 12g 2>&1)" || fail "setting limits failed: $out"
grep -qx 'CPUS=8' "$P/project.env" && grep -qx 'MEMORY=12g' "$P/project.env" || fail "the values are not kept with the project: $(cat "$P/project.env")"
grep -qx 'update --cpus 8 --memory 12g --memory-swap 12g lab-demo-chat' "$CALLS" || fail "the running container was not changed: $(cat "$CALLS")"
! grep -q '^update .*lab-team' "$CALLS" || fail "another project's containers were changed"
! grep -q "^\(stop\|rm\|restart\|run\) " "$CALLS" || fail "a container was restarted for it: $(cat "$CALLS")"
[[ "$out" == *"demo: each agent container may now use up to 8 cores and 12 GB of memory"*"lab-demo-chat: up to 8 cores and 12 GB of memory, without a restart"* ]] || fail "setting limits: $out"
out="$(lab status demo 2>&1)"; [[ "$out" == *"limits of its own, per agent container: up to 8 cores, 12 GB of memory"* ]] || fail "status does not show a project's own limits: $out"
out="$(lab limits 2>&1)"; [[ "$out" == *"demo has its own: up to 8 cores and 12 GB of memory"*"running   up to 8 cores, 12.0 GB"* ]] || fail "lab limits does not name the project with its own values: $out"
lab chat-stop demo >/dev/null 2>&1; lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
r="$(run_of lab-demo-chat)"
[[ "$r" == *" --memory 12g --memory-swap 12g --oom-score-adj 500 --cpus 8 "* ]] || fail "a new container does not get the project's own limits: $r"
ok "a project's own cores and memory reach its running containers at once, and its next ones"

for bad in "--cpus 13" "--cpus 0" "--cpus many" "--memory 64g" "--memory 12" "--memory 100m" "--memory 1.5g" "--cpus" "--default --cpus 2" "--apply --default" "--frobnicate"; do
  # shellcheck disable=SC2086
  if out="$(lab limits demo $bad 2>&1)"; then fail "accepted: lab limits demo $bad"; fi
done
[[ "$(lab limits demo --cpus 13 2>&1 || true)" == *"this machine has 12 cores"*"Nothing was changed"* ]] || fail "more cores than there are: not explained"
[[ "$(lab limits demo --memory 64g 2>&1 || true)" == *"this machine has 20.0 GB of memory"*"Nothing was changed"* ]] || fail "more memory than there is: not explained"
if lab limits --cpus 2 >/dev/null 2>&1; then fail "limits without a project were accepted"; fi
if lab limits nosuch >/dev/null 2>&1; then fail "an unknown project was accepted"; fi
grep -qx 'CPUS=8' "$P/project.env" && grep -qx 'MEMORY=12g' "$P/project.env" || fail "a refused value changed the project: $(cat "$P/project.env")"
ok "values the machine cannot give, and malformed ones, change nothing"

lab service demo add sqlserver >/dev/null 2>&1 || fail "lab service add failed"
: > "$CALLS"; touch "$CALLS.noupdate"
out="$(lab limits demo --memory 1g 2>&1)" || fail "a failed update stopped the command: $out"
[[ "$out" == *"lab-demo-chat could not be changed as it is"*"./lab chat-stop demo, then ./lab chat demo"* ]] || fail "a container docker cannot change is not explained: $out"
rm "$CALLS.noupdate"; : > "$CALLS"
out="$(lab limits demo --default 2>&1)" || fail "--default failed: $out"
! grep -q -e '^CPUS=' -e '^MEMORY=' "$P/project.env" || fail "--default left the project's values: $(cat "$P/project.env")"
grep -qx 'update --cpus 12 --memory 15360m --memory-swap 15360m lab-demo-chat' "$CALLS" || fail "--default did not give the running container the default (no core limit is written as every core): $(cat "$CALLS")"
! grep -q '^update .*svc' "$CALLS" || fail "the service's own limits were changed: $(cat "$CALLS")"
[[ "$out" == *"all cores and 15.0 GB of memory (the lab's default)"* ]] || fail "--default: $out"
out="$(lab limits demo 2>&1)"; [[ "$out" == *"lab-demo-svc-sqlserver"*"up to 2 cores, 3.0 GB"* ]] || fail "lab limits does not show the service's container: $out"
ok "--default goes back to the lab's values, a failed change is explained, and a service keeps its own"

# How many chats may be open at once. The number is kept for the container to read; nothing is restarted for it.
: > "$CALLS"
out="$(lab limits demo --chats 10 2>&1)" || fail "--chats failed: $out"
[ "$(cat "$P/control/CHATS")" = 10 ] || fail "the number of chats is not kept with the project"
! grep -q "^\(stop\|rm\|restart\|run\|update\|kill\|exec\) " "$CALLS" || fail "--chats alone touched a container: $(cat "$CALLS")"
[[ "$out" == *"up to 10 chats open at once"*"Nothing was restarted"*"--chats 10 --now"*"closes the open chats"* ]] || fail "--chats does not tell when it holds: $out"
[[ "$(lab limits demo 2>&1)" == *"demo: up to 10 chats open at once from the Claude app (its own setting)"* && "$(lab limits team 2>&1)" == *"team: up to 4 chats"*"(the lab's default)"* ]] || fail "lab limits <name> does not show the chats"
[[ "$(lab limits 2>&1)" == *"demo has its own: up to 10 chats"* ]] || fail "lab limits does not name the project with its own number of chats"
[[ "$(lab status demo 2>&1)" == *"limits of its own, per agent container: 10 chats at once"* ]] || fail "status does not show the chats"
for bad in "0" "33" "100" "-1" "many" "2.5" "04" "5 --cpus 2" "5 --default"; do
  # shellcheck disable=SC2086
  if lab limits demo --chats $bad >/dev/null 2>&1; then fail "accepted: --chats $bad"; fi
done
if lab limits --chats 5 >/dev/null 2>&1; then fail "--chats without a project was accepted"; fi
if lab limits demo --now >/dev/null 2>&1; then fail "--now without a number was accepted"; fi
[ "$(cat "$P/control/CHATS")" = 10 ] && ! grep -q '^CPUS=' "$P/project.env" || fail "a refused number of chats changed the project"
ok "a project may have more chats open at once than the four of the others"

# --now: only the connection to the Claude app starts again. The stub runs what "docker exec" is
# given in a made-up container: a loop from before (its own number, 4) or today's, a claude
# that is a stand-in, and pgrep and pkill that see that one alone.
X="$T/box"; mkdir -p "$X/bin" "$X/lib/node_modules/@anthropic-ai/claude-code/bin" "$X/logs"
cat > "$X/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe" <<BOX
#!/bin/bash
[ "\${1:-}" = remote-control ] || { echo stand-in; exit 0; }
echo "\$*" >> "$X/started"; echo "\$\$ claude \$* " > "$X/now"
[ -e "$X/job" ] || { setsid sleep 300 > /dev/null 2>&1 & echo \$! > "$X/job"; }
exec python3 -c 'import os, signal, sys, time
def end(*_): os.path.exists("$X/now") and os.remove("$X/now"); sys.exit(0)
signal.signal(signal.SIGINT, end); signal.signal(signal.SIGTERM, end)   # a shell could not trap INT here: the loop starts this with "&"
while True: time.sleep(0.1)'
BOX
chmod 755 "$X/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe"
cat > "$X/bin/pgrep" <<BOX
#!/bin/bash
grep -E -- "\$(echo "\$2" | sed 's/^^/^[0-9]+ /')" "$X/now" 2>/dev/null | cut -d' ' -f1 | grep .
BOX
printf '#!/bin/bash\nkill -INT "$(cut -d" " -f1 "%s/now")"\n' "$X" > "$X/bin/pkill"
chmod 755 "$X/bin/pgrep" "$X/bin/pkill"
mv "$T/docker" "$T/docker.files"
cat > "$T/docker" <<BOX
#!/bin/bash
[ "\$1" = exec ] && [ -e "$X/on" ] || exec "$T/docker.files" "\$@"
echo "\$*" >> "\$CALLS"; shift
while [[ "\$1" == -* ]]; do [ "\$1" != -u ] || shift; shift; done; shift
a=(); for x in "\$@"; do x="\${x//\/usr\/local\/bin/$X/bin}"; a+=("\$x"); done
if [ "\${a[0]}" = sh ]; then sed "s#/control/CHATS#$P/control/CHATS#" | PATH="$X/bin:\$PATH" "\${a[@]}"; else PATH="$X/bin:\$PATH" "\${a[@]}"; fi
BOX
chmod 755 "$T/docker"; touch "$X/on"
part="$(sed -n '/^    claude remote-control --name/,/^    nap 30/p' "$SRC/worker/loop.sh")"
[[ "$part" == *'--capacity "$(chats)"'* ]] || fail "the loop does not use the number"
box() { # box <old|new>: a container whose loop is from before, or today's
  local cap; rm -f "$X/started" "$X/now" "$X/job"; ln -sfn ../lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe "$X/bin/claude"
  { echo 'nap() { sleep 0.5; }; state() { :; }; stopping=0; PROJECT=demo'; echo "LOGS='$X/logs'; CONTROL='$P/control'"
    if [ "$1" = new ]; then grep '^chats() ' "$SRC/worker/loop.sh"; echo "while :; do"; echo "$part"; else echo "while :; do"; echo "${part/'"$(chats)"'/4}"; fi; echo done; } > "$X/bin/lab-loop"
  PATH="$X/bin:$PATH" bash "$X/bin/lab-loop" & LOOP=$!
  for _ in $(seq 50); do [ ! -e "$X/now" ] || break; sleep 0.1; done; [ -e "$X/now" ] || fail "the stand-in for a container did not start"
}
unbox() { kill "$LOOP" 2>/dev/null || true; kill "$(cut -d' ' -f1 "$X/now")" "$(cat "$X/job")" 2>/dev/null || true; wait "$LOOP" 2>/dev/null || true; }
trap 'unbox; rm -rf "$T"' EXIT
for age in old new; do
  echo 4 > "$P/control/CHATS"; box "$age"; : > "$CALLS"
  out="$(LAB_CHATS_WAIT=5 lab limits demo --chats 10 --now 2>&1)" || fail "--now failed with an $age loop: $out"
  [[ "$out" == *"open chats are closing"*"connected again, with up to 10 chats"* ]] || fail "--now with an $age loop: $out"
  [ "$(grep -o -- '--capacity [0-9]*' "$X/started" | tr '\n' ' ')" = "--capacity 4 --capacity 10 " ] || fail "$age loop: the connection did not take the number: $(cat "$X/started")"
  grep -q -- '^remote-control --name demo --remote-control-session-name-prefix demo --spawn same-dir --capacity 10 --permission-mode bypassPermissions$' "$X/started" || fail "$age loop: the call changed otherwise: $(cat "$X/started")"
  kill -0 "$LOOP" && kill -0 "$(cat "$X/job")" || fail "$age loop: the loop or a detached job ended with the connection"
  ! grep -q "^\(stop\|rm\|restart\|run\|update\|kill\) " "$CALLS" || fail "$age loop: the container was touched: $(cat "$CALLS")"
  [ "$(grep -c -- '-u root' "$CALLS" || true)" = "$([ "$age" = old ] && echo 1 || echo 0)" ] || fail "$age loop: the claude command was replaced where it need not, or not where it must"
  unbox
done
rm -f "$X/now"
if out="$(lab limits demo --chats 7 --now 2>&1)"; then fail "--now without a connection succeeded"; fi
[[ "$out" == *"no connection to the Claude app"* ]] || fail "--now without a connection: $out"
rm "$X/on"; touch "$P/control/PAUSE"
if out="$(lab limits demo --chats 6 --now 2>&1)"; then fail "--now with a paused project succeeded"; fi
[[ "$out" == *"is paused"* && "$(cat "$P/control/CHATS")" = 7 ]] || fail "--now with a paused project: $out"
rm "$P/control/PAUSE" "$P/control/CHATS"
trap 'rm -rf "$T"' EXIT
eval "$(grep '^chats() ' "$SRC/worker/loop.sh")"; CONTROL="$T/ctl"; mkdir "$CONTROL"
[ "$(chats)" = 4 ] || fail "without a number the loop does not take four"
echo '4 --x' > "$CONTROL/CHATS"; [ "$(chats)" = 4 ] || fail "the loop takes an odd number"
ok "--now starts only the connection again, with an old container's loop too; the loop and detached jobs go on"

# The machine's memory changes (a VM that is lent more or less): new containers follow, and
# --apply brings the existing ones along.
printf 'MemTotal:       31457280 kB\nMemAvailable:   20971520 kB\n' > "$T/meminfo"; : > "$CALLS"
out="$(lab limits --apply 2>&1)" || fail "--apply failed: $out"
for c in lab-demo-chat lab-team-1 lab-team-2; do
  grep -qx "update --cpus 12 --memory 25600m --memory-swap 25600m $c" "$CALLS" || fail "--apply did not bring $c to the memory the machine has now: $(cat "$CALLS")"
done
: > "$CALLS"; lab limits team --apply >/dev/null 2>&1; [ "$(grep -c '^update ' "$CALLS")" = 2 ] || fail "--apply with a name is not that project alone"
printf 'MemTotal:        6291456 kB\n' > "$T/meminfo"
lab chat small >/dev/null 2>&1; [[ "$(run_of lab-small-chat)" == *" --memory 3072m --memory-swap 3072m "* ]] || fail "on a machine smaller than the reserve allows, a container does not get half of it: $(run_of lab-small-chat)"
LAB_MEMINFO="$T/nosuch" lab chat blind >/dev/null 2>&1; [[ "$(run_of lab-blind-chat)" == *" --memory 4g --memory-swap 4g "* ]] || fail "a machine that does not tell its memory: $(run_of lab-blind-chat)"
ok "the default follows the machine's memory, and --apply brings existing containers along"

printf 'LAB_CPUS=2\nLAB_MEMORY=4g\n' > "$L/lab.conf.local"
lab chat fixed >/dev/null 2>&1; [[ "$(run_of lab-fixed-chat)" == *" --memory 4g --memory-swap 4g --oom-score-adj 500 --cpus 2 "* ]] || fail "fixed values in lab.conf.local are not used: $(run_of lab-fixed-chat)"
lab limits fixed --cpus all >/dev/null 2>&1 || fail "--cpus all failed"
: > "$CALLS"; lab chat-stop fixed >/dev/null 2>&1; lab chat fixed >/dev/null 2>&1
[[ "$(run_of lab-fixed-chat)" == *" --memory 4g "* && "$(run_of lab-fixed-chat)" != *"--cpus"* ]] || fail "--cpus all does not lift the lab's core limit for one project: $(run_of lab-fixed-chat)"
out="$(lab limits fixed 2>&1)"; [[ "$out" == *"all cores and 4 GB of memory (its own setting)"* ]] || fail "lab limits with --cpus all: $out"
rm "$L/lab.conf.local"
ok "fixed values for the whole lab still work, and one project can be lifted above them"

# A container at its memory limit: the agent's status file counts the processes the kernel
# ended, and status and the dashboard show it.
fns="$(sed -n '/^  write_status() {$/,/^  }$/p' "$SRC/worker/loop.sh")"; eval "$fns"
mkdir -p "$T/cg" "$T/home" "$T/work/repo" "$T/logs"; git -C "$T/work/repo" init -q
printf 'low 0\nhigh 0\nmax 7\noom 2\noom_kill 2\n' > "$T/cg/memory.events"
( set +e +o pipefail; HOME="$T/home" LOGS="$T/logs" WORK="$T/work/repo" ROOT="$T/work" PROJECT=demo CGROUP="$T/cg" write_status ) || fail "write_status failed"
[ "$(jq -c '.oom_kills' "$T/logs/status.json")" = 2 ] || fail "the status file does not count the processes killed for memory: $(cat "$T/logs/status.json")"
( set +e +o pipefail; HOME="$T/home" LOGS="$T/logs" WORK="$T/work/repo" ROOT="$T/work" PROJECT=demo CGROUP="$T/none" write_status )
[ "$(jq -c '.oom_kills' "$T/logs/status.json")" = null ] || fail "a container that cannot tell is not told as such"
printf 'MemTotal:       20971520 kB\n' > "$T/meminfo"
jq -c '.oom_kills = 2' "$T/logs/status.json" > "$P/logs/chat/status.json"
out="$(lab status demo 2>&1)"; [[ "$out" == *"WARNING memory: 2 processes of the chat agent were killed for lack of memory since its container started"* ]] || fail "status does not show processes killed for memory: $out"
out="$(cd "$L" && LAB_ROOT="$L" python3 -c 'import time, labstat, labdash
print(labdash.attention(labstat.project_info(labstat.project_dir("demo")), time.time()))')"
[[ "$out" == *"The chat agent's container reached its memory limit: 2 processes killed since it started (./lab limits demo)."* ]] || fail "the dashboard does not warn of processes killed for memory: $out"
ok "status and the dashboard show when a container reached its memory limit"

echo "PASS $passed/10"
