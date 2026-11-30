#!/usr/bin/env bash
# Tests what keeps worker sessions short and cheap: the pieces of worker/loop.sh that decide
# whether a session starts and record how large it grew, and the layout that "lab new" gives
# a project so that agents don't edit the same files. Run: tests/worker.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
# Nor the setting an agent's container carries for its own commits: each check here sets its own.
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# The loop's functions, taken out of worker/loop.sh (the loop itself needs a container).
fns="$(sed -n -e '/^context_stats() {$/,/^}$/p' -e '/^pending_messages() {$/,/^}$/p' -e '/^all_claimed() {$/,/^}$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"context_stats()"* && "$fns" == *"pending_messages()"* && "$fns" == *"all_claimed()"* ]] \
  || fail "context_stats, pending_messages or all_claimed not found in worker/loop.sh"
eval "$fns"

# --- how large a session's context was
turn() { printf '{"type":"assistant","parent_tool_use_id":%s,"message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' "$@"; }
{
  echo '{"type":"system","subtype":"init"}'
  turn null 4 15000 4000
  echo 'not json at all'
  turn '"toolu_1"' 9 900000 0     # a subagent's own context is not this conversation's
  turn null 2 60000 1500
  turn null 1 40000 500           # after a compaction the context is smaller again
  echo '{"type":"result","num_turns":3,"total_cost_usd":1.5}'
} > "$T/session.jsonl"
[ "$(context_stats "$T/session.jsonl")" = "19004 61502" ] || fail "context start and peak: got '$(context_stats "$T/session.jsonl")'"
: > "$T/empty.jsonl"
[ "$(context_stats "$T/empty.jsonl")" = "0 0" ] || fail "a session without turns should give 0 0"
grep -qF '"$LAB_AUTH" "${ctx_start:-0}" "${ctx_peak:-0}" >> "$LOGS/sessions.tsv"' "$SRC/worker/loop.sh" \
  || fail "the loop no longer records who paid and the context size of each session"
ok "the loop measures the context at the start and at the peak of a session"

# --- a worker keeps only the credential it was started for
pick="$(sed -n '/^case "${LAB_AUTH:-}" in$/,/^esac$/p' "$SRC/worker/loop.sh")"
[ -n "$pick" ] || fail "the credential choice was not found in worker/loop.sh"
kept() { ( export ANTHROPIC_API_KEY=key CLAUDE_CODE_OAUTH_TOKEN=token; LAB_AUTH="$1"; eval "$pick"
           echo "$LAB_AUTH ${ANTHROPIC_API_KEY:-} ${CLAUDE_CODE_OAUTH_TOKEN:-}" ); }
[ "$(kept plan)" = "plan  token" ] || fail "plan mode must drop the API key: $(kept plan)"
[ "$(kept api)" = "api key " ] || fail "api mode must drop the plan token: $(kept api)"
[ "$( (unset ANTHROPIC_API_KEY; CLAUDE_CODE_OAUTH_TOKEN=token; LAB_AUTH=; eval "$pick"; echo "$LAB_AUTH") )" = plan ] \
  || fail "a container started by an older lab with only a plan token is on the plan"
ok "a worker session runs on the chosen credential only, and records which"

