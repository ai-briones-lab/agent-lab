#!/usr/bin/env bash
# Tests swap: the script that makes a swap file as root (swapfile.sh, here with stub id,
# dd, mkswap, swapon, df and stat, and a made-up /proc/swaps and /etc/fstab), "./lab swap"
# and "./lab doctor" telling what the machine has, "./lab limits --swap" for one project,
# containers getting swap on top of their memory, and the warning in "./lab status" when
# processes were killed for memory. Stub docker (tests/containers.inc). Run: tests/swap.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export CLAUDE_CONFIG_DIR="$T/no-claude"   # this machine's own login, and its end date, are not under test
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR LAB_ROOT LAB_CPUS LAB_MEMORY LAB_MEMORY_RESERVE LAB_SWAP

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets" "$T/c" "$T/n" "$T/bin" "$T/disk"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$SRC/templates" "$SRC/swapfile.sh" "$T/lab/"
cp "$SRC/lab.conf" "$T/lab/lab.conf"
echo 'ANTHROPIC_API_KEY=test' > "$T/lab/secrets/worker.env"
# shellcheck source=/dev/null
. "$SRC/tests/containers.inc"
make_docker "$T/docker"
# A machine with 12 cores, 20 GB and no swap.
nomem() { printf 'MemTotal:       20447232 kB\nMemAvailable:   16777216 kB\nSwapTotal:      %s kB\nSwapFree:       %s kB\n' "$1" "$2" > "$T/meminfo"; }
nomem 0 0
printf 'Filename\t\t\t\tType\t\tSize\t\tUsed\t\tPriority\n' > "$T/swaps"
printf 'UUID=abc / ext4 errors=remount-ro 0 1' > "$T/fstab"   # no end of line, as some are
export CALLS="$T/calls" C="$T/c" N="$T/n" LAB_DOCKER="$T/docker" LAB_SERVICE_WAIT=0 LAB_MEMINFO="$T/meminfo" LAB_NCPU=12
export LAB_SWAPS="$T/swaps" LAB_FSTAB="$T/fstab"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
L="$T/lab"; P="$L/projects/demo"
run_of() { grep "^run .*--name $1 " "$CALLS" | tail -n 1; }

# --- a machine without swap: nothing changes for containers, and the lab says what to run
lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
[[ "$(run_of lab-demo-chat)" == *" --memory 14848m --memory-swap 14848m --oom-score-adj 500 "* ]] || fail "without swap on the machine a container gets some: $(run_of lab-demo-chat)"
out="$(lab swap 2>&1)" || fail "lab swap failed: $out"
for want in "this machine has no swap (19.5 GB of memory)" "the kernel kills a process and its work is lost" "run once as root" "  sudo $L/swapfile.sh 10g" "./lab limits --apply"; do
  [[ "$out" == *"$want"* ]] || fail "lab swap on a machine without swap does not say '$want': $out"
done
out="$(lab limits 2>&1)"; [[ "$out" == *"swap: none"*"./lab swap"* ]] || fail "lab limits does not say that the machine has no swap: $out"
out="$(lab doctor 2>&1 || true)"; [[ "$out" == *"note  this machine has no swap"*"./lab swap"* ]] || fail "doctor does not say that the machine has no swap: $out"
if out="$(lab limits demo --swap 4g 2>&1)"; then fail "swap was given on a machine that has none: $out"; fi
[[ "$out" == *"this machine has no swap"*"./lab swap"*"Nothing was changed"* ]] && ! grep -q '^SWAP=' "$P/project.env" || fail "--swap without swap on the machine: $out"
if lab swap 10g >/dev/null 2>&1; then fail "lab swap took an argument: it only looks"; fi
ok "without swap nothing changes for containers, and swap, limits and doctor say what to run as root"

