#!/usr/bin/env bash
# Tests the two repositories of a project: the agents' workspace (outer) and the code
# (inner), "lab team" on a project that exists, "lab import", and that a project from
# before workspaces goes on as it was. Stub docker, real git. Run: tests/team.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n[pull]\n\trebase = true\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
(umask 077; echo "ANTHROPIC_API_KEY=test-key" > "$T/lab/secrets/worker.env")

cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) [[ "$*" != *"--label lab.auth="* ]] || touch "$CALLS.workers" ;;   # worker containers exist from "run" to "rm"
  rm) rm -f "$CALLS.workers" ;;
  ps) if [[ "$*" == *'{{.Names}}\t{{.Label "lab.agent"}}'* ]]; then [ ! -e "$CALLS.workers" ] || printf 'lab-demo-1\t1\n'   # "lab stop" asks for the workers by name
      elif [[ "$*" == "ps -aq "* ]] && [ -e "$CALLS.workers" ]; then echo abc123
      elif [[ "$*" == *"label=lab.auth"* ]] && [ -n "${STUB_WORKERS:-}" ]; then echo abc123; fi ;;
  inspect) exit 1 ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
. "$SRC/tests/origins.inc"
P="$T/lab/projects/demo"
tree() { git --git-dir "$1" ls-tree -r --name-only "$2"; }

# A repository that exists, as a project's code would.
git init -q "$T/src"; echo '# demo' > "$T/src/README.md"; echo 'print(1)' > "$T/src/app.py"
git -C "$T/src" add -A; git -C "$T/src" commit -q -m "first version"

# --- a chat-only project: the code is an unchanged copy, the agents get a workspace
: > "$CALLS"
lab chat demo --from "$T/src" >/dev/null 2>&1 || fail "lab chat --from failed"
# A chat agent alone has no shared repositories (tests/alone.sh). This project has them, as
# every project made by an earlier version does, and as one has after its first team.
[ ! -e "$P/upstream.git" ] && [ ! -e "$P/workspace.git" ] || fail "a chat-only project got shared repositories"
old_origins "$P"
: > "$CALLS"; lab chat demo >/dev/null 2>&1 || fail "lab chat on a project with shared repositories failed"
[ "$(git --git-dir "$P/upstream.git" rev-parse main)" = "$(git -C "$T/src" rev-parse HEAD)" ] || fail "the code is not an unchanged copy"
[ -d "$P/workspace.git" ] || fail "the project has no workspace repository"
ws="$(tree "$P/workspace.git" main)"
for f in CLAUDE.md .gitignore scripts/.gitkeep rules/.gitkeep .claude/scripts .claude/rules .claude/skills/.gitkeep .claude/agents/.gitkeep .planning/plans/.gitkeep .planning/STATE.md .planning/HEADLINE.md; do
  grep -qxF "$f" <<< "$ws" || fail "the workspace lacks $f: $ws"
done
for d in scripts rules; do   # ordinary folders, which .claude/ only links to
  [ "$(git --git-dir "$P/workspace.git" ls-tree main ".claude/$d" | cut -d' ' -f1)" = 120000 ] || fail ".claude/$d is not a link"
  [ "$(git --git-dir "$P/workspace.git" show "main:.claude/$d")" = "../$d" ] || fail ".claude/$d does not lead to the workspace's $d/"
done
! grep -q '^\.agent/' <<< "$ws" || fail "a new workspace still has links that lead into .claude/: $ws"
git --git-dir "$P/workspace.git" show main:.gitignore | grep -qx '/repo/' || fail "the workspace does not ignore the code inside it"
git --git-dir "$P/workspace.git" show main:CLAUDE.md | grep -q '^# Workspace of demo$' || fail "the workspace's CLAUDE.md does not name the project"
! grep -q '\.lab\|SPEC.md' <<< "$ws" || fail "a chat-only project got a worker team's files: $ws"
[ "$(cat "$P/workspace.git/HEAD")" = 'ref: refs/heads/lab-unused' ] || fail "the workspace's HEAD is not parked: agents could not push main"
rules() { echo "$(git --git-dir "$1" config receive.denyNonFastForwards) $(git --git-dir "$1" config receive.denyDeletes)"; }
[ "$(rules "$P/workspace.git")" = "false false" ] && [ "$(rules "$P/upstream.git")" = "false false" ] \
  || fail "a chat agent alone in its project is refused something by its repositories: $(rules "$P/workspace.git") / $(rules "$P/upstream.git")"