# --- a session starts only when there is something to do
R="$T/repo"; git init -q "$R"; cd "$R"
mkdir tasks current_tasks
task() { printf '{"id": "%s", "title": "t", "priority": 1, "verify": [], "status": "%s", "notes": ""}\n' "$1" "$2" > "tasks/$1.json"; }
printf '# Notes\n\n## Messages from the human\n\n## Decisions\n' > NOTES.md
task parser done; task cli todo; task docs todo
echo "agent 2" > current_tasks/cli.txt
git add -A; git commit -q -m start
! all_claimed || fail "an open task without a lock means there is work"
echo "agent 3" > current_tasks/docs.txt; git add -A; git commit -q -m "claim docs"
all_claimed || fail "every open task is locked: a session would find nothing to do"
printf '# Notes\n\n## Messages from the human\n\n### 2026-01-01 10:00 UTC · from the human\nUse SQLite.\n\n## Decisions\n' > NOTES.md
! all_claimed || fail "a new message from the human needs a session even when every task is claimed"
printf '# Notes\n\n## Messages from the human\n\n### 2026-01-01 10:00 UTC · from the human\nUse SQLite.\n(handled by agent 2: done)\n\n## Decisions\n' > NOTES.md
all_claimed || fail "a handled message is no reason for a session"
AGENT_ID=3; GIT_AUTHOR_NAME=demo/agent-3 git commit -q --amend --no-edit --reset-author
! all_claimed || fail "an agent's own lock is its unfinished task: it must get a session"
GIT_AUTHOR_NAME=agent-3 git commit -q --amend --no-edit --reset-author
! all_claimed || fail "a lock the agent committed under its name of before the upgrade is still its own"
GIT_AUTHOR_NAME=demo/agent-3 git commit -q --amend --no-edit --reset-author
AGENT_ID=1
all_claimed || fail "another agent's lock is still a reason to wait"
GIT_COMMITTER_DATE="$(date -d '7 hours ago' -R)" git commit -q --amend --no-edit
! all_claimed || fail "a lock older than six hours is stale: a session may take the task over"
task cli done; task docs done
! all_claimed || fail "with no open task, a session must check the definition of done"
rm -rf tasks
! all_claimed || fail "an older project without tasks/ must keep getting sessions"
cd "$T"
ok "no session starts while every open task is claimed and the human said nothing new"

# --- the project layout
mkdir -p "$T/lab/secrets"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/docker"; chmod +x "$T/docker"
LAB_DOCKER="$T/docker" "$T/lab/lab" new demo --spec "$SRC/templates/SPEC.example.md" --no-start >/dev/null 2>&1 || fail "lab new failed"
# The team's files are in the project's workspace; its code holds nothing of the lab.
V="$T/lab/projects/demo/workspace"
[ -z "$(git -C "$T/lab/projects/demo/view" ls-files)" ] || fail "lab new put files into the code: $(git -C "$T/lab/projects/demo/view" ls-files | head -n 3)"
[ -e "$V/notes/.gitkeep" ] || fail "a new project has no notes/ folder for the agents' own logs"
grep -qx 'NOTES.md merge=union' "$V/.gitattributes" || fail "NOTES.md is not merged by union"
! grep -q '^## Log' "$V/NOTES.md" || fail "the shared NOTES.md still has a log every agent appends to"

# Two agents add a line to the same section of NOTES.md, and each writes its own notes file.
git clone -q "$T/lab/projects/demo/workspace.git" -b main "$T/a1"
git clone -q "$T/lab/projects/demo/workspace.git" -b main "$T/a2"
for n in 1 2; do
  ( cd "$T/a$n"
    sed -i "s/^## Decisions\$/## Decisions\n- agent $n decided something/" NOTES.md
    echo "- agent $n did its task" >> "notes/agent-$n.md"
    mkdir -p tasks; echo "{\"id\": \"t$n\", \"status\": \"done\"}" > "tasks/t$n.json"
    git add -A; git commit -q -m "agent $n" )
done
git -C "$T/a1" push -q origin HEAD:main
git -C "$T/a2" pull -q --rebase origin main >/dev/null 2>&1 || fail "two agents adding to NOTES.md still conflict"
grep -q 'agent 1 decided' "$T/a2/NOTES.md" && grep -q 'agent 2 decided' "$T/a2/NOTES.md" || fail "the merge lost a line of NOTES.md"
! grep -q '^<<<<<<<\|^>>>>>>>' "$T/a2/NOTES.md" || fail "conflict markers in NOTES.md"
ok "agents finishing at the same time don't conflict: own task file, own notes, NOTES.md merged by union"