# --- swapfile.sh, as root would run it. The stubs: who runs it, the disk, and the three
# commands that need root; dd writes a small file instead of gigabytes.
cat > "$T/bin/id" <<'STUB'
#!/usr/bin/env bash
[ "$*" = "-u" ] && cat "$T/uid" || exec /usr/bin/id "$@"
STUB
cat > "$T/bin/dd" <<'STUB'
#!/usr/bin/env bash
echo "dd $*" >> "$T/root.calls"
for a in "$@"; do case "$a" in of=*) echo zeros > "${a#of=}" ;; esac; done
STUB
cat > "$T/bin/mkswap" <<'STUB'
#!/usr/bin/env bash
echo "mkswap $* mode=$(stat -c %a "$1")" >> "$T/root.calls"
STUB
cat > "$T/bin/swapon" <<'STUB'
#!/usr/bin/env bash
echo "swapon $*" >> "$T/root.calls"
[ ! -e "$T/noswapon" ] || { echo "swapon: $1: swapon failed: Invalid argument" >&2; exit 255; }
printf '%s\tfile\t\t%s\t0\t\t-2\n' "$1" "$(cat "$T/kb")" >> "$T/swaps"
STUB
cat > "$T/bin/df" <<'STUB'
#!/usr/bin/env bash
printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\n/dev/vda1 100000 1 %s 1%% /\n' "$(cat "$T/free")"
STUB
cat > "$T/bin/stat" <<'STUB'
#!/usr/bin/env bash
[ "$1" = "-f" ] && cat "$T/fs" || exec /usr/bin/stat "$@"
STUB
cat > "$T/bin/chown" <<'STUB'
#!/usr/bin/env bash
echo "chown $*" >> "$T/root.calls"
STUB
chmod +x "$T/bin"/*
export T
echo 1000 > "$T/uid"; echo 40000 > "$T/free"; echo "ext2/ext3" > "$T/fs"; echo 10485756 > "$T/kb"; : > "$T/root.calls"
sw() { PATH="$T/bin:$PATH" "$L/swapfile.sh" "$@"; }
F="$T/disk/swapfile"

if out="$(sw 10g "$F" 2>&1)"; then fail "swapfile.sh ran without root"; fi
[[ "$out" == *"this needs root: sudo "*"swapfile.sh 10g"* ]] || fail "without root: $out"
echo 0 > "$T/uid"
for bad in "" "10" "ten" "1.5g" "0g" "10g relative/path" "10g $F extra" "32m"; do
  # shellcheck disable=SC2086
  if sw $bad >/dev/null 2>&1; then fail "swapfile.sh accepted: '$bad'"; fi
done
echo 11000 > "$T/free"
if out="$(sw 10g "$F" 2>&1)"; then fail "a swap file was made on a disk without room for it"; fi
[[ "$out" == *"has 11000 MB free: not enough for 10240 MB of swap and 2048 MB left over"* ]] || fail "a full disk is not explained: $out"
echo 40000 > "$T/free"; echo btrfs > "$T/fs"
if out="$(sw 10g "$F" 2>&1)"; then fail "a swap file was made on btrfs"; fi
[[ "$out" == *"is on btrfs"* ]] || fail "btrfs is not explained: $out"
echo "ext2/ext3" > "$T/fs"
echo precious > "$F"
if out="$(sw 10g "$F" 2>&1)"; then fail "an existing file was overwritten"; fi
[[ "$out" == *"exists and is not in use as swap"* && "$(cat "$F")" = precious ]] || fail "an existing file: $out"
rm "$F"
[ ! -s "$T/root.calls" ] && [ "$(cat "$T/fstab")" = "UUID=abc / ext4 errors=remount-ro 0 1" ] || fail "a refused run changed something: $(cat "$T/root.calls" "$T/fstab")"
ok "swapfile.sh refuses without root, a bad size, a disk without room, btrfs and a file that exists, and changes nothing"

touch "$T/noswapon"
if out="$(sw 10g "$F" 2>&1)"; then fail "a failed swapon went unnoticed"; fi
[[ "$out" == *"swapon $F failed"* ]] && ! grep -q swapfile "$T/fstab" || fail "a failed swapon: $out / $(cat "$T/fstab")"
rm "$T/noswapon" "$F"; : > "$T/root.calls"
out="$(sw 10g "$F" 2>&1)" || fail "swapfile.sh failed: $out"
[ "$(sed -n 1p "$T/root.calls")" = "dd if=/dev/zero of=$F.new bs=1M count=10240 status=none" ] || fail "the file is not written in full: $(cat "$T/root.calls")"
grep -qx "chown 0:0 $F.new" "$T/root.calls" && grep -qx "mkswap $F.new mode=600" "$T/root.calls" || fail "the file is not root's and private before it is made swap: $(cat "$T/root.calls")"
[ "$(tail -n 1 "$T/root.calls")" = "swapon $F" ] && [ -e "$F" ] && [ ! -e "$F.new" ] || fail "the file is not turned on under its name: $(cat "$T/root.calls")"
[ "$(cat "$T/fstab")" = "UUID=abc / ext4 errors=remount-ro 0 1
$F none swap sw 0 0" ] || fail "fstab: $(cat "$T/fstab")"
[[ "$out" == *"swap is on: 10g in $F, now and at every boot"*"./lab limits --apply"* ]] || fail "swapfile.sh does not say what it did and what comes next: $out"
: > "$T/root.calls"
out="$(sw 10g "$F" 2>&1)" || fail "a second run failed: $out"
[[ "$out" == *"already on"*"nothing to do"* ]] && [ ! -s "$T/root.calls" ] && [ "$(grep -c swapfile "$T/fstab")" = 1 ] || fail "a second run did something: $out"
sed -i '$d' "$T/fstab"
out="$(sw 10g "$F" 2>&1)" || fail "a run on a file that is on but not in fstab failed: $out"
[ "$(grep -c "^$F none swap" "$T/fstab")" = 1 ] && [ ! -s "$T/root.calls" ] || fail "a swap file that is on is not put into fstab: $out"
if out="$(sw 4g "$F" 2>&1)"; then fail "another size for a file that is on was accepted"; fi
[[ "$out" == *"already on, with 10239 MB instead of 4g"*"swapoff $F"* ]] || fail "another size: $out"
ok "swapfile.sh writes the file, makes it private, turns it on and adds it to fstab, once"

# --- the machine has swap now
nomem 10485756 10000000
out="$(lab swap 2>&1)" || fail "lab swap failed: $out"
for want in "this machine has 10.0 GB of swap ($F), of which 9.5 GB are free right now" "by default each agent container may use 10.0 GB of it on top of its memory" \
            "LAB_SWAP" "./lab limits <name> --swap SIZE|none" "A service (a database) never swaps" "./lab limits --apply"; do
  [[ "$out" == *"$want"* ]] || fail "lab swap does not say '$want': $out"
done
[[ "$out" != *"fstab"* && "$out" != *"No swap limit support"* ]] || fail "lab swap warns where all is well: $out"
cp "$T/fstab" "$T/fstab.ok"; sed -i '$d' "$T/fstab"; touch "$CALLS.noswaplimit"
out="$(lab swap 2>&1)"
[[ "$out" == *"nothing in /etc/fstab turns it on at boot"* ]] || fail "swap that is gone at the next boot is not pointed out: $out"
[[ "$out" == *"No swap limit support"*"swapaccount=1"* ]] || fail "a kernel that does not count swap per container is not pointed out: $out"
cp "$T/fstab.ok" "$T/fstab"; rm "$CALLS.noswaplimit"
out="$(lab doctor 2>&1 || true)"; [[ "$out" == *"ok    swap (10.0 GB)"* ]] || fail "doctor does not show the swap: $out"
out="$(lab limits 2>&1)"; [[ "$out" == *"swap: 10.0 GB, of which 9.5 GB are free right now"*"default for each agent container: all cores and 14.5 GB of memory, plus 10.0 GB of swap"* ]] || fail "lab limits does not show the swap: $out"
[[ "$out" == *"lab-demo-chat"*"all cores, 14.5 GB"* && "$out" != *"lab-demo-chat"*"of swap"* ]] || fail "lab limits shows swap for a container that has none yet: $out"
ok "swap, doctor and limits show the machine's swap, and say when it would not last or cannot be limited"

: > "$CALLS"
out="$(lab limits --apply 2>&1)" || fail "--apply failed: $out"
grep -qx 'update --cpus 12 --memory 14848m --memory-swap 25087m lab-demo-chat' "$CALLS" || fail "--apply does not give an existing container the machine's swap: $(cat "$CALLS")"
[[ "$out" == *"lab-demo-chat: all cores and 14.5 GB of memory, plus 10.0 GB of swap, without a restart"* ]] || fail "--apply: $out"
out="$(lab limits demo 2>&1)"; [[ "$out" == *"lab-demo-chat"*"14.5 GB + 10.0 GB of swap"* ]] || fail "lab limits does not show a container's swap: $out"
lab new team --spec "$SRC/templates/SPEC.example.md" --agents 1 >/dev/null 2>&1 || fail "lab new failed"
[[ "$(run_of lab-team-1)" == *" --memory 14848m --memory-swap 25087m --oom-score-adj 500 "* ]] || fail "a new container does not get the machine's swap: $(run_of lab-team-1)"
lab service demo add sqlserver >/dev/null 2>&1 || fail "lab service add failed"
[[ "$(run_of lab-demo-svc-sqlserver)" == *" --memory 3g --memory-swap 3g "* ]] || fail "a service got swap: $(run_of lab-demo-svc-sqlserver)"
ok "with swap on the machine, agent containers may use it past their memory, existing ones after --apply; a service never"

: > "$CALLS"
out="$(lab limits demo --memory 12g --swap 4g 2>&1)" || fail "--swap failed: $out"
grep -qx 'SWAP=4g' "$P/project.env" || fail "the swap is not kept with the project: $(cat "$P/project.env")"
grep -qx 'update --cpus 12 --memory 12g --memory-swap 16384m lab-demo-chat' "$CALLS" || fail "the running container did not get the project's swap: $(cat "$CALLS")"
! grep -q '^update .*\(team\|svc\)' "$CALLS" || fail "another container was changed: $(cat "$CALLS")"
[[ "$out" == *"demo: each agent container may now use all cores and 12 GB of memory, plus 4 GB of swap"* ]] || fail "--swap: $out"
out="$(lab status demo 2>&1)"; [[ "$out" == *"limits of its own, per agent container: 12 GB of memory, 4 GB of swap"* ]] || fail "status does not show a project's own swap: $out"
: > "$CALLS"; lab limits demo --swap none >/dev/null 2>&1 || fail "--swap none failed"
grep -qx 'update --cpus 12 --memory 12g --memory-swap 12g lab-demo-chat' "$CALLS" || fail "--swap none leaves the container its swap: $(cat "$CALLS")"
out="$(lab limits 2>&1)"; [[ "$out" == *"demo has its own: all cores and 12 GB of memory"* && "$out" != *"demo has its own"*"12 GB of memory, plus"* ]] || fail "lab limits with --swap none: $out"
out="$(lab status demo 2>&1)"; [[ "$out" == *"12 GB of memory, no swap"* ]] || fail "status does not show a project without swap: $out"
for bad in "--swap 11g" "--swap lots" "--swap 0g" "--swap" "--default --swap 2g"; do
  # shellcheck disable=SC2086
  if lab limits demo $bad >/dev/null 2>&1; then fail "accepted: lab limits demo $bad"; fi
done
[[ "$(lab limits demo --swap 11g 2>&1 || true)" == *"this machine has 10.0 GB of swap"*"Nothing was changed"* ]] || fail "more swap than there is: not explained"
grep -qx 'SWAP=none' "$P/project.env" || fail "a refused value changed the project"
printf 'LAB_SWAP=none\n' > "$L/lab.conf.local"
lab chat plain >/dev/null 2>&1; [[ "$(run_of lab-plain-chat)" == *" --memory 14848m --memory-swap 14848m "* ]] || fail "LAB_SWAP=none still gives swap: $(run_of lab-plain-chat)"
lab limits plain --swap auto >/dev/null 2>&1 || fail "--swap auto failed"
[ "$(cat "$C/lab-plain-chat/memswap")" = 25087m ] || fail "--swap auto does not lift one project above LAB_SWAP=none: $(cat "$C/lab-plain-chat/memswap")"
[[ "$(lab swap 2>&1)" == *"by default agent containers use none of it (LAB_SWAP=none"* ]] || fail "lab swap with LAB_SWAP=none: $(lab swap 2>&1)"
printf 'LAB_SWAP=2g\n' > "$L/lab.conf.local"
: > "$CALLS"; lab limits demo --default >/dev/null 2>&1 || fail "--default failed"
! grep -q '^SWAP=' "$P/project.env" && grep -qx 'update --cpus 12 --memory 14848m --memory-swap 16896m lab-demo-chat' "$CALLS" || fail "--default does not go back to the lab's swap: $(cat "$CALLS")"
rm "$L/lab.conf.local"
ok "a project has its own swap (a size, none, auto), the lab a default, and values the machine cannot give change nothing"

# --- processes killed for memory: the agent's files count them, status warns
fns="$(sed -n '/^  write_status() {$/,/^  }$/p' "$SRC/worker/loop.sh")"; eval "$fns"
fns="$(sed -n '/^state() {/,/^}$/p' "$SRC/worker/loop.sh")"; eval "$fns"
mkdir -p "$T/cg" "$T/home" "$T/work/repo" "$T/logs"; git -C "$T/work/repo" init -q
ws() { ( set +e +o pipefail; HOME="$T/home" LOGS="$T/logs" WORK="$T/work/repo" ROOT="$T/work" PROJECT=demo CGROUP="$T/cg" write_status ) || fail "write_status failed"; }
printf 'low 0\nhigh 0\nmax 7\noom 0\noom_kill 0\n' > "$T/cg/memory.events"; ws
[ "$(jq -c '[.oom_kills, .oom_at]' "$T/logs/status.json")" = "[0,null]" ] || fail "a container without kills: $(cat "$T/logs/status.json")"
printf 'oom 2\noom_kill 2\n' > "$T/cg/memory.events"; before="$(date +%s)"; ws
at="$(jq -r '.oom_at' "$T/logs/status.json")"
[ "$(jq -r '.oom_kills' "$T/logs/status.json")" = 2 ] && [ "$at" -ge "$before" ] || fail "the status file does not say when processes were killed: $(cat "$T/logs/status.json")"
jq -c '.oom_at = 1000' "$T/logs/status.json" > "$T/logs/s" && mv "$T/logs/s" "$T/logs/status.json"; ws
[ "$(jq -r '.oom_at' "$T/logs/status.json")" = 1000 ] || fail "the time of the last kill moves though nothing was killed since"
printf 'oom_kill 3\n' > "$T/cg/memory.events"; ws
[ "$(jq -r '.oom_at' "$T/logs/status.json")" -ge "$before" ] || fail "a further kill does not move the time"
( LOGS="$T/logs" AGENT_ID=1 ROLE=builder CGROUP="$T/cg" state running "x" ) || fail "state failed"
[ "$(jq -c '[.state, .oom_kills]' "$T/logs/state.json")" = '["running",3]' ] || fail "a worker's state does not count the kills: $(cat "$T/logs/state.json")"
( LOGS="$T/logs" AGENT_ID=1 ROLE=builder CGROUP="$T/none" state running "x" )
[ "$(jq -c '.oom_kills' "$T/logs/state.json")" = null ] || fail "a worker that cannot tell: $(cat "$T/logs/state.json")"
ok "the agents' files count the processes killed for memory, and when the last one was"

out="$(lab status 2>&1)"; [[ "$out" != *"WARNING"* ]] || fail "status warns though nothing was killed: $out"
jq -c --argjson t "$(( $(date +%s) - 7500 ))" '.oom_kills = 3 | .oom_at = $t | .written = now' "$T/logs/status.json" > "$P/logs/chat/status.json"
out="$(lab status demo 2>&1)"
[[ "$out" == *"  WARNING memory: 3 processes of the chat agent were killed for lack of memory since its container started, the last one 2h05m ago. What they were doing is lost. ./lab limits demo shows its memory and swap, ./lab swap the machine's"* ]] || fail "status does not warn of processes killed in the chat container: $out"
[[ "$(grep -c 'killed' <<<"$out")" = 1 ]] || fail "status says it twice: $out"
[[ "$(lab status 2>&1)" == *"WARNING memory: 3 processes of the chat agent"* ]] || fail "the status of all projects does not warn"
jq -c '.oom_kills = 1 | .oom_at = null' "$P/logs/chat/status.json" > "$T/s" && cp "$T/s" "$P/logs/chat/status.json"
[[ "$(lab status demo 2>&1)" == *"WARNING memory: 1 process of the chat agent was killed for lack of memory since its container started. What"* ]] || fail "one kill, time unknown: $(lab status demo 2>&1)"
echo '{"state":"running","detail":"","since":1,"agent":1,"role":"builder","oom_kills":4}' > "$L/projects/team/logs/agent-1/state.json"
out="$(lab status team 2>&1)"; [[ "$out" == *"WARNING memory: 4 processes of agent 1 were killed for lack of memory"*"./lab limits team"* ]] || fail "status does not warn of processes killed in a worker: $out"
echo '{"state":"running","oom_kills":"<b>many</b>"}' > "$L/projects/team/logs/agent-1/state.json"
out="$(lab status team 2>&1)" || fail "status fails on an odd count"; [[ "$out" != *"WARNING"* && "$out" != *"many"* ]] || fail "an odd count is shown: $out"
echo exited > "$C/lab-demo-svc-sqlserver/state"; echo true > "$C/lab-demo-svc-sqlserver/oom"
out="$(lab status demo 2>&1)"; [[ "$out" == *"WARNING memory: the service sqlserver was killed for using more than its memory (3 GB)"* ]] || fail "status does not warn of a service killed for memory: $out"
ok "status warns, on a line of its own, when processes of a chat agent, a worker or a service were killed for memory"

# --- everyone who has to know is told
for f in README.md .claude/skills/lab-provision/SKILL.md; do
  for want in './lab swap' 'swapfile.sh' '--swap' 'WARNING memory'; do grep -qF -- "$want" "$SRC/$f" || fail "$f does not mention $want"; done
done
grep -qF 'WARNING' "$SRC/CLAUDE.md" && grep -q '`swap`' "$SRC/CLAUDE.md" || fail "the control room is not told about the warning or the command"
grep -q '^LAB_SWAP=auto' "$SRC/lab.conf" || fail "lab.conf does not show LAB_SWAP"
lab help 2>&1 | grep -q 'lab swap' || fail "the usage does not list lab swap"
grep -q 'memory.swap.max' "$SRC/worker/loop.sh" && ! grep -q 'It has no swap' "$SRC/worker/loop.sh" || fail "agents are still told that their container has no swap"
ok "the README, the control room and the agents are told"

echo "PASS $passed/9"