[ ! -e "$P/upstream.git/hooks/pre-receive" ] || fail "the code repository has a hook that can refuse a push"
run="$(grep '^run ' "$CALLS")"
[[ "$run" == *"$P/workspace.git:/outer:ro"* && "$run" == *"$P/workspace.git/objects:/outer/objects"* && "$run" == *"$P/workspace.git/refs:/outer/refs"* ]] \
  || fail "the chat container does not get the workspace, or gets all of it writable: $run"
[[ "$run" == *"$P/upstream.git:/upstream:ro"* ]] || fail "the chat container lost the code repository: $run"
ok "a project has two repositories: the code, an unchanged copy, and a workspace for its agents with CLAUDE.md, scripts/, rules/, .claude/ and .planning/"

# --- lab team: a worker team beside the chat agent
: > "$CALLS"
out="$(lab team demo --spec "$SRC/templates/SPEC.example.md" --agents 2 --roles builder,tester 2>&1)" || fail "lab team failed: $out"
[[ "$out" == *"branch 'team'"* && "$out" == *"the branch team of the remote that is /upstream"* ]] || fail "lab team does not say where the team's code goes and how it is led: $out"
grep -qx 'AGENTS=2' "$P/project.env" && grep -qx 'BRANCH=team' "$P/project.env" && grep -qx 'ROLES=builder,tester' "$P/project.env" || fail "the team is not recorded: $(cat "$P/project.env")"
grep -q '^CHAT_MODEL=' "$P/project.env" || fail "lab team forgot the project's chat agent"
[ "$(git --git-dir "$P/upstream.git" rev-parse team)" = "$(git --git-dir "$P/upstream.git" rev-parse main)" ] || fail "the team's branch does not start at main"
[ "$(tree "$P/upstream.git" main)" = $'README.md\napp.py' ] || fail "lab team changed the code: $(tree "$P/upstream.git" main)"
[ "$(rules "$P/workspace.git")" = "true true" ] && [ "$(rules "$P/upstream.git")" = "true true" ] \
  || fail "repositories shared with a worker team take force-pushes or deletions: $(rules "$P/workspace.git") / $(rules "$P/upstream.git")"
ws="$(tree "$P/workspace.git" main)"
for f in SPEC.md NOTES.md .lab/AGENT_PROMPT.md .lab/INIT_PROMPT.md .lab/branch current_tasks/.gitkeep notes/.gitkeep; do
  grep -qxF "$f" <<< "$ws" || fail "the team's $f is not in the workspace: $ws"
done
[ "$(git --git-dir "$P/workspace.git" show main:.lab/branch)" = team ] || fail "the workspace does not name the team's branch"
runs="$(grep '^run ' "$CALLS")"
[ "$(grep -c -- '--name lab-demo-[12] ' <<< "$runs")" = 2 ] || fail "expected two worker containers: $runs"
w="$(grep -- '--name lab-demo-1 ' <<< "$runs")"
[[ "$w" == *"-e BRANCH=team"* && "$w" == *"$P/workspace.git:/outer:ro"* && "$w" == *"$P/workspace.git/refs:/outer/refs"* ]] || fail "a worker is not given the branch and the workspace: $w"
A="$(git --git-dir "$P/workspace.git" show main:.lab/AGENT_PROMPT.md)"; I="$(git --git-dir "$P/workspace.git" show main:.lab/INIT_PROMPT.md)"
for want in 'Two repositories' 'git -C repo push origin HEAD:<branch>' '(cd repo && ./test.sh --fast)' 'git push origin HEAD:main' 'Never put a workspace file into `repo/`'; do
  [[ "$A" == *"$want"* ]] || fail "the team's prompt does not say: $want"