# --- what the agents are told
A="$V/.lab/AGENT_PROMPT.md"; I="$V/.lab/INIT_PROMPT.md"
grep -qi 'one session does one task' "$A" && grep -q "Don't claim another task" "$A" || fail "prompt: one task per session"
grep -q 'tasks/<task-id>.json' "$A" && grep -q 'tasks/<id>.json' "$I" || fail "prompt: one file per task"
! grep -q 'tasks\.json' "$A" "$I" || fail "prompt still mentions tasks.json"
grep -q 'tail -n 20 /tmp/test.out' "$A" && grep -qi 'never read a large file whole' "$A" || fail "prompt: keep tool output small"
grep -q 'Add a task only when the definition of done' "$A" && grep -q 'DONE.md' "$A" || fail "prompt: no scope creep"
grep -q 'git diff ORIG_HEAD HEAD -- NOTES.md' "$A" || fail "prompt: look for human messages at each pull"
grep -q 'notes/agent-N.md' "$A" || fail "prompt: per-agent notes"
ok "the prompts ask for one task per session, small output, no extra tasks, and a look for messages at each pull"

# The listing command of the prompt works on such task files.
cd "$T/a2"; printf '{"id": "b", "title": "second", "priority": 2, "status": "todo"}\n' > tasks/b.json
printf '{"id": "a", "title": "first", "priority": 1, "status": "todo"}\n' > tasks/a.json
got="$(jq -r 'select(.status != "done") | "\(.priority) \(.id): \(.title)"' tasks/*.json | sort -n | head -n 20)"
[ "$got" = $'1 a: first\n2 b: second' ] || fail "the task listing of the prompt gives: $got"
cd "$T"
ok "the task listing of the prompt shows open tasks by priority"

# --- what every session is told about git and tools, whatever the project's prompts say
facts="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^facts_lines() {$/,/^}$/p' "$SRC/worker/loop.sh")"
[[ "$facts" == *"tools_text()"* && "$facts" == *"facts_lines()"* ]] || fail "tools_text or facts_lines not found in worker/loop.sh"
eval "$facts"
grep -q '^\$(facts_lines)$' "$SRC/worker/loop.sh" || fail "the session header no longer carries the lines about git and tools"
got="$(AGENT_ID=2 PROJECT=demo LAB_TOOLS="ffmpeg" facts_lines)"
for want in 'your only remote' 'demo/agent-2 <agent-2@lab.local>' 'ends each `git commit` with `Assisted-by:` (the model):' '--no-verify' 'git commit --amend --no-edit' 'refuses force-pushes and branch deletions' 'no GitHub token and no `gh`' \
            'Debian packages added for this project: ffmpeg.' 'no Chromium, no Playwright' './lab tools demo add <package>'; do
  [[ "$got" == *"$want"* ]] || fail "a worker session is not told: $want"
done
[[ "$(AGENT_ID=2 PROJECT=demo LAB_TOOLS= facts_lines)" == *"added for this project: none."* ]] || fail "a project without tools of its own"
[[ "$(AGENT_ID=2 PROJECT=demo LAB_GIT_COAUTHOR="Ana Example <ana@example.invalid>" facts_lines)" == *'(the model) and the human as `Co-authored-by:`:'* ]] \
  || fail "a worker session is not told that the human is named as co-author"
[ "$(printf '%s\n' "$got" | wc -l)" = 2 ] && [ "${#got}" -lt 2000 ] || fail "the lines about git and tools grew: every session pays for them (${#got} characters)"
# The sentence about the image names what worker/Dockerfile installs, and nothing it doesn't.
for pkg in git jq ripgrep python3-pip python3-venv build-essential curl unzip; do
  grep -Eq "^ +.*\b$pkg\b" "$SRC/worker/Dockerfile" || fail "the agents are told about $pkg, which worker/Dockerfile no longer installs"
done
grep -q '^FROM node:22-bookworm$' "$SRC/worker/Dockerfile" || fail "the base image changed: bring tools_text in worker/loop.sh in step"
! grep -Eiq '^[^#]*(chromium|playwright|docker|[^a-z]gh[^a-z])' "$SRC/worker/Dockerfile" || fail "the image gained a browser, docker or gh: bring tools_text in worker/loop.sh in step"
grep -q "git config --global --replace-all safe.directory" "$SRC/worker/loop.sh" || fail "a chat home's .gitconfig grows at each start again"
ok "every worker session is told what its remote is, that GitHub is out of reach, and which tools it has"

