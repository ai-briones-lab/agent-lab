#!/usr/bin/env bash
# Tests several repositories in one project: "./lab repo" (a further repository with a key
# of its own, kept by the agent in /work/repos/<REPO>), what the chat container tells of
# each in its status file, what "./lab status" and the dashboard make of that, and what the
# agent is told, the shared data folder included. Stub docker, real git and ssh-keygen.
# Run: tests/repo.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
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
L="$T/lab"; P="$L/projects/demo"; K="$L/secrets/keys/demo"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
NOW="$(date +%s)"

# --- the command: a further repository is a key of its own and a folder named after it
out="$(lab repo demo 2>&1)" || fail "lab repo failed: $out"
[[ "$out" == *"repo  "*"(the code)"* && "$out" == *"one repository, its code"*"./lab repo demo add OWNER/REPO"* ]] || fail "a project with one repository is not listed as such: $out"
out="$(lab repo demo add Acme/api 2>&1)" || fail "lab repo add failed: $out"
[[ "$out" == *"made a deploy key for demo"* && "$out" == *"ssh-ed25519 "* && "$out" == *"/work/repos/api"*"/work/data"* ]] \
  || fail "adding a repository does not make its key and say where the agent keeps it: $out"
grep -qxF "push Acme/api" "$K/repos" && [ -s "$K/Acme.api" ] && [ -s "$K/pub/Acme.api" ] || fail "the further repository has no key of its own"
[[ "$out" != *"$(sed -n 2p "$K/Acme.api")"* ]] || fail "a private key was printed"
lab repo demo add Acme/web >/dev/null 2>&1 || fail "a second further repository was refused"
out="$(lab repo demo 2>&1)"
[[ "$out" == *"repos/api  Acme/api"*"repos/web  Acme/web"*"./lab status demo"* && "$out" != *"one repository"* ]] || fail "the further repositories are not listed with their folders: $out"
if out="$(lab repo demo add Other/api 2>&1)"; then fail "two repositories were given one folder"; fi
[[ "$out" == *"/work/repos/api"*"two names"* ]] && ! grep -q "Other/api" "$K/repos" || fail "a second repository of the same name is not refused with the reason: $out"
for bad in "add" "add git@github.com:Acme/x.git" "add Acme/x --force" "rm" "rm Acme/api extra" "clone Acme/x"; do
  # shellcheck disable=SC2086
  if lab repo demo $bad >/dev/null 2>&1; then fail "lab repo demo $bad was taken"; fi
done
if lab repo nosuch >/dev/null 2>&1; then fail "a project that does not exist has repositories"; fi
before="$(cat "$K/Acme.api")"; lab repo demo add Acme/api >/dev/null 2>&1 || fail "adding a repository again failed"
[ "$(cat "$K/Acme.api")" = "$before" ] && [ "$(grep -c 'Acme/api' "$K/repos")" = 1 ] || fail "adding a repository again made a new key or a second line"
ok "lab repo adds further repositories to a project, each with a key and a folder of its own, and lists them"

out="$(lab repo demo rm Acme/web 2>&1)" || fail "lab repo rm failed: $out"
[[ "$out" == *"no longer has a key for Acme/web"*"/work/repos/web stays"*"github.com/Acme/web/settings/keys"* ]] || fail "removing does not say what goes and what stays: $out"
! grep -q "Acme/web" "$K/repos" && [ ! -e "$K/Acme.web" ] && [ ! -e "$K/pub/Acme.web" ] && [ -s "$K/Acme.api" ] || fail "removing a repository did not remove its key, or took another's"
if lab repo demo rm Acme/web >/dev/null 2>&1; then fail "a repository the project does not have was removed"; fi
lab key demo --repo Acme/demo >/dev/null 2>&1 || fail "lab key failed"
if out="$(lab repo demo rm Acme/demo 2>&1)"; then fail "the code's own repository was removed as a further one"; fi
[[ "$out" == *"code's own repository stays"* ]] && grep -qxF "write Acme/demo" "$K/repos" || fail "the code's repository is not kept: $out"
[[ "$(lab repo demo 2>&1)" == *"repo  Acme/demo  (the code)"*"repos/api  Acme/api"* ]] || fail "the list does not name the code's repository first"
ok "lab repo rm takes a further repository's key away and nothing else, never the code's"