done
[[ "$I" == *'repo/test.sh'* && "$I" == *'.lab/bootstrapped'* && "$I" == *'git push origin HEAD:<branch>'* ]] || fail "the bootstrap prompt does not put the code in repo/ and the marker in the workspace"
if out="$(STUB_WORKERS=1 lab team demo --spec "$SRC/templates/SPEC.example.md" 2>&1)"; then fail "a second team was started over a running one"; fi
[[ "$out" == *"./lab stop demo"* ]] || fail "lab team over a running team does not say what to do: $out"
if lab team nosuch --spec "$SRC/templates/SPEC.example.md" >/dev/null 2>&1; then fail "lab team made up a project"; fi
if out="$(lab new demo --spec "$SRC/templates/SPEC.example.md" 2>&1)"; then fail "lab new replaced a project"; fi
[[ "$out" == *"./lab team demo"* ]] || fail "lab new on an existing project does not point to lab team: $out"
ok "lab team gives an existing project a worker team: board in the workspace, code on the branch team, main untouched"

# --- what a worker session starts from, and what it pushes where
fns="$(sed -n -e '/^fresh_clones() {$/,/^}$/p' -e '/^kept_clones() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^late_remote() {$/,/^}$/p' -e '/^move_memory() {$/,/^}$/p' -e '/^trust_dir() {/,/^}$/p' \
  -e '/^pending_messages() {$/,/^}$/p' -e '/^all_claimed() {$/,/^}$/p' "$SRC/worker/loop.sh")"