# --- who a commit is by, and how its message ends
grep -q '^git config --global user.name "\$PROJECT/agent-\$AGENT_ID"$' "$SRC/worker/loop.sh" || fail "agents no longer commit under <project>/agent-N"
grep -q '^commit_hook 2>>' "$SRC/worker/loop.sh" && grep -q '^  commit_hook "\$WORK" 2>>' "$SRC/worker/loop.sh" \
  || fail "the loop no longer installs the commit hook, or not into a chat agent's lasting clone"
hook="$(sed -n '/^commit_hook() {$/,/^}$/p' "$SRC/worker/loop.sh")"
[ -n "$hook" ] || fail "commit_hook not found in worker/loop.sh"
eval "$hook"
(
  unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_CONFIG_GLOBAL
  export HOME="$T/hookhome" GIT_CONFIG_NOSYSTEM=1; mkdir -p "$HOME"
  git config --global user.name demo/agent-2; git config --global user.email agent-2@lab.local
  git config --global init.defaultBranch main
  msg() { git -C "$1" log -1 --format=%B; }
  git init -q "$T/kept"                                   # a clone from before the hook
  LAB_GIT_COAUTHOR="Ana Example <1+ana@users.noreply.example.invalid>" MODEL= commit_hook "$T/kept"
  cd "$T/kept"; echo 1 > f; git add f
  git commit -q -m "Add f" -m "Why it is added." -m "Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>
Claude-Session: https://claude.ai/code/session_x"
  [ "$(msg .)" = $'Add f\n\nWhy it is added.\n\nAssisted-by: Claude Fable 5.2\nCo-authored-by: Ana Example <1+ana@users.noreply.example.invalid>' ] \
    || fail "the model was not taken from Claude Code's own line, or that line and the session link stayed: $(msg .)"
  git commit -q --amend --no-edit; git commit -q --amend --no-edit
  [ "$(msg . | grep -c -e '^Assisted-by: ' -e '^Co-authored-by: ')" = 2 ] || fail "amending a commit repeats the lines: $(msg .)"
  git clone -q "$T/kept" "$T/fresh" 2>/dev/null           # a new clone gets the hook by itself
  cd "$T/fresh"; echo 2 > f; git commit -q -am "Change f"
  [ "$(msg .)" = $'Change f\n\nAssisted-by: Claude\nCo-authored-by: Ana Example <1+ana@users.noreply.example.invalid>' ] \
    || fail "a fresh clone has no hook, or a commit without Claude Code's line gets no Assisted-by: $(msg .)"
  git worktree add -q "$T/tree" -b side; cd "$T/tree"; echo 3 > f; git commit -q -am "In a worktree"
  [[ "$(msg .)" == *"Co-authored-by: Ana Example"* ]] || fail "a commit made in a worktree is not credited"
  [ -e "$T/fresh/.git/info/exclude" ] || [ ! -d /usr/share/git-core/templates ] || fail "a clone lost what git's own template gives it (info/exclude)"
  cd "$T/fresh"; git merge -q --no-ff --no-edit side      # a merge message comes without a last newline
  [ "$(git log -1 --format=%s)" = "Merge branch 'side'" ] && [[ "$(msg .)" == *$'\n\nAssisted-by: Claude\nCo-authored-by: Ana Example'* ]] \
    || fail "the lines were joined to a merge's subject: $(msg .)"
  echo 9 > f; before="$(git rev-parse HEAD)"
  GIT_EDITOR=true git commit -q -a -v >/dev/null 2>&1 || true   # an empty message, with the diff below the scissors
  [ "$(git rev-parse HEAD)" = "$before" ] || fail "a commit with an empty message went through, with the lines as its message"
  git checkout -q f
  echo 8 > g; git add g; git commit -q -m "Line without a model" -m "Co-Authored-By: Claude <noreply@anthropic.com>"
  LAB_GIT_COAUTHOR="Ana Example <1+ana@users.noreply.example.invalid>" MODEL=opus commit_hook "$T/fresh"
  echo 7 > g; git commit -q -am "Body kept" -m "Generated with [Claude Code] is a phrase this line only quotes." -m "Co-Authored-By: Claude <noreply@anthropic.com>"
  [[ "$(msg .)" == *"only quotes."*"Assisted-by: Claude (opus)"* ]] || fail "a body line was removed, or a line naming no model hides the container's model: $(msg .)"
  echo 6 > g; git commit -q -am "A rule in the body" -m "Before the rule
---
After it." -m "Assisted-by: is how such a line starts, says this sentence." -m "The body ends here."
  [ "$(git log -1 --format='%(trailers:only,unfold)' | grep -c -e '^Assisted-by: Claude (opus)$' -e '^Co-authored-by: Ana Example')" = 2 ] && [[ "$(msg .)" == *$'After it.\n\nAssisted-by: is how'*$'ends here.\n\nAssisted-by: Claude (opus)\n'* ]] \
    || fail "a --- line or a sentence about the line kept the lines from the end of the message: $(msg .)"
  git config core.commentChar ';'; echo 5 > g; before="$(git rev-parse HEAD)"
  GIT_EDITOR=true git commit -q -a -v >/dev/null 2>&1 || true
  [ "$(git rev-parse HEAD)" = "$before" ] || fail "with another comment character an empty message went through"
  git config --unset core.commentChar; git checkout -q g
  git -C "$T/kept" config core.hooksPath .husky; commit_hook "$T/kept" 2>"$T/hook.err"; git -C "$T/kept" config --unset core.hooksPath
  grep -q 'sets core.hooksPath' "$T/hook.err" || fail "a clone whose own hooks path keeps the lab's hook out is not reported"
  LAB_GIT_COAUTHOR= MODEL=opus commit_hook "$T/kept"      # the next start, without a co-author
  cd "$T/kept"; echo 4 > f; git commit -q -am "Later" -m "Assisted-by: someone else"
  [ "$(msg . | grep -c '^Assisted-by: ')" = 1 ] && ! msg . | grep -qi '^Co-authored-by' || fail "the hook was not replaced at the next start: $(msg .)"
  echo 5 > f; git commit -q -am "Fallback"
  [[ "$(msg .)" == *"Assisted-by: Claude (opus)" ]] || fail "without Claude Code's line the container's model is not named: $(msg .)"
  git init -q "$T/own"; printf '#!/bin/sh\nexit 0\n' > "$T/own/.git/hooks/commit-msg"
  commit_hook "$T/own" 2>"$T/hook.err"
  grep -q '^exit 0$' "$T/own/.git/hooks/commit-msg" && grep -q "hook of the project's own" "$T/hook.err" || fail "a project's own commit-msg hook was overwritten, or silently"
) || exit 1
cd "$T"
ok "commits are by <project>/agent-N and end with Assisted-by: <model> and, when set, the human as co-author"

# --- an idle agent notices a pause quickly
idle_fn="$(sed -n '/^idle() {$/,/^}$/p' "$SRC/worker/loop.sh")"
[ -n "$idle_fn" ] || fail "idle not found in worker/loop.sh"
eval "$idle_fn"
grep -q 'state "done" "DONE.md present"; idle 300' "$SRC/worker/loop.sh" || fail "a finished project's agents no longer idle in short steps"
CONTROL="$T/control"; mkdir -p "$CONTROL"; stopping=0; naps=0; slept=0
nap() { naps=$((naps + 1)); slept=$((slept + $1)); [ "$naps" != 3 ] || touch "$CONTROL/PAUSE"; }
idle 300
[ "$naps" = 3 ] && [ "$slept" = 60 ] || fail "a pause was not noticed within 20 s of idling: $naps naps, $slept s"
rm "$CONTROL/PAUSE"; naps=0; slept=0; idle 50
[ "$slept" = 50 ] || fail "idle 50 slept $slept s"
ok "an agent idling on a finished project notices a pause within 20 seconds"

echo "PASS $passed"