# --- the container's side: the status file tells every repository in /work/repos
fns="$(sed -n '/^  write_status() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"write_status() {"* ]] || fail "write_status not found in worker/loop.sh"
eval "$fns"
lab_all() { local t; lab_notes; for t in $(lab_topic list); do lab_topic "$t"; done; }   # all an agent is told: the block, and the skills it names
W="$T/work"; H="$T/home"; mkdir -p "$H" "$T/logs" "$W/repos/notes" "$W/data"
git clone -q -b main "$P/work/repo" "$W/repo"
git init -q --bare "$T/api.git"; git clone -q "$T/api.git" "$W/repos/api" 2>/dev/null
( cd "$W/repos/api"; echo a > a; git add a; git commit -q -m "Serve the catalogue"; git push -q -u origin main
  echo b > b; git add b; git commit -q -m "Read the shared database"; echo c > c; echo d >> a )
git init -q "$W/repos/fresh"; echo x > "$W/repos/notes/x.txt"; echo db > "$W/data/shared.sqlite"
box() { ( set +e +o pipefail; HOME="$H" LOGS="$T/logs" WORK="$W/repo" ROOT="$W" PROJECT=demo "$@" ); }   # the loop runs without -e
box write_status || fail "write_status failed"
F="$T/logs/status.json"
[ "$(jq -c '[.repos[] | .name]' "$F")" = '["api","fresh"]' ] || fail "the file does not name exactly the repositories in /work/repos: $(jq -c .repos "$F")"
[ "$(jq -c '.repos[0] | [.branch, .commit_count, .unpushed, .dirty, .commits[0].subject, (.commits | length)]' "$F")" = '["main",2,1,2,"Read the shared database",2]' ] \
  || fail "a further repository is not told with its branch, commits, unpushed and uncommitted work: $(jq -c '.repos[0]' "$F")"
[ "$(jq -c '.repos[1] | [.branch, .commit_count, .unpushed, .dirty, .commits]' "$F")" = '["main",null,null,0,[]]' ] || fail "an empty repository is not told as such: $(jq -c '.repos[1]' "$F")"
[ "$(jq -c '[.branch, .commit_count, .dirty, (.commits | length)]' "$F")" = '["main",1,0,1]' ] || fail "the code's repository is no longer told as before: $(cat "$F")"
echo e > "$W/repo/e"; box write_status; [ "$(jq -c '.dirty' "$F")" = 1 ] || fail "files not committed in the code are not counted"
( set +e +o pipefail; HOME="$H" LOGS="$T/logs" WORK="$W/repos/api" ROOT="$W/repos/api" PROJECT=demo write_status )
[ "$(jq -c '.repos' "$F")" = '[]' ] || fail "a project of the older layout, without a workspace, is given further repositories"
box write_status
ok "a chat container tells each repository of /work/repos in its status file: branch, commits, what is not pushed, what is not committed"

# --- the lab's side: ./lab status and the dashboard show one line per repository
mkdir -p "$P/logs/chat"; cp "$F" "$P/logs/chat/status.json"
out="$(lab status demo 2>&1)" || fail "lab status failed: $out"
[[ "$out" == *"not pushed in api"* ]] || fail "status does not say on the agent's line which repository has commits not pushed: $out"
[[ "$out" == *"  repo         main · 1 commit · last "*" · 1 file not committed"* ]] || fail "status does not show the code beside the further repositories: $out"
[[ "$out" == *"  repos/api    main · 2 commits · last "*" ago · 1 not pushed · 2 files not committed"*"Read the shared database"*"  repos/fresh  main"* ]] \
  || fail "status does not show each further repository in a line: $out"
[ "$(lab status --json | jq -c '.[] | select(.name == "demo") | .chat.status.repos | map(.name)')" = '["api","fresh"]' ] || fail "--json does not carry the repositories"
jq -c '.repos = []' "$F" > "$P/logs/chat/status.json"
out="$(lab status demo 2>&1)"; [[ "$out" != *"repos/"* && "$out" != *"  repo  "* ]] || fail "a project with one repository got repository lines: $out"
# Nothing in the file is trusted beyond text to show.
jq -c '.repos = [{"name":"../x","branch":"main"}, "y", {"name":"<b>bold</b>"}, {"name":"ok.repo","branch":["m"],"commit_count":-3,"unpushed":"many","dirty":1e99,"commits":[{"sha":"<i>","time":1},{"sha":"abc1234","time":'"$NOW"',"subject":"<script>x</script>"}]}]' "$F" > "$P/logs/chat/status.json"
out="$(lab status demo 2>&1)" || fail "a malformed list of repositories breaks lab status: $out"
[[ "$out" == *"repos/ok.repo  no branch · last "*"abc1234"* && "$out" != *"../x"* && "$out" != *"<b>"* && "$out" != *"<i>"* && "$out" != *"not pushed in"* ]] || fail "a malformed list of repositories is not reduced to its valid parts: $out"
page() { (cd "$L" && LAB_ROOT="$L" python3 -c '
import sys, time, labstat, labdash
labdash._request.theme = labdash.DEFAULT_THEME
now = time.time()
if labstat.project_dir(sys.argv[1]):
    print(labdash.html_project(labstat.project_info(labstat.project_dir(sys.argv[1]), now, rich=True), now))
else:
    print(labdash.html_outside(labstat.outside_info(sys.argv[1], now), now))
' "$1"); }
html="$(page demo)" || fail "the project page failed"
[[ "$html" == *"<h3>Repositories</h3>"*"repos/ok.repo"*"&lt;script&gt;x&lt;/script&gt;"* && "$html" != *"<script>x"* ]] || fail "the project page does not draw the repositories, or does not escape their text"
cp "$F" "$P/logs/chat/status.json"
html="$(page demo)"; [[ "$html" == *"<h3>Repositories</h3>"*"<code>repo</code>"*"<code>repos/api</code>"*"1 not pushed · 2 files not committed"*"Read the shared database"* ]] || fail "the project page does not show where each repository stands"
mkdir -p "$L/status"; jq -c '.name = "elsewhere"' "$F" > "$L/status/elsewhere.json"
[[ "$(lab status elsewhere 2>&1)" == *"[outside the lab]"*"repos/api    main · 2 commits"* ]] || fail "a project outside the lab does not show its repositories"
[[ "$(page elsewhere)" == *"<h3>Repositories</h3>"*"repos/api"* ]] || fail "the page of a project outside the lab does not show its repositories"
jq -c '.repos = []' "$F" > "$P/logs/chat/status.json"
[[ "$(page demo)" != *"<h3>Repositories</h3>"* ]] || fail "a project with one repository got a card of repositories"
ok "lab status and the dashboard show a line per repository, for projects in the lab and outside, from checked fields only"

# --- what the agent is told, and what a new workspace ignores
fns="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"lab_notes() {"* ]] || fail "lab_notes not found in worker/loop.sh"
eval "$fns"
# W: a workspace of the test's own, so that what the block says does not depend on the
# folder this test happens to run in.
W="$T/ws"; mkdir -p "$W/repo"; git init -q "$W"; git init -q "$W/repo"; echo '/repo/' > "$W/.gitignore"
notes() { HOME="$H" UPSTREAM="$T/no-upstream" OUTER="$T/no-outer" KEYDIR="$1" WORK="$W/repo" GH_HOST=github.com LOGS="$T" PROJECT=demo ROOT=/work LAB_TOOLS='' lab_all; }
got="$(notes "$K")"
[[ "$got" == *"# More repositories in this project, and the data they share"*'`Acme/api` (in `/work/repos/api`)'*"./lab repo demo add OWNER/REPO --add"* ]] || fail "the agent is not told which further repositories it has and where they go"
[[ "$got" == *'go in `/work/data`'*"outside every code repository"*'The workspace tracks that folder'*'`git add data`'*"has no remote"*"not a backup"* ]] || fail "the agent is not told where shared databases go and that the workspace keeps their history"
[[ "$got" == *'needs the line `/repos/` beside `/repo/`'* && "$got" != *'`/data/`'* ]] || fail "the agent is not told what the workspace must ignore, or is told to ignore the shared data"
[[ "$got" == *'git@github.com:Acme/api.git'*'clone it to `/work/repos/api`'* ]] || fail "the agent is not told where to clone a further repository"
[[ "$got" == *'the same for each repository in `/work/repos`'* ]] || fail "the agent is not told that the lab shows its further repositories"
got="$(notes "$T/nokeys")"
[[ "$got" == *"More repositories in this project"*"This project has none yet."*"./lab repo demo add OWNER/REPO --add"*"Commit a SQLite file only when"* ]] || fail "an agent with one repository is not told how a further one, or shared data, comes"
# How several repositories and their data are kept is a skill: the block every session reads only names it.
block="$(HOME="$H" UPSTREAM="$T/no-upstream" OUTER="$T/no-outer" KEYDIR="$K" WORK="$W/repo" GH_HOST=github.com LOGS="$T" PROJECT=demo ROOT=/work LAB_TOOLS='' lab_notes)"
[[ "$block" == *'`/work/repos/<REPO>`'*'`/work/data`'*'This project has a key for: `Acme/api`'*'skill `lab-more-repositories`'* ]] || fail "the block does not say where further repositories and shared data go, which ones the project has, and which skill says the rest"
[[ "$block" != *"Commit a SQLite file only when"* && "$block" != *'clone it to'* ]] || fail "every session reads how several repositories are kept"
# What is already done is not told again: the line in .gitignore, a repository that is cloned, a remote that is set.
printf '/repo/\n/repos/\n' > "$W/.gitignore"; mkdir -p "$W/repos/api/.git"; got="$(notes "$K")"
[[ "$got" != *'needs the line `/repos/`'* ]] || fail "the agent is told to add a line its .gitignore has"
[[ "$got" == *'`/work/repos/api` is `git@github.com:Acme/api.git`, with a deploy key of its own'* && "$got" != *'clone it to `/work/repos/api`'* ]] || fail "the agent is told to clone a repository it has"
rm -rf "$W/repos"; echo '/repo/' > "$W/.gitignore"
KW="$T/keys-write"; mkdir -p "$KW"; echo "write Acme/demo" > "$KW/repos"
got="$(notes "$KW")"
[[ "$got" == *"Make it the code's"*'remote add origin git@github.com:Acme/demo.git'* ]] || fail "an agent with a key and no remote for it is not told how to set it"
git -C "$W/repo" remote add origin git@github.com:Acme/demo.git; got="$(notes "$KW")"; git -C "$W/repo" remote remove origin
[[ "$got" == *'It is the remote `origin` of `/work/repo`'* && "$got" != *"Make it the code's"* ]] || fail "an agent whose code already has its GitHub remote is told again how to set it"
git -C "$W/repo" remote add other git@github.com:Acme/demo-old.git; got="$(notes "$KW")"; git -C "$W/repo" remote remove other
[[ "$got" == *"Make it the code's"* ]] || fail "a remote of another repository was taken for the code's"
[[ "$got" == *"### The files that steer you"*'`.planning/STATE.md` to what is open'*'The skill `tidy`'*"A worker team's board"* ]] || fail "the agent is not told how its steering files are kept, or where the skill tidy comes from"
got="$(HOME="$H" KEYDIR="$K" GH_HOST=github.com LOGS="$T" PROJECT=demo ROOT=/work/repo LAB_TOOLS='' lab_all)"
[[ "$got" != *"The files that steer you"* ]] || fail "an agent of the older layout is told of a workspace's files"
[[ "$got" != *"More repositories in this project"* ]] || fail "an agent of the older layout, without a workspace, is told of /work/repos"
[ "$(cat "$P/work/.gitignore")" = "/repo/"$'\n'"/repos/" ] || fail "a new workspace does not ignore exactly the code and the further repositories: $(cat "$P/work/.gitignore")"
mkdir -p "$P/work/data" "$P/work/repos/api"; echo db > "$P/work/data/shared.sqlite"; echo x > "$P/work/repos/api/x"
[ "$(git -C "$P/work" status --porcelain)" = "?? data/" ] || fail "a new workspace does not offer the shared data, and only that, for a commit: $(git -C "$P/work" status --porcelain)"
rm -rf "$P/work/data" "$P/work/repos"
grep -q -- '--add' <<< "$(jq -r '.permissions.ask[]' "$SRC/.claude/settings.json" | grep 'lab repo')" || fail "the control room is not asked before lab repo ... --add gives an agent a repository on GitHub"
[[ "$(lab help 2>&1)" == *"lab repo <name> add OWNER/REPO"* ]] || fail "lab help does not name lab repo"
ok "the agent is told of its further repositories and of /work/data, and a new workspace keeps both out of its own git"

echo "PASS $passed"