for f in fresh_clones kept_clones move_memory trust_dir all_claimed; do [[ "$fns" == *"$f() {"* ]] || fail "$f not found in worker/loop.sh"; done
eval "$fns"
lab_all() { local t; lab_notes; for t in $(lab_topic list); do lab_topic "$t"; done; }   # all an agent is told: the block, and the skills it names
grep -q '^if \[ -d "\$OUTER" \] || { \[ "\${MODE:-}" = chat \] && \[ -d /work/.git \]; }; then ROOT=/work; else ROOT="\$WORK"; fi$' "$SRC/worker/loop.sh" || fail "sessions no longer start in the workspace when the project has one"
grep -q '^  cd "\$ROOT" || continue$' "$SRC/worker/loop.sh" && grep -q '^  trust_dir "\$ROOT"' "$SRC/worker/loop.sh" || fail "a worker session does not start in a trusted workspace: its CLAUDE.md would not be read"
worker() { # worker <n>: fresh clones for agent n, as its loop makes them
  ROOT="$T/w$1"; WORK="$ROOT/repo"; OUTER="$P/workspace.git"; UPSTREAM="$P/upstream.git"; BRANCH=team
  mkdir -p "$ROOT"; echo stale > "$ROOT/left-over"; mkdir -p "$ROOT/.old"
  fresh_clones 2>"$T/clone.err" || fail "fresh clones failed: $(cat "$T/clone.err")"
  cd "$ROOT"
}
worker 1
[ -f SPEC.md ] && [ -f repo/app.py ] && [ ! -e left-over ] && [ ! -e .old ] || fail "a worker's folder is not the workspace with the code in repo/: $(ls -A)"
[ "$(git -C repo symbolic-ref --short HEAD)" = team ] && [ "$(git symbolic-ref --short HEAD)" = main ] || fail "the code is not on the team's branch, or the workspace not on main"
[ -z "$(git status --porcelain)" ] || fail "the code shows up as a change in the workspace: $(git status --porcelain)"
[ -L .claude/scripts ] && [ -d .claude/scripts ] && [ -d scripts ] && [ ! -L scripts ] || fail "a worker's .claude/scripts is not a link to the workspace's scripts/"
# Agent 1 bootstraps: code to the branch, the board to the workspace.
printf '#!/bin/sh\nexit 0\n' > repo/test.sh; chmod +x repo/test.sh
git -C repo add -A; git -C repo commit -q -m bootstrap; git -C repo push -q origin HEAD:team
task() { printf '{"id": "%s", "title": "t", "priority": 1, "verify": [], "status": "%s", "notes": ""}\n' "$1" "$2" > "tasks/$1.json"; }
task parser todo; task cli todo; touch .lab/bootstrapped
git add -A; git commit -q -m bootstrap; git push -q origin HEAD:main
# Two agents claim the same task: the push to the workspace decides.
worker 2; echo "agent 2" > current_tasks/parser.txt; git add -A; GIT_AUTHOR_NAME=demo/agent-2 git commit -q -m "claim parser (agent 2)"
worker 3; echo "agent 3" > current_tasks/parser.txt; git add -A; GIT_AUTHOR_NAME=demo/agent-3 git commit -q -m "claim parser (agent 3)"
git push -q origin HEAD:main
if git -C "$T/w2" push -q origin HEAD:main 2>/dev/null; then fail "two agents claimed the same task: the second push went through"; fi
cd "$T/w3"; echo "agent 3" > current_tasks/cli.txt; git add -A; GIT_AUTHOR_NAME=demo/agent-3 git commit -q -m "claim cli (agent 3)"; git push -q origin HEAD:main
worker 2; AGENT_ID=2
all_claimed || fail "every open task is locked by another agent: a session of agent 2 would find nothing to do"
AGENT_ID=3; ! all_claimed || fail "agent 3 holds a lock of its own: it must get a session"
cd "$T/w2/repo"; echo 'print(2)' > app.py; git commit -q -am "the parser"; git push -q origin HEAD:team || fail "a worker cannot push code to the team's branch"
# What the others build on stays: while the team is there, no force-push and no deletion.
git commit -q --amend -m "the parser, said otherwise"
if git push -q --force origin HEAD:team 2>/dev/null; then fail "a branch shared with a worker team took a force-push"; fi
if git push -q origin :team 2>/dev/null; then fail "a branch shared with a worker team was deleted"; fi
cd "$T"
[ "$(tree "$P/upstream.git" main)" = $'README.md\napp.py' ] || fail "the team's work reached main by itself"
ok "a worker stands in the workspace with the code in repo/: claims are decided by the push to the workspace, code goes to the team's branch, and what is pushed there stays"

# --- the lab reads and writes the team's state in the workspace
st="$(lab status demo 2>&1)"
[[ "$st" == *"tasks 0/2"* ]] || fail "status does not read the tasks from the workspace: $st"
[[ "$st" == *"3 commits on team"* ]] || fail "status does not count the team's commits on its branch: $st"
[[ "$st" == *"working on: cli, parser"* ]] || fail "status does not show the locks: $st"
before="$(git --git-dir "$P/upstream.git" rev-parse main)"
lab steer demo "Use SQLite." >/dev/null 2>&1 || fail "lab steer failed"
git --git-dir "$P/workspace.git" show main:NOTES.md | grep -q 'Use SQLite.' || fail "the message is not in the workspace's NOTES.md"
[ "$(git --git-dir "$P/upstream.git" rev-parse main)" = "$before" ] || fail "lab steer committed to the code"
[[ "$(lab status demo 2>&1)" == *"1 message"* ]] || fail "status does not count the waiting message: $(lab status demo 2>&1)"
lab stop demo >/dev/null 2>&1 || fail "lab stop failed"
[ "$(tree "$P/workspace.git" main | grep '^current_tasks/')" = current_tasks/.gitkeep ] || fail "lab stop left task locks in the workspace"
[ "$(git --git-dir "$P/upstream.git" rev-parse main)" = "$before" ] || fail "lab stop committed to the code"
out="$(lab view demo 2>&1)" || fail "lab view failed: $out"
[[ "$out" == *"projects/demo/view/"* && "$out" == *"projects/demo/workspace/"* && "$out" == *"branch team, 2 commit(s) ahead of main"* ]] || fail "lab view does not show both sides and the team's branch: $out"
[ -f "$P/workspace/SPEC.md" ] && [ -f "$P/view/app.py" ] && [ ! -e "$P/view/SPEC.md" ] || fail "the two views are not the workspace and the code"
ok "status, steer, stop and view follow the team's state into the workspace and leave the code alone"

