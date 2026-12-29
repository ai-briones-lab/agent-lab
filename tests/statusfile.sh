#!/usr/bin/env bash
# Tests status files: what a chat agent's container writes about its own place, what
# "./lab status" and the dashboard make of it, and projects outside the lab, which exist
# here only as such a file. Stub docker, real git. Run: tests/statusfile.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export CLAUDE_CONFIG_DIR="$T/no-claude"   # this machine's own login, and its end date, are not under test
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR LAB_STATUS_STALE
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets"
cp "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$T/lab/"; cp -r "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/docker"; chmod +x "$T/docker"
export LAB_DOCKER="$T/docker"
lab() { "$T/lab/lab" "$@"; }
L="$T/lab"; P="$L/projects/demo"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
NOW="$(date +%s)"

# --- the container's side: the file is made from the clone, the sessions and the agent's line
fns="$(sed -n '/^  open_chats() {$/,/^  }$/p; /^  write_status() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"write_status() {"* ]] || fail "write_status not found in worker/loop.sh"
eval "$fns"
git clone -q -b main "$P/work/repo" "$T/work/repo"
H="$T/home"; S="$H/.claude/projects/-work/sess1/subagents"; mkdir -p "$S" "$T/work/.planning" "$T/logs"
( cd "$T/work/repo"; echo a > a; git add a; GIT_AUTHOR_NAME=demo/agent-0 git commit -q -m "First thing"$'\t'"with a tab"
  echo b > b; git add b; GIT_AUTHOR_NAME=demo/agent-0 git commit -q -m "Second thing" )
printf '\n# Parser half done, waits for your word on the grammar\nmore\n' > "$T/work/.planning/HEADLINE.md"
echo '{"agentType":"tester","description":"Run the parser suite"}' > "$S/agent-a1.meta.json"; echo '{}' > "$S/agent-a1.jsonl"
echo '{"agentType":"Explore","description":"Done already","finished":true}' > "$S/agent-a2.meta.json"; echo '{}' > "$S/agent-a2.jsonl"
echo '{"agentType":"builder","description":"Left hours ago"}' > "$S/agent-a3.meta.json"; echo '{}' > "$S/agent-a3.jsonl"; touch -d '2 hours ago' "$S/agent-a3.jsonl"
printf 'noise Capacity: 1/4 noise\nCapacity: 2/4\n' > "$T/logs/remote-control.log"
box() { ( set +e +o pipefail; HOME="$H" LOGS="$T/logs" WORK="$T/work/repo" ROOT="$T/work" PROJECT=demo "$@" ); }   # the loop runs without -e
box write_status || fail "write_status failed"
F="$T/logs/status.json"
[ "$(jq -c '[.format, .name, .headline, .sessions, .branch, .commit_count, .unpushed]' "$F")" = '[1,"demo","Parser half done, waits for your word on the grammar",2,"main",3,2]' ] \
  || fail "the status file does not tell the project, its headline, sessions, branch and commits: $(cat "$F")"
[ "$(jq -c '.agents' "$F")" = '[{"role":"tester","task":"Run the parser suite"}]' ] || fail "the subagents at work are not exactly the unfinished, recent ones: $(jq -c .agents "$F")"
[ "$(jq -r '.commits[0].subject + "|" + .commits[0].author + "|" + (.commits | length | tostring)' "$F")" = "Second thing|demo/agent-0|3" ] || fail "the last commits are not told: $(jq -c .commits "$F")"
[ "$(jq -r '.written' "$F")" -ge "$NOW" ] || fail "the file does not say when it was written"
rm -rf "$T/work/.planning" "$S" "$T/logs/remote-control.log"; box write_status
[ "$(jq -c '[.headline, .sessions, .agents]' "$F")" = '["",null,[]]' ] || fail "a place without headline, sessions or subagents is not told as such: $(cat "$F")"
grep -q 'n % 4)) != 0 \] || write_status' "$SRC/worker/loop.sh" || fail "the status file is not written again while the container runs"
ok "a chat container writes its status file: commits, unpushed, sessions, subagents at work, the agent's headline"

# --- the chats: one per running session, with the subagents it started
C="$H/.claude/sessions"; A=aaaaaaaa-0000-4000-8000-000000000001; B=aaaaaaaa-0000-4000-8000-000000000002; D=aaaaaaaa-0000-4000-8000-000000000003
mkdir -p "$C" "$T/proc/11" "$T/proc/12" "$T/proc/13"
sess() { printf '{"pid":%s,"procStart":"%s","kind":"interactive","sessionId":"%s","status":"%s","startedAt":%s000,"statusUpdatedAt":%s000,"bridgeSessionId":%s,"name":"work-ab"}' "$@" > "$C/$1.json"; }
born() { echo "$1 (my claude) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 $2 0" > "$T/proc/$1/stat"; }
sess 11 500 "$A" busy "$NOW" "$NOW" '"session_01Abc"'; born 11 500
sess 12 600 "$B" idle "$NOW" "$NOW" null; born 12 600
sess 13 700 "$D" busy "$NOW" "$NOW" null; born 13 999      # the number was given to another process
sess 14 800 "$D" busy "$NOW" "$NOW" null                   # the process is gone
S="$H/.claude/projects/-work/$A/subagents"; mkdir -p "$S" "$H/.claude/projects/-work/$B" "$T/logs/sessions"
echo '{"lastPrompt":"secret words"}' > "$H/.claude/projects/-work/$A.jsonl"
echo '{"customTitle":"Tag \"names\""}' > "$H/.claude/projects/-work/$B/custom-title.json"
echo 'Photo import' > "$T/logs/sessions/x.title"; echo 'https://claude.ai/code/session_01Abc' > "$T/logs/sessions/x.url"
sub() { echo "{\"agentType\":\"tester\",\"description\":\"$2\"$3}" > "$S/agent-$1.meta.json"; echo '{}' > "$S/agent-$1.jsonl"; touch -d "$4" "$S/agent-$1.jsonl"; }
sub 1 "at work" "" now; sub 2 "in a long command" "" '20 minutes ago'; sub 3 "finished" ',"finished":true' '5 minutes ago'; sub 4 "long gone" "" '2 hours ago'
export PROC="$T/proc"; box write_status || fail "write_status failed with chats"
[ "$(jq -c '[.sessions, (.chats[] | [.id, .title, .state, .link])]' "$F")" = "[2,[\"$A\",\"Photo import\",\"busy\",\"session_01Abc\"],[\"$B\",\"Tag \\\"names\\\"\",\"idle\",\"\"]]" ] \
  || fail "the chats are not exactly those whose process runs, with title, state and link: $(jq -c .chats "$F")"
[ "$(jq -c '[.chats[0].agents[] | [.task, .finished]]' "$F")" = '[["at work",false],["in a long command",false],["finished",true]]' ] || fail "a chat's subagents: $(jq -c '.chats[0].agents' "$F")"
[ "$(jq '.chats[0] | .since == '"$NOW"' and .started == '"$NOW"' and (.active >= '"$NOW"') and (.agents[1].moved < '"$NOW"')' "$F")" = true ] || fail "a chat's times: $(jq -c '.chats[0]' "$F")"
! grep -q 'secret words' "$F" || fail "what was said in a chat reached the status file"
rm -rf "$C"/*; box write_status
[ "$(jq -c '[.sessions, .chats]' "$F")" = '[0,[]]' ] || fail "no chat open is not told as such: $(cat "$F")"
rm -rf "$C" "$S" "$T/logs/sessions"; box write_status
[ "$(jq -c '[.sessions, has("chats")]' "$F")" = '[null,false]' ] || fail "chats that cannot be known are told as none: $(cat "$F")"
ok "a chat container lists its open chats with state, link and subagents, not dead ones and nothing that was said"

# --- the lab's side: ./lab status shows what the file tells
status_file() { # status_file <path> <written> [jq filter]: the file above, as if written then
  box write_status; jq -c --argjson w "$2" ".written = \$w | ${3:-.}" "$F" > "$1.tmp" && mv "$1.tmp" "$1"
}
mkdir -p "$P/logs/chat"
status_file "$P/logs/chat/status.json" "$NOW" '.headline = "Parser half done" | .agents = [{"role":"tester","task":"suite"},{"role":"tester","task":"more"},{"role":"reviewer","task":"diff"}]'
out="$(lab status demo 2>&1)" || fail "lab status failed: $out"
[[ "$out" == *"3 commits"*"Second thing"* ]] || fail "status does not show the commits the agent has and the lab's repository lacks: $out"
[[ "$out" == *"  Parser half done"* ]] || fail "status does not show the headline: $out"
[[ "$out" == *"3 subagents at work (reviewer, 2 tester)"* && "$out" == *"2 commits not pushed"* ]] || fail "status does not show the subagents and what is not pushed: $out"
[[ "$out" != *stale* ]] || fail "a fresh file is called stale: $out"
# What the agent reads at each start beyond the lab's block, and how long its state file is:
# counted in the container, shown by the lab only when they have grown.
mkdir -p "$T/work/.claude/rules" "$T/work/.planning" "$H/.claude/projects/${T//\//-}-work/memory"
printf '%0100d' 0 > "$T/work/CLAUDE.md"; printf '%030d' 0 > "$T/work/.claude/rules/always.md"
printf -- '---\npaths:\n  - "repo/**"\n---\n%0500d' 0 > "$T/work/.claude/rules/part.md"
printf '%07d' 0 > "$H/.claude/projects/${T//\//-}-work/memory/MEMORY.md"; printf 'a\nb\nc\n' > "$T/work/.planning/STATE.md"
box write_status
[ "$(jq -c '[.steering_bytes, .state_lines]' "$F")" = '[137,3]' ] || fail "the status file does not count CLAUDE.md, rules without paths and the memory index, or the state's lines: $(jq -c '[.steering_bytes, .state_lines]' "$F")"
status_file "$P/logs/chat/status.json" "$NOW"
out="$(lab status demo 2>&1)"; [[ "$out" != *"instructions at each start"* && "$out" != *"state file of"* ]] || fail "small steering files are reported: $out"
status_file "$P/logs/chat/status.json" "$NOW" '.steering_bytes = 31000 | .state_lines = 212'
out="$(lab status demo 2>&1)"
[[ "$out" == *"reads 31 KB of its own instructions at each start, state file of 212 lines"* ]] || fail "status does not show steering files that have grown: $out"
out="$(cd "$L" && LAB_ROOT="$L" python3 -c 'import time, labstat, labdash
print(labdash.attention(labstat.project_info(labstat.project_dir("demo")), time.time()))')"
[[ "$out" == *"own files have grown"*"/tidy"* ]] || fail "the dashboard does not point out steering files that have grown: $out"
status_file "$P/logs/chat/status.json" "$NOW" '.steering_bytes = "<b>" | .state_lines = -3'
out="$(lab status demo 2>&1)" || fail "bad sizes break lab status: $out"
[[ "$out" != *"<b>"* && "$out" != *"state file of"* ]] || fail "sizes that are no numbers are shown: $out"
rm -rf "$T/work/.claude" "$T/work/.planning" "$T/work/CLAUDE.md"
ok "the status file counts what the agent reads at each start and its state's lines; the lab says so when they have grown"

status_file "$P/logs/chat/status.json" "$((NOW - 3600))"
out="$(lab status demo 2>&1)"
[[ "$out" == *"as of 1h00m ago (stale)"* && "$out" == *"Second thing"* ]] || fail "an old file is not shown as stale, with what it told: $out"
# The agent's container writes that folder: nothing in the file is trusted beyond text to show.
printf '{"format":1,"name":"../x","written":"soon","headline":["a"],"sessions":-4,"commits":[{"sha":"<b>","time":1},"x",{"sha":"abc1234","time":%s,"author":7,"subject":"<script>alert(1)</script>"}],"agents":"many","chats":[7,{"id":"<i>","title":["x"],"state":"<b>","link":"session_01Abc/../x","agents":[3,{"task":5}]}],"unpushed":1e99}' "$NOW" > "$P/logs/chat/status.json"
out="$(lab status demo 2>&1)" || fail "a malformed status file breaks lab status: $out"
[[ "$out" == *"abc1234"* && "$out" != *"<b>"* && "$out" != *"not pushed"* && "$out" != *subagent* ]] || fail "a malformed file is not reduced to its valid parts: $out"
for bad in 'not json' '[1]' '{"format":2,"commits":[{"sha":"abc1234","time":9999999999,"subject":"other format"}]}'; do
  printf '%s' "$bad" > "$P/logs/chat/status.json"
  out="$(lab status demo 2>&1)" || fail "status failed on a bad status file ($bad): $out"
  [[ "$out" == *"0 commits"* && "$out" != *"other format"* ]] || fail "a bad status file ($bad) was used: $out"
done
echo '{"format":1,"headline":"from elsewhere"}' > "$T/elsewhere.json"; rm "$P/logs/chat/status.json"; ln -s "$T/elsewhere.json" "$P/logs/chat/status.json"
[[ "$(lab status demo 2>&1)" != *"from elsewhere"* ]] || fail "a link in the agent's log folder was followed"
rm "$P/logs/chat/status.json"
ok "lab status shows a chat agent's headline, commits, unpushed work and subagents from its file, old ones as stale, bad ones not at all"

# --- projects outside the lab: a file in status/ is all there is of them
[[ "$(lab status 2>&1)" != *"outside the lab"* ]] || fail "an outside project without a file"
mkdir -p "$L/status"
status_file "$L/status/ankivm.json" "$NOW" '.name = "ankivm" | .headline = "Deck export works, <b>cleaning</b> tags" | .agents = [{"role":"importer","task":"media"}] | .sessions = 1'
status_file "$L/status/demo.json" "$NOW" '.headline = "pretends to be a lab project"'
status_file "$L/status/Bad_Name.json" "$NOW"
out="$(lab status 2>&1)" || fail "lab status failed with outside projects: $out"
[[ "$out" == *"■ demo "* && "$out" == *"□ ankivm [outside the lab] 1 session open · last commit "*"told "*"Deck export works"*"1 subagent at work (importer)"*"Second thing"* ]] \
  || fail "an outside project is not listed after the lab's own, with what its file tells: $out"
[[ "$out" != *"pretends to be"* && "$out" != *Bad_Name* ]] || fail "a status file took the place of a lab project, or a bad name was listed: $out"
[[ "$(lab status ankivm 2>&1)" == *"□ ankivm [outside the lab]"* ]] || fail "lab status <name> does not find an outside project"
[ "$(lab status --json | jq -r '.[] | select(.name == "ankivm") | .state + " " + (.outside.agents | length | tostring)')" = "outside 1" ] || fail "--json does not carry the outside project"
status_file "$L/status/ankivm.json" "$((NOW - 7200))" '.name = "ankivm"'
out="$(lab status 2>&1)"; [[ "$out" == *"□ ankivm [outside the lab]"*"as of 2h00m ago (stale)"* ]] || fail "an outside project whose file is old is not shown as stale: $out"
if lab chat-stop ankivm >/dev/null 2>&1 || lab stop ankivm >/dev/null 2>&1 || lab steer ankivm "x" >/dev/null 2>&1; then fail "a command acted on a project outside the lab"; fi
ok "a project outside the lab is listed from its status file, read-only, stale when the file is old"

# --- the dashboard draws both
# A container that runs: the subagents of a stopped one are not shown, whatever its last file said.
printf '#!/usr/bin/env bash\n[[ "$*" != *label=lab.project=demo* ]] || printf "chat\\tlab-demo-chat\\trunning\\tUp 2 hours\\t\\n"\n' > "$T/docker"
echo '{"state":"running","detail":"","since":1}' > "$P/logs/chat/state.json"
status_file "$P/logs/chat/status.json" "$NOW" '.headline = "Parser <i>half</i> done" | .agents = [{"role":"tester","task":"suite <x>"}]'
status_file "$L/status/ankivm.json" "$NOW" '.name = "ankivm" | .headline = "Deck export <b>works</b>" | .agents = [{"role":"importer","task":"media"}] | .sessions = 1'
page() { (cd "$L" && LAB_ROOT="$L" python3 -c '
import sys, time, labstat, labdash
labdash._request.theme = labdash.DEFAULT_THEME
now = time.time()
if sys.argv[1] == "/":
    print(labdash.html_overview([labstat.project_info(d, now, rich=True) for d in labstat.project_dirs()], now, labstat.outside_infos(now)))
elif labstat.project_dir(sys.argv[1]):
    print(labdash.html_project(labstat.project_info(labstat.project_dir(sys.argv[1]), now, rich=True), now))
else:
    print(labdash.html_outside(labstat.outside_info(sys.argv[1], now), now))
' "$1"); }
html="$(page /)" || fail "the overview failed"
[[ "$html" == *"Outside the lab"*"/p/ankivm"*"Deck export &lt;b&gt;works&lt;/b&gt;"*"importer"* ]] || fail "the overview does not draw the outside project, or does not escape its text"
[[ "$html" == *"Parser &lt;i&gt;half&lt;/i&gt; done"*"suite &lt;x&gt;"*"tester"* ]] || fail "the overview does not draw the chat agent's headline and subagents, escaped"
[[ "$html" != *"<b>works"* && "$html" != *"<i>half"* ]] || fail "text from a status file reached the page unescaped"
html="$(page ankivm)" || fail "the outside project's page failed"
[[ "$html" == *"lives outside the lab"* && "$html" == *"Second thing"* && "$html" == *"importer"* ]] || fail "the outside project's page does not show its commits and subagents"
html="$(page demo)" || fail "the project page failed"
[[ "$html" == *"tester"* && "$html" == *"Second thing"* ]] || fail "the project page does not show the chat agent's subagents and commits"
grep -q 'labstat.outside_info(m.group(1), now)' "$SRC/labdash.py" && grep -q '+ labstat.outside_infos(now)' "$SRC/labdash.py" || fail "the dashboard's routes do not serve outside projects"
ok "the dashboard draws a chat agent's subagents and headline, and outside projects on a page of their own, all text escaped"

echo "PASS $passed"
