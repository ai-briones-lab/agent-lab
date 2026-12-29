#!/usr/bin/env bash
# Tests "lab swarm": a project's agent asks for a team, the lab checks the human's limits,
# runs it on a copy, ends it, and hands back a report and a branch. Stub docker and systemctl,
# real git; the agents' part is played by hand. Run: tests/swarm.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/labswarm.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
(umask 077; printf 'ANTHROPIC_API_KEY=test-key\nCLAUDE_CODE_OAUTH_TOKEN=test-token\n' > "$T/lab/secrets/worker.env"; echo plan > "$T/lab/secrets/worker.mode")
export CALLS="$T/calls" C="$T/containers" N="$T/networks"; mkdir -p "$C" "$N"; : > "$CALLS"
. "$SRC/tests/containers.inc"
make_docker "$T/docker.real"
# "docker exec" runs in the project's folder on this machine, with /work and the home in place.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = run ] && [ -e "$CALLS.norun" ]; then echo "$*" >> "$CALLS"; echo "no space left" >&2; exit 125; fi
[ "$1" = exec ] || exec "$REAL" "$@"
echo "$*" >> "$CALLS"; shift
while [ $# -gt 0 ]; do case "$1" in -i) shift ;; -e) shift 2 ;; *) break ;; esac; done
c="$1"; shift; name="${c#lab-}"; name="${name%-chat}"
args=(); for a in "$@"; do args+=("${a/#\/work/$LABP/$name/work}"); done
HOME="$LABP/$name/chat-home" exec "${args[@]}"
STUB
printf '#!/usr/bin/env bash\necho "$*" >> "$CALLS.systemctl"\n' > "$T/systemctl"
chmod +x "$T/docker" "$T/systemctl"
export REAL="$T/docker.real" LABP="$T/lab/projects" LAB_DOCKER="$T/docker" LAB_SYSTEMCTL="$T/systemctl" LAB_MEMINFO="$T/meminfo" XDG_CONFIG_HOME="$T/config"
mem() { printf 'MemTotal: 24000000 kB\nMemAvailable: %s kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n' "$1" > "$T/meminfo"; }
mem 22000000
lab() { "$T/lab/lab" "$@"; }
tick() { lab swarm tick > "$T/tick" 2>&1 || { cat "$T/tick" >&2; fail "lab swarm tick failed"; }; }

git init -q "$T/src"; echo 'print(1)' > "$T/src/app.py"; git -C "$T/src" add -A; git -C "$T/src" commit -q -m first
lab chat demo --from "$T/src" > /dev/null 2>&1 || fail "lab chat failed"
lab chat other --from "$T/src" > /dev/null 2>&1
P="$LABP/demo"; REQ="$P/logs/chat/swarms"; ANS="$P/control/swarms"
base="$(git -C "$P/work/repo" rev-parse main)"
client() { LAB_SWARM_OUT="${W:-$P}/logs/chat/swarms" LAB_SWARM_IN="${W:-$P}/control/swarms" LAB_SWARM_REPO="$P/work/repo" LAB_SWARM_WORK="$P/work" LAB_SWARM_POLL=0.1 "$P/chat-home/.local/bin/lab-swarm" "$@"; }
st() { jq -r ".$2 // \"\"" "$ANS/$1/status.json"; }
ask() { client request --agents "$1" --budget "$2" <<< "${3:-Review app.py for mistakes and improve it.}"; }

# --- off until the human turns it on
mkdir -p "$REQ"; echo '{"task":"a task that is long enough","agents":1,"budget_usd":5}' > "$REQ/20260101-000000-aaaa.json"
tick; [ ! -e "$ANS" ] || fail "a project that was not turned on got an answer"
rm "$REQ"/*.json
lab swarm demo on > "$T/out" 2>&1 || { cat "$T/out"; fail "lab swarm on failed"; }
[ -x "$P/chat-home/.local/bin/lab-swarm" ] && [ -f "$P/chat-home/.claude/skills/lab-swarm/SKILL.md" ] || fail "the agent did not get the command and its skill"
grep -q 'enable --now agent-lab-swarm.timer' "$CALLS.systemctl" && grep -q "ExecStart=$T/lab/lab swarm tick" "$T/config/systemd/user/agent-lab-swarm.service" || fail "no timer"
! grep -q 'chat-stop\|^rm \|^stop ' "$CALLS" || fail "turning it on touched the running container"
[[ "$(lab swarm)" == *'limits: $20.00 per swarm, $100.00 per calendar month, 7 agents'* ]] || fail "defaults: $(lab swarm)"
ok "off by default; turning it on gives the running agent the command and starts the timer, without a restart"

# --- requests are data: what is wrong is refused, what is hostile does nothing
put() { cat > "$REQ/$1.json"; }
echo 'not json' | put 20260101-000001-aaaa
echo '["a list"]' | put 20260101-000002-aaaa
echo '{"task":"a task that is long enough","agents":8,"budget_usd":20}' | put 20260101-000003-aaaa
echo '{"task":"a task that is long enough","agents":2,"budget_usd":20.01}' | put 20260101-000004-aaaa
echo '{"task":"a task that is long enough","agents":2,"budget_usd":NaN}' | put 20260101-000005-aaaa
echo '{"task":"a task that is long enough","agents":true,"budget_usd":5}' | put 20260101-000006-aaaa
echo '{"task":"a task that is long enough","agents":"2; touch x","budget_usd":5}' | put 20260101-000007-aaaa
echo '{"task":"a task that is long enough","agents":7,"budget_usd":10}' | put 20260101-000008-aaaa
head -c 200000 /dev/zero | tr '\0' ' ' | put 20260101-000009-aaaa
ln -s "$T/lab/secrets/worker.env" "$REQ/20260101-000010-aaaa.json"
mkfifo "$REQ/20260101-000011-aaaa.json"
echo '{"task":"a task that is long enough","agents":1,"budget_usd":-5}' | put 20260101-000012-aaaa
echo '{}' > "$REQ/..json"; echo '{}' > "$REQ/x;reboot.json"
: > "$CALLS"; tick
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
  [ "$(st 20260101-0000$i-aaaa state)" = refused ] || fail "request $i was not refused: $(cat "$ANS/20260101-0000$i-aaaa/status.json" 2>&1)"
done
[ "$(ls "$ANS" | wc -l)" = 12 ] || fail "a file that is no request got an answer: $(ls "$ANS")"
! grep -rq test-key "$ANS" "$LABP/.swarm" || fail "a link led to the lab's secrets"
! grep -q '^run ' "$CALLS" || fail "a refused request started a container"
[[ "$(st 20260101-000003-aaaa reason)" == *"over the limit of 7"* && "$(st 20260101-000008-aaaa reason)" == *"enough for 4"* ]] || fail "the reasons do not help: $(st 20260101-000008-aaaa reason)"
rm -rf "$REQ"; ln -s "$T/lab/secrets" "$REQ"; tick; rm "$REQ"; mkdir "$REQ"
ok "a bad, oversized, linked or hostile request is refused with a reason, reads nothing and starts nothing"

# --- it waits for memory, then starts within the limits, on the API key though the plan is chosen
key="$(ask 2 10 'Review app.py for mistakes $(touch '"$T"'/pwned) `touch '"$T"'/pwned` and improve it.')"
mem 3000000; tick
[ "$(st "$key" state)" = waiting ] && [[ "$(st "$key" reason)" == *"waits for memory"* ]] || fail "it does not wait for memory: $(cat "$ANS/$key/status.json")"
mem 22000000; : > "$CALLS"; tick
[ "$(st "$key" state)" = working ] || fail "it did not start: $(cat "$ANS/$key/status.json" "$T/tick")"
id="$(st "$key" id)"; S="$LABP/$id"
[ "$(grep -c "^run .*--name lab-$id-[12] " "$CALLS")" = 2 ] || fail "not two workers: $(grep '^run' "$CALLS")"
run="$(grep -m 1 "^run .*--name lab-$id-1 " "$CALLS")"
for want in "--label lab.auth=api" "-e SWARM_SHARE=4.25" "-e SWARM_PHASE=work" "--memory 2g --memory-swap 2g" "--oom-score-adj 900" "--cpu-shares 256"; do [[ "$run" == *"$want"* ]] || fail "the worker lacks '$want': $run"; done
[[ "$run" != *"/source"* && "$run" != *"$P/work"* ]] || fail "the project's folder is mounted though that is off: $run"
[[ "$run" != *test-key* && "$run" != *docker.sock* ]] || fail "$run"
! grep -q TOKEN "$T/lab/secrets/worker.run.env" || fail "the worker got the plan's token"
[ ! -e "$T/pwned" ] || fail "the task was run as a command"
git --git-dir "$S/workspace.git" show main:SPEC.md | grep -qF '$(touch' || fail "the task did not arrive as it was written"
for f in .lab/AGENT_PROMPT.md .lab/INIT_PROMPT.md .lab/REPORT_PROMPT.md .lab/base; do git --git-dir "$S/workspace.git" show "main:$f" > /dev/null || fail "no $f"; done
[ "$(git --git-dir "$S/upstream.git" rev-parse main)" = "$base" ] || fail "the swarm does not start from the project's main"
ok "it waits for memory, then runs on a copy, on the API key, with a share of the budget for each agent"

key2="$(ask 1 5)"; W="$LABP/other"; tick; W=""
[ "$(st "$key2" state)" = waiting ] || fail "two swarms at once"
ok "one swarm at a time: the next one keeps its place"

# --- the work ends when every task is done; agent 1 writes the report; the result goes back
say_state() { mkdir -p "$S/logs/agent-$1"; echo "{\"state\":\"$2\"}" > "$S/logs/agent-$1/state.json"; }
row() { printf '1\t2\t0\t%s\t3\tfalse\t%s\tx.jsonl\tapi\t0\t0\n' "$2" "$3" >> "$S/logs/agent-$1/sessions.tsv"; }
say_state 1 running; say_state 2 running; row 1 1.5 work; tick
[ "$(st "$key" state) $(st "$key" spent_usd)" = "working 1.5" ] || fail "progress: $(cat "$ANS/$key/status.json")"
git clone -q -b main "$S/upstream.git" "$T/code"; echo 'print(2)' > "$T/code/app.py"; git -C "$T/code" commit -qam "better"; git -C "$T/code" push -q origin HEAD:main
git clone -q -b main "$S/workspace.git" "$T/ws"; mkdir -p "$T/ws/findings"; echo found > "$T/ws/findings/one.md"; ln -s /etc/passwd "$T/ws/findings/two.md"; echo '# Report' > "$T/ws/REPORT.md"
git -C "$T/ws" add -A; git -C "$T/ws" commit -qm work; git -C "$T/ws" push -q origin HEAD:main
say_state 2 "done"; row 2 2 work; echo "1 0.75 work" > "$S/logs/agent-2/session.open"; : > "$CALLS"; tick
[ "$(st "$key" state)" = reporting ] || fail "it does not go on to the report: $(cat "$ANS/$key/status.json")"
[ "$(grep -c '^run ' "$CALLS")" = 1 ] && grep -q "^run .*--name lab-$id-1 .*-e SWARM_SHARE=1.5 -e SWARM_PHASE=report" "$CALLS" || fail "the report is not agent 1 alone with the part kept for it: $(grep '^run' "$CALLS")"
say_state 1 reported; row 1 0.5 report; tick
[ "$(st "$key" state) $(st "$key" spent_usd) $(st "$key" code)" = "done 4.75 true" ] || fail "the end (4 spent, and a session that was killed counts whole): $(cat "$ANS/$key/status.json" "$T/tick")"
[ "$(cat "$ANS/$key/REPORT.md")" = '# Report' ] && [ "$(cat "$ANS/$key/findings/one.md")" = found ] || fail "the report did not come back"
! grep -rq root: "$ANS/$key/findings" || fail "a link in the swarm's findings was followed on this machine"
[ ! -e "$S" ] || fail "the swarm's copy is still there"
[ "$(git -C "$P/work/repo" rev-parse main)" = "$base" ] && [ "$(cat "$P/work/repo/app.py")" = 'print(1)' ] || fail "the project's own files changed"
[[ "$(client wait "$key")" == *REPORT.md*"lab-swarm fetch"* ]] || fail "lab-swarm wait"
client fetch "$key" > /dev/null; [ "$(git -C "$P/work/repo" show "swarm/$key:app.py")" = 'print(2)' ] && [ "$(git -C "$P/work/repo" rev-parse main)" = "$base" ] || fail "lab-swarm fetch"
ok "the report and the code come back, the code as a branch; the project's files are untouched and the copy is removed"

# --- the month's total: what was spent, and the whole budget of what runs
[ "$(st "$key2" state)" = working ] || { tick; }
[ "$(st "$key2" state)" = working ] || fail "the one in line did not start: $(cat "$ANS/$key2/status.json")"
lab swarm limits --month 12 | grep -q '\$12.00 per calendar month' || fail "limits"
key3="$(ask 1 3)"; id2="$(st "$key2" id)"
lab swarm stop "$id2" --now > /dev/null; S="$LABP/$id2"; mkdir -p "$S/logs/agent-1"; row 1 4.9 work; tick
[ "$(st "$key2" state) $(st "$key2" spent_usd)" = "stopped 4.9" ] && [ ! -e "$S" ] && grep -q 'No report was written' "$ANS/$key2/REPORT.md" || fail "stop --now: $(cat "$ANS/$key2/status.json" "$T/tick")"
tick; [ "$(st "$key3" state)" = refused ] && [[ "$(st "$key3" reason)" == *'left this month ($2.35 of $12.00)'* ]] || fail "over the month: $(cat "$ANS/$key3/status.json")"
rm -rf "$ANS/$key3"; tick; [ ! -e "$ANS/$key3/status.json" ] || fail "a request that was answered is taken up again"
for r in "$LABP"/.swarm/records/*.json; do sed -i -E 's/"started": [0-9]+/"started": 1700000000/' "$r"; done
key4="$(ask 1 3)"; tick; [ "$(st "$key4" state)" = working ] || fail "last month's spending counts this month"
ok "the month's limit holds, and starts afresh with the month"

# --- a start that fails or is cut off is cleaned up and does not block the line
client stop "$key4" > /dev/null; tick; [ "$(st "$key4" state)" = reporting ] || fail "the agent cannot end its own swarm"
S="$LABP/$(st "$key4" id)"; say_state 1 spent; tick; [ "$(st "$key4" state)" = "done" ] || fail "$(cat "$ANS/$key4/status.json")"
key5="$(ask 1 3)"; touch "$CALLS.norun"; tick; rm "$CALLS.norun"
[ "$(st "$key5" state)" = failed ] && [ ! -e "$LABP/$(st "$key5" id)" ] || fail "a failed start: $(cat "$ANS/$key5/status.json"; ls "$LABP")"
key6="$(ask 1 3)"; tick; id6="$(st "$key6" id)"; sed -i 's/"state": "working"/"state": "starting"/' "$LABP/.swarm/records/$id6.json"; tick
[ "$(st "$key6" state)" = failed ] && [ ! -e "$LABP/$id6" ] || fail "a start that was cut off stays: $(cat "$ANS/$key6/status.json")"
ok "a start that fails or is cut off leaves nothing behind"

# --- the data: the whole folder, read-only, with keys covered
echo KEY=1 > "$P/work/repo/.env"; mkdir -p "$P/work/data/keys" "$P/work/repo/sub"; echo x > "$P/work/repo/sub/.env.local"; echo x > "$P/work/.env.example"
ln -s "$T/lab/secrets" "$P/work/data/link"
lab swarm demo data on --hide data/keys > /dev/null; key7="$(ask 1 3)"; : > "$CALLS"; tick
run="$(grep -m 1 '^run ' "$CALLS")"
[[ "$run" == *"-v $P/work:/source:ro"* ]] || fail "no read-only folder: $run"
for want in "/dev/null:/source/repo/.env:ro" "/dev/null:/source/repo/sub/.env.local:ro" "$LABP/.swarm/empty:/source/data/keys:ro"; do [[ "$run" == *"$want"* ]] || fail "not hidden: $want in $run"; done
[[ "$run" != *".env.example"* && "$run" != *"data/link"* && "$(st "$key7" data)" == true ]] || fail "$run"
lab swarm stop "$(st "$key7" id)" --now > /dev/null; tick
! lab swarm demo data on --hide ../../secrets > /dev/null 2>&1 || fail "--hide leaves the project"
rm -rf "$P/work/data/keys"; ln -s "$T" "$P/work/data/keys"; key8="$(ask 1 3)"; tick
[ "$(st "$key8" state)" = failed ] || fail "something to hide that became a link must stop the start"
ok "with the data on, the whole folder is read-only and .env files and named paths are covered"

printf 'broker = 1\napi_key = "abcdefghijklmnop1234"\n' > "$P/work/repo/conf.py"
names="$(client check-secrets)"
grep -qx 'repo/conf.py' <<< "$names" && grep -qx 'repo/.env' <<< "$names" && ! grep -q 'abcdefgh\|KEY=1' <<< "$names" || fail "check-secrets: $names"
printf 'x = 1\n-----BEGIN OPENSSH PRIVATE KEY-----\n' > "$P/work/data/note.txt"; mkdir -p "$P/work/repo/node_modules/m"; cp "$P/work/repo/conf.py" "$P/work/repo/node_modules/m/"
names="$(client check-secrets)"
grep -qx 'data/note.txt' <<< "$names" && ! grep -q node_modules <<< "$names" || fail "check-secrets, a key in a plain file: $names"
# the server and a project's image need not have the same tools: only what every system has, and never "clean" without a search
mkdir "$T/fewbin" "$T/deafbin"; for t in bash find sed sort; do ln -s "$(command -v $t)" "$T/fewbin/$t"; ln -s "$(command -v $t)" "$T/deafbin/$t"; done
out="$(PATH="$T/fewbin" client check-secrets 2>&1)" && fail "check-secrets without grep says: $out"; [[ "$out" == *"nothing was checked"* ]] || fail "check-secrets without grep: $out"
printf '#!/bin/sh\nexit 1\n' > "$T/deafbin/grep"; chmod +x "$T/deafbin/grep"
out="$(PATH="$T/deafbin" client check-secrets 2>&1)" && fail "check-secrets with a grep that finds nothing says: $out"; [[ "$out" == *"nothing was checked"* ]] || fail "check-secrets with a deaf grep: $out"
ok "check-secrets lists names and never what is inside, and refuses to answer without a working search"

lab swarm limits --month 100 > /dev/null; lab swarm demo off > /dev/null; [ ! -e "$P/chat-home/.local/bin/lab-swarm" ] || fail "off leaves the command"
echo '{"task":"a task that is long enough","agents":1,"budget_usd":5}' | put 20260201-000000-aaaa; tick; [ ! -e "$ANS/20260201-000000-aaaa" ] || fail "off still answers"
ok "off is off"

# --- the loop: shares, killed sessions, the end of the work
fns="$(sed -n -e '/^swarm_settle() {$/,/^}$/p' -e '/^swarm_left() {$/,/^}$/p' -e '/^swarm_cost() {/,/^}$/p' -e '/^swarm_finished() {$/,/^}$/p' -e '/^swarm_release() {$/,/^}$/p' "$SRC/worker/loop.sh")"; eval "$fns"
LOGS="$T/l"; mkdir "$LOGS"; LAB_AUTH=api; SWARM_SHARE=4.25; SWARM_PHASE=work
[ "$(swarm_left)" = 4.25 ] || fail "a fresh share: $(swarm_left)"
printf '1\t2\t0\t1.25\t3\tfalse\twork\tx\tapi\t0\t0\n1\t2\t0\t9\t3\tfalse\treport\tx\tapi\t0\t0\n' > "$LOGS/sessions.tsv"
[ "$(swarm_left)" = 3.00 ] || fail "what is left: $(swarm_left)"
echo "100 2.90 work" > "$LOGS/session.open"; swarm_settle; [ -z "$(swarm_left)" ] && [ ! -e "$LOGS/session.open" ] || fail "a killed session is free"
SWARM_PHASE=report SWARM_SHARE=20; [ "$(swarm_left)" = 11.00 ] || fail "the report's share: $(swarm_left)"
echo '{"type":"assistant"}' > "$T/a.jsonl"; : > "$T/b.jsonl"
[ "$(swarm_cost "$T/a.jsonl" "" 3) $(swarm_cost "$T/b.jsonl" "" 3) $(swarm_cost "$T/a.jsonl" 0.4 3)" = "3 0 0.4" ] || fail "the cost of a session that told none"
cd "$T/ws"; mkdir -p tasks current_tasks; ! swarm_finished || fail "no tasks yet is not finished"
echo '{"id":"a","status":"done"}' > tasks/a.json; swarm_finished || fail "all done"; echo '{"id":"b","status":"todo"}' > tasks/b.json; ! swarm_finished || fail "one open"
echo '{broken' > tasks/b.json; ! swarm_finished || fail "an unreadable task counts as done"
ok "a session that was killed counts as spent, the report has a share of its own, and the work ends with the last task"

echo "$passed checks passed"