# --- the chat agent leads: it sees the team's commits and merges them, with nothing carried
git clone -q -b main "$P/upstream.git" "$T/lead"
[ "$(git -C "$T/lead" log --oneline main..origin/team | wc -l)" = 2 ] || fail "the chat agent's clone does not show the team's commits"
git -C "$T/lead" merge -q --no-edit origin/team; git -C "$T/lead" push -q origin HEAD:main || fail "the chat agent cannot merge the team's branch into main"
[ "$(git --git-dir "$P/upstream.git" show main:app.py)" = 'print(2)' ] || fail "the merge did not bring the team's code to main"
ROOT="$T/chat"; WORK="$ROOT/repo"; OUTER="$P/workspace.git"; UPSTREAM="$P/upstream.git"
mkdir -p "$ROOT"; kept_clones 2>"$T/clone.err" || fail "a chat agent's clones failed: $(cat "$T/clone.err")"
[ -f "$ROOT/CLAUDE.md" ] && [ -f "$WORK/app.py" ] && [ "$(git -C "$WORK" symbolic-ref --short HEAD)" = main ] && [ -z "$(git -C "$ROOT" status --porcelain)" ] \
  || fail "a chat agent does not stand in the workspace with the code's main in repo/"
[ "$(git -C "$ROOT" rev-parse --abbrev-ref '@{u}')" = origin/main ] || fail "the chat agent's workspace does not follow origin/main"
echo kept > "$WORK/draft"; kept_clones; [ -f "$WORK/draft" ] || fail "a restart replaced the chat agent's clones"
mkdir -p "$ROOT/.trees/side"; echo x > "$ROOT/.trees/side/f"; kept_clones
[ -z "$(git -C "$ROOT" status --porcelain)" ] && [ "$(grep -cx '/.trees/' "$ROOT/.git/info/exclude")" = 1 ] || fail "trees kept under /work/.trees show up as changes of the workspace: $(git -C "$ROOT" status --porcelain)"
rm -rf "$ROOT/.trees"
rm -rf "$ROOT/.git"; kept_clones 2>/dev/null; [ -f "$WORK/draft" ] && [ -f "$ROOT/SPEC.md" ] || fail "the workspace is not fetched around a clone of the code that is there already"
HOME="$T/home"; mkdir -p "$HOME/.claude/projects/-work-repo/memory"; echo fact > "$HOME/.claude/projects/-work-repo/memory/MEMORY.md"
ROOT=/work WORK=/work/repo move_memory
[ "$(cat "$HOME/.claude/projects/-work/memory/MEMORY.md")" = fact ] || fail "the chat agent's memory did not follow it into the workspace"
echo newer > "$HOME/.claude/projects/-work/memory/MEMORY.md"; ROOT=/work WORK=/work/repo move_memory
[ "$(cat "$HOME/.claude/projects/-work/memory/MEMORY.md")" = newer ] || fail "the memory was copied a second time, over what the agent wrote since"
trust_dir /work; trust_dir /work
[ "$(jq -r '.projects["/work"].hasTrustDialogAccepted' "$HOME/.claude.json")" = true ] || fail "the workspace is not trusted: Claude Code would not read its CLAUDE.md"
notes="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' "$SRC/worker/loop.sh")"; eval "$notes"
got="$(PROJECT=demo ROOT=/work LAB_TOOLS= lab_all)"
for want in '`/work` is the **workspace**' '`/work/repo` is the **code**' 'projects/demo/workspace.git' './lab team demo --spec FILE' '/work/.lab/branch' 'git -C /work/repo log main..origin/team' \
            '· from the lead' 'whatever is in it gets published with it' 'start subagents of your own with the Agent tool' '`.claude/agents/`' 'Scripts go in `/work/scripts` and rules in `/work/rules`' 'Never write through `.agent/`' 'A worker team is optional' 'git -C /work/repo status' 'in both repositories'; do
  [[ "$got" == *"$want"* ]] || fail "a chat agent with a workspace is not told: $want"
done
[[ "$(PROJECT=demo ROOT=/work/repo LAB_TOOLS= lab_all)" != *workspace* ]] || fail "a chat agent without a workspace is told about one"
facts="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^facts_lines() {$/,/^}$/p' "$SRC/worker/loop.sh")"; eval "$facts"
got="$(AGENT_ID=2 PROJECT=demo ROOT=/work BRANCH=team LAB_TOOLS= facts_lines)"
[[ "$got" == *'the code in `/work/repo` (branch `team`)'* && "$got" == *'never one in the other'* ]] || fail "a worker is not told about its two repositories: $got"
[ "$(printf '%s\n' "$got" | wc -l)" = 2 ] || fail "the lines about git and tools grew"
ok "the chat agent leads the team from its own clones: it fetches and merges the team's branch, and starts in a trusted workspace with its memory"

# --- a second team: the first one's board is kept aside
: > "$CALLS"
printf '# Second job\n' > "$T/spec2.md"
lab team demo --spec "$T/spec2.md" --agents 1 --no-start >/dev/null 2>&1 || fail "a second lab team failed"
ws="$(tree "$P/workspace.git" main)"
[ "$(git --git-dir "$P/workspace.git" show main:SPEC.md)" = '# Second job' ] || fail "the second team did not get its spec"
grep -q '^\.planning/teams/[0-9-]*/SPEC.md$' <<< "$ws" && grep -q '^\.planning/teams/[0-9-]*/tasks/parser.json$' <<< "$ws" || fail "the first team's board was not kept aside: $ws"
! grep -q '^tasks/parser.json$\|^\.lab/bootstrapped$' <<< "$ws" || fail "the second team inherited the first one's tasks or its bootstrap marker"
[ "$(git --git-dir "$P/upstream.git" log --oneline team | wc -l)" = 3 ] || fail "the team's branch was moved or rewritten by the second lab team"
! grep -q '^run ' "$CALLS" || fail "--no-start started containers"
ok "a later team starts on a fresh board; the earlier one's is kept under .planning/teams/"

# --- the chat agent owns its git: alone in the project, nothing refuses its pushes
lab stop demo >/dev/null 2>&1 || fail "lab stop failed"
[ "$(rules "$P/workspace.git")" = "false false" ] && [ "$(rules "$P/upstream.git")" = "false false" ] || fail "the repositories still refuse force-pushes after the team was stopped"
git clone -q -b main "$P/upstream.git" "$T/own"; cd "$T/own"
git checkout -q -b idea; echo 'print(3)' > app.py; git commit -q -am "an idea"; git push -q origin idea || fail "the chat agent cannot push a branch of its own"
git commit -q --amend -m "the idea, said better"; git push -q --force origin idea || fail "the chat agent cannot rewrite a branch of its own"
git push -q origin :idea || fail "the chat agent cannot remove a branch of its own"
mkdir .lab; touch .lab/x; git add -A; git commit -q -m "what it decides"; git push -q origin HEAD:main || fail "the lab still refuses a push to main"
git reset -q --hard HEAD~1; git push -q --force origin HEAD:main || fail "the chat agent cannot take a commit back from main"
cd "$T"
STUB_WORKERS=1 lab chat demo >/dev/null 2>&1 || fail "lab chat beside a team failed"
[ "$(rules "$P/upstream.git")" = "true true" ] || fail "a chat container started beside a worker team opened the repositories to force-pushes"
lab chat demo >/dev/null 2>&1; [ "$(rules "$P/upstream.git")" = "false false" ] || fail "the rules do not follow the team going away"
ok "alone in its project the chat agent branches, rewrites, deletes and pushes to main unrefused; with a worker team the repositories keep what is pushed"

# --- lab new: the same layout, the team commits to main
lab new fresh --spec "$SRC/templates/SPEC.example.md" --agents 1 --no-start >/dev/null 2>&1 || fail "lab new failed"
F="$T/lab/projects/fresh"
[ -z "$(tree "$F/upstream.git" main)" ] || fail "lab new put files into the code: $(tree "$F/upstream.git" main)"
grep -qx 'BRANCH=main' "$F/project.env" && [ "$(git --git-dir "$F/workspace.git" show main:.lab/branch)" = main ] || fail "the team of a new project does not commit to main"
tree "$F/workspace.git" main | grep -qx SPEC.md || fail "lab new did not put the spec into the workspace"
[[ "$(lab status fresh 2>&1)" == *"bootstrapping"* ]] || fail "status of a new project: $(lab status fresh 2>&1)"
# --from a project's own repository, whose HEAD is parked: main is copied, not nothing.
lab new copy --spec "$SRC/templates/SPEC.example.md" --from "$P/upstream.git" --no-start >/dev/null 2>&1 || fail "lab new --from a project's upstream.git failed"
[ "$(git --git-dir "$T/lab/projects/copy/upstream.git" rev-parse main)" = "$(git --git-dir "$P/upstream.git" rev-parse main)" ] || fail "--from a project's upstream.git did not copy its main"
[ "$(tree "$T/lab/projects/copy/upstream.git" main)" = "$(tree "$P/upstream.git" main)" ] || fail "--from added files to the copy"
git init -q --bare "$T/empty.git"
if out="$(lab new hollow --spec "$SRC/templates/SPEC.example.md" --from "$T/empty.git" 2>&1)"; then fail "a project was made from a repository without commits"; fi
[[ "$out" == *"nothing to copy"* ]] && [ ! -e "$T/lab/projects/hollow" ] || fail "an empty source is not refused cleanly: $out"
ok "lab new adds nothing to the code either, copies main from a parked repository and refuses an empty one"

# --- lab import: another project's main, as a branch here
out="$(lab import demo copy 2>&1)" || fail "lab import failed: $out"
[ "$(git --git-dir "$P/upstream.git" rev-parse from-copy)" = "$(git --git-dir "$T/lab/projects/copy/upstream.git" rev-parse main)" ] || fail "the other project's main is not the branch from-copy"
[[ "$out" == *"the branch from-copy of the remote that is /upstream"* ]] || fail "lab import does not say where the chat agent finds it: $out"
git -C "$T/lead" fetch -q origin; git -C "$T/lead" rev-parse -q --verify origin/from-copy >/dev/null || fail "the chat agent's clone does not see the imported branch"
git clone -q -b main "$T/lab/projects/copy/upstream.git" "$T/c"; echo more > "$T/c/more.txt"; git -C "$T/c" add -A; git -C "$T/c" commit -q -m more; git -C "$T/c" push -q origin HEAD:main
lab import demo copy >/dev/null 2>&1 || fail "a second import, after the other project went on, failed"
[ "$(git --git-dir "$P/upstream.git" rev-parse from-copy)" = "$(git -C "$T/c" rev-parse HEAD)" ] || fail "a second import did not bring the newer commits"
if lab import demo demo >/dev/null 2>&1; then fail "a project was imported into itself"; fi
if lab import demo nosuch >/dev/null 2>&1; then fail "an unknown project was imported"; fi
ok "lab import brings another project's main in as the branch from-<other>, again when it moved on"

# --- a project from before workspaces goes on as it was
O="$T/lab/projects/old"; mkdir -p "$O/logs" "$O/control"
git init -q --bare "$O/upstream.git"; echo 'ref: refs/heads/lab-unused' > "$O/upstream.git/HEAD"
git init -q "$T/oldseed"; cd "$T/oldseed"
mkdir -p .lab current_tasks tasks; touch .lab/bootstrapped; cp "$SRC/templates/NOTES.md" NOTES.md; echo spec > SPEC.md
task one done; task two todo; echo "agent 1" > current_tasks/two.txt
git add -A; git commit -q -m "old layout"; git push -q "$O/upstream.git" HEAD:refs/heads/main; cd "$T"
printf 'AGENTS=1\nROLES=\nMODEL=\nCREATED=1\n' > "$O/project.env"
[[ "$(lab status old 2>&1)" == *"tasks 1/2"* ]] || fail "status no longer reads a team's state from the code of an older project: $(lab status old 2>&1)"
lab steer old "Still here." >/dev/null 2>&1 || fail "lab steer on an older project failed"
git --git-dir "$O/upstream.git" show main:NOTES.md | grep -q 'Still here.' || fail "the message for an older project's team is not in its code's NOTES.md"
: > "$CALLS"
lab start old >/dev/null 2>&1 || fail "lab start on an older project failed"
run="$(grep '^run ' "$CALLS")"
[[ "$run" != *"/outer"* && "$run" == *"-e BRANCH=main"* ]] || fail "an older project's worker was given a workspace: $run"
[ ! -e "$O/upstream.git/hooks/pre-receive" ] || fail "an older project's main was closed to its own team's files"
lab stop old >/dev/null 2>&1 || fail "lab stop on an older project failed"
[ -z "$(tree "$O/upstream.git" main | grep '^current_tasks/')" ] || fail "lab stop left an older project's locks"
if out="$(lab team old --spec "$SRC/templates/SPEC.example.md" 2>&1)"; then fail "a second team was added to a project that keeps its team's files in the code"; fi
[[ "$out" == *"before workspaces"* ]] || fail "lab team on an older project does not explain: $out"
: > "$CALLS"
lab chat old >/dev/null 2>&1 || fail "lab chat on an older project failed"
[ ! -e "$O/workspace.git" ] && [[ "$(grep '^run ' "$CALLS")" != *"/outer"* ]] || fail "an older worker-team project was given a workspace by its chat agent"
# An older chat-only project, whose code is clean, gets its workspace with its next chat container.
C2="$T/lab/projects/plain"; mkdir -p "$C2/logs" "$C2/control"
git init -q --bare "$C2/upstream.git"; echo 'ref: refs/heads/lab-unused' > "$C2/upstream.git/HEAD"
git -C "$T/src" push -q "$C2/upstream.git" HEAD:refs/heads/main
printf 'AGENTS=0\nROLES=\nMODEL=\nCREATED=1\n' > "$C2/project.env"
# The guard that earlier versions put on the code's main goes with the next container.
mkdir -p "$C2/upstream.git/hooks"; printf '#!/bin/sh\n# Agent Lab: the main branch is the delivered code (written by ./lab, see guard_main).\nexit 1\n' > "$C2/upstream.git/hooks/pre-receive"; chmod 755 "$C2/upstream.git/hooks/pre-receive"
: > "$CALLS"
out="$(lab chat plain 2>&1)" || fail "lab chat on an older chat-only project failed: $out"
[ -d "$C2/workspace.git" ] && [[ "$(grep '^run ' "$CALLS")" == *"$C2/workspace.git:/outer:ro"* ]] && [[ "$out" == *"now has a workspace"* ]] \
  || fail "an older chat-only project did not get a workspace with its next chat container: $out"
[ ! -e "$C2/upstream.git/hooks/pre-receive" ] || fail "the guard of earlier versions is still on the code's main"
ok "a project from before workspaces keeps its layout and its team; a chat-only one gets a workspace with its next chat container, and loses the guard on its main"

echo "PASS $passed"
