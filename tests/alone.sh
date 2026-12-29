#!/usr/bin/env bash
# Tests a project whose chat agent works alone: no shared repositories (upstream.git,
# workspace.git), only the agent's folder. What the lab reads of it (view, publish, the
# upgrade, import) it asks for inside the agent's container; the repositories are made when a
# worker team arrives ("lab team") and set aside again with "lab origins --retire".
# Stub docker whose "exec" runs git on the project's folder, real git. Run: tests/alone.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n[pull]\n\trebase = true\n[url "%s/far.git"]\n\tinsteadOf = https://someone:s3cret@example.invalid/acme/far.git\n' "$T" > "$T/gitconfig"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR LAB_ROOT LAB_CURL

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# The stub: a chat container exists from "run" (of a container named lab-<project>-chat) to
# "rm", and "exec" in it runs the command on the project's folder, as the container would
# on /work. Workers exist while $CALLS.workers does.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
name_of() { local a; for a in "$@"; do case "$a" in lab-*-chat) a="${a#lab-}"; echo "${a%-chat}"; return 0 ;; esac; done; }
case "$1" in
  run) [[ " $* " != *" --rm "* ]] || exit 0   # a throwaway container (the image asked for its Claude Code) is no agent
    n="$(name_of "$@")"; if [ -n "$n" ]; then touch "$CALLS.chat.$n"; else touch "$CALLS.workers"; fi ;;
  rm) n="$(name_of "$@")"; if [ -n "$n" ]; then rm -f "$CALLS.chat.$n"; else rm -f "$CALLS.workers"; fi ;;
  ps) if [[ "$*" == *'{{.Names}}\t{{.Label "lab.agent"}}'* ]]; then [ ! -e "$CALLS.workers" ] || printf 'lab-demo-1\t1\n'
      elif [[ "$*" == *"label=lab.auth"* ]] && [ -e "$CALLS.workers" ]; then echo abc123; fi ;;
  inspect)
    n="$(name_of "$@")"; [ -n "$n" ] && [ -e "$CALLS.chat.$n" ] && [ -z "${STUB_DOWN:-}" ] || exit 1
    case "$3" in *Mounts*) printf '%s\n' ${STUB_MOUNTS:-/login /work /keys /files} ;; *) echo running ;; esac ;;
  exec)
    shift; [ "$1" != -i ] || shift
    n="$(name_of "$1")"; w="$PROJECTS/$n/work"; shift
    [ -e "$CALLS.chat.$n" ] || exit 1
    if [ "$1" = git ] && [ "$2" = -C ]; then
      d="$w${3#/work}"; shift 3
      exec git -C "$d" "$@"
    elif [ "$1" = sh ] && [ "$2" = -c ]; then
      s="${3//\/work\/repo/$w/repo}"; shift 3
      exec sh -c "$s" "$@"
    fi ;;
esac
exit 0
STUB
cat > "$T/curl" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
method=GET
while [ $# -gt 1 ]; do case "$1" in -X) method="$2"; shift ;; -d | -o | -w | -H | -K) shift ;; esac; shift; done
path="${1#http://fake.invalid}"
case "$method $path" in
  "GET /repos/"*) if [ -d "$FAKE/${path#/repos/}.git" ]; then printf 200; else printf 404; fi ;;
  "POST /orgs/acme/repos") git init -q --bare -b main "$FAKE/acme/demo.git"; printf 201 ;;
  *) printf 500 ;;
esac
STUB
printf '#!/usr/bin/env bash\nexit 0\n' > "$T/systemctl"
chmod +x "$T/docker" "$T/curl" "$T/systemctl"

# The lab is a checkout of its "GitHub" repository, so that it can upgrade itself.
git init -q -b main "$T/seed"
mkdir -p "$T/seed/tests" "$T/seed/worker"
cp "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/LICENSE" "$T/seed/"; cp -r "$SRC/templates" "$T/seed/"
echo 'FROM scratch' > "$T/seed/worker/Dockerfile"
printf 'LAB_GITHUB_OWNER=acme\nLAB_PUBLISH_LICENSE=LICENSE\nLAB_UPGRADE_PROJECT=kit\n' > "$T/seed/lab.conf"
printf 'projects/\nsecrets/\nlab.conf.local\n' > "$T/seed/.gitignore"
printf '#!/usr/bin/env bash\necho "PASS 1/1"\n' > "$T/seed/tests/smoke.sh"
git -C "$T/seed" add -A; git -C "$T/seed" commit -q -m "first version"
git clone -q --bare "$T/seed" "$T/github.git"
git clone -q "$T/github.git" "$T/lab"
L="$T/lab"; P="$L/projects/demo"; FAKE="$T/fake"; mkdir -p "$L/secrets" "$FAKE/acme"
(umask 077; echo "ANTHROPIC_API_KEY=test-key" > "$L/secrets/worker.env"; echo "GITHUB_TOKEN=tok" > "$L/secrets/github.env")
export CALLS="$T/calls" PROJECTS="$L/projects" FAKE LAB_DOCKER="$T/docker" LAB_SYSTEMCTL="$T/systemctl"
lab() { LAB_CURL="$T/curl" LAB_GITHUB_API=http://fake.invalid LAB_GITHUB_URL="$FAKE" "$L/lab" "$@"; }
. "$SRC/tests/origins.inc"
agent() { # agent <folder> <file> <text> <message>: the chat agent commits in one of its two repositories
  echo "$3" > "$1/$2"; git -C "$1" add -A
  git -C "$1" -c user.name=demo/agent-0 -c user.email=agent-0@lab.local commit -q -m "$4"
}

git init -q "$T/src"; echo '# demo' > "$T/src/README.md"; echo 'print(1)' > "$T/src/app.py"
git -C "$T/src" add -A; git -C "$T/src" commit -q -m "first version"

# --- a new chat-only project is the agent's folder, and nothing else
: > "$CALLS"
out="$(lab chat demo --from "$T/src" 2>&1)" || fail "lab chat --from failed: $out"
[ ! -e "$P/upstream.git" ] && [ ! -e "$P/workspace.git" ] && [ ! -e "$P/view" ] || fail "a chat-only project got shared repositories: $(ls "$P")"
[ "$(git -C "$P/work/repo" rev-parse main)" = "$(git -C "$T/src" rev-parse HEAD)" ] || fail "the code in the agent's folder is not an unchanged copy"
[ -z "$(git -C "$P/work/repo" status --porcelain)" ] && [ -z "$(git -C "$P/work/repo" remote)" ] || fail "the code is not clean, or names a folder of the server as its remote: $(git -C "$P/work/repo" remote -v)"
[ -f "$P/work/CLAUDE.md" ] && [ -L "$P/work/.claude/scripts" ] && [ -d "$P/work/scripts" ] && [ ! -e "$P/work/.agent" ] && grep -qx '/repo/' "$P/work/.gitignore" && [ -z "$(git -C "$P/work" status --porcelain)" ] \
  || fail "the agent's folder is not a workspace with the code inside it: $(git -C "$P/work" status --porcelain)"
grep -q '^# Workspace of demo$' "$P/work/CLAUDE.md" && grep -qx '/.trees/' "$P/work/.git/info/exclude" || fail "the workspace does not name the project, or would track the agent's trees"
grep -qx "SOURCE=$T/src" "$P/project.env" && grep -q '^AGENTS=0' "$P/project.env" || fail "the project is not recorded: $(cat "$P/project.env")"
run="$(grep '^run ' "$CALLS")"
[[ "$run" != *"/upstream"* && "$run" != *"/outer"* ]] || fail "the chat container is given repositories the project does not have: $run"
[[ "$run" == *"-v $P/work:/work "* && "$run" == *"$P/files:/files:ro"* && "$run" == *":/keys:ro"* ]] || fail "the chat container lost its folder, its documents or its keys: $run"
[ "$(lab list)" = demo ] || fail "lab list does not show a project without repositories: $(lab list)"
[[ "$(lab status demo 2>&1)" == *"demo ["*"chat only"* ]] || fail "lab status does not show it: $(lab status demo 2>&1)"
[[ "$(lab origins demo 2>&1)" == *"no shared repositories"*"./lab team demo"* ]] || fail "lab origins does not say that it has none: $(lab origins demo 2>&1)"
lab chat plain >/dev/null 2>&1 || fail "lab chat without --from failed"
[ "$(git -C "$L/projects/plain/work/repo" rev-list --count main)" = 1 ] && [ -z "$(git -C "$L/projects/plain/work/repo" ls-tree main)" ] || fail "a new project's code is not one empty commit"
git init -q --bare "$T/far.git"; git -C "$T/src" push -q "$T/far.git" HEAD:main
lab chat far --from "https://someone:s3cret@example.invalid/acme/far.git" >/dev/null 2>&1 || fail "lab chat --from an address failed"
[ "$(git -C "$L/projects/far/work/repo" config remote.origin.url)" = "https://example.invalid/acme/far.git" ] || fail "an address is not kept as the code's origin without its login: $(git -C "$L/projects/far/work/repo" config remote.origin.url)"
! grep -rqs 's3cret' "$L/projects/far" || fail "a login from --from reached the project's files"
if lab chat bad --from "$T/nosuch" >/dev/null 2>&1; then fail "a source that does not exist made a project"; fi
[ ! -e "$L/projects/bad" ] || fail "a failed --from left a project behind"
ok "lab chat makes a project that is the agent's folder: workspace and code in it, no shared repositories, none mounted"

# --- the commands that need nothing of the code go on as before
[[ "$(lab files demo 2>&1)" == *"$P/files"* ]] || fail "lab files"
[[ "$(lab stop demo 2>&1)" == *"no worker containers: nothing to stop"*"chat agent is left as it is"* ]] || fail "lab stop on a project without repositories: $(lab stop demo 2>&1)"
[[ "$(lab start demo 2>&1)" == *"no worker team: nothing to start"* ]] || fail "lab start: $(lab start demo 2>&1)"
if out="$(lab scale demo 2 2>&1)"; then fail "workers were started in a project without repositories: $out"; fi
[[ "$out" == *"./lab team demo"* ]] && grep -q '^AGENTS=0' "$P/project.env" || fail "lab scale does not point to lab team: $out"
if out="$(lab steer demo "x" 2>&1)"; then fail "lab steer wrote somewhere: $out"; fi
[[ "$out" == *"./lab ask demo"* ]] || fail "lab steer does not point to ask: $out"
lab pause demo >/dev/null 2>&1 && lab resume demo >/dev/null 2>&1 && lab tools demo >/dev/null 2>&1 || fail "pause, resume or tools failed"
ok "files, stop, start, pause and tools work; scale and steer say that there is no team"

# --- lab view: what the agent has committed on main, read through its container
agent "$P/work/repo" RESULT.md "from the agent" "agent result"
ln -s /etc/passwd "$P/work/repo/link"; git -C "$P/work/repo" add link; git -C "$P/work/repo" commit -q -m "a link"
echo draft > "$P/work/repo/DRAFT.md"                                     # not committed
printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "$T" > "$P/work/repo/.git/hooks/post-checkout"; chmod +x "$P/work/repo/.git/hooks/post-checkout"
agent "$P/work" .planning/STATE.md "the plan" "state"
: > "$CALLS"
out="$(lab view demo 2>&1)" || fail "lab view failed: $out"
[ "$(cat "$P/view/RESULT.md")" = "from the agent" ] && [ ! -e "$P/view/DRAFT.md" ] || fail "the view is not the committed main of the agent's code: $(ls "$P/view")"
[ ! -L "$P/view/link" ] && [ "$(cat "$P/view/link")" = /etc/passwd ] || fail "a link made by the agent is a link in the view"
[ "$(cat "$P/workspace/.planning/STATE.md")" = "the plan" ] || fail "the agent's workspace is not readable"
[[ "$out" == *"projects/demo/view/"* && "$out" == *"a link"* && "$out" == *"projects/demo/workspace/"* && "$out" == *"committed in /work/repo"* ]] || fail "lab view does not say where the files are and where they come from: $out"
[ ! -e "$T/hook-ran" ] || fail "the lab ran a hook or a setting of the agent's repository"
! grep -v '^exec \|^inspect ' "$CALLS" | grep -q . || fail "lab view did more than ask inside the container: $(cat "$CALLS")"
agent "$P/work/repo" RESULT.md "rewritten" "second result"; git -C "$P/work/repo" reset -q --hard HEAD~2; agent "$P/work/repo" OTHER.md "other" "another history"
lab view demo >/dev/null 2>&1 || fail "lab view failed after the agent rewrote its main"
[ -f "$P/view/OTHER.md" ] && [ ! -e "$P/view/link" ] || fail "the view does not follow a main the agent rewrote"
out="$(STUB_DOWN=1 lab view demo 2>&1)" || fail "lab view failed with the agent down, though it has a copy: $out"
[[ "$out" == *"./lab chat demo"* && "$out" == *"still holds the copy"*"another history"* ]] || fail "with the agent down, lab view does not say that its copy is an older one: $out"
if out="$(STUB_DOWN=1 lab view plain 2>&1)"; then fail "lab view made up files of a project it never read: $out"; fi
[[ "$out" == *"./lab chat plain"* ]] || fail "lab view without anything to show does not say how to get it: $out"
ok "lab view shows the agent's committed main, code and workspace, through its container; nothing of the agent's runs on the server"

# --- lab publish takes the same main to GitHub, and commits nothing into the agent's code
out="$(lab publish demo --create 2>&1)" || fail "lab publish failed: $out"
[ "$(git -C "$FAKE/acme/demo.git" rev-parse main)" = "$(git -C "$P/work/repo" rev-parse main)" ] || fail "what is on GitHub is not the agent's main"
[[ "$out" == *"published demo"* ]] && grep -q '^PUBLISHED=' "$P/project.env" || fail "publish does not say what it did: $out"
lab chat own >/dev/null 2>&1; agent "$L/projects/own/work/repo" a.txt a "a"
out="$(lab publish own 2>&1)" || true
[[ "$out" == *"no license file"*"./lab ask own"* ]] && [ ! -e "$L/projects/own/work/repo/LICENSE" ] || fail "the lab put a license into an agent's code, or did not say that there is none: $out"
if out="$(STUB_DOWN=1 lab publish demo 2>&1)"; then fail "published with the agent down: $out"; fi
[[ "$out" == *"./lab chat demo"* ]] || fail "publish with the agent down does not say what to do: $out"
ok "lab publish pushes the agent's committed main and adds nothing to it"

# --- the lab's own project without repositories and without a key: the upgrade reads the agent's main
lab chat kit --from "$T/github.git" >/dev/null 2>&1 || fail "lab chat --from the lab's repository failed"
K="$L/projects/kit"; V0="$(git -C "$L" rev-parse HEAD)"
out="$(lab upgrade 2>&1)" || fail "upgrade preview failed: $out"
[[ "$out" == *"kit has nothing newer"* ]] || fail "the upgrade does not read the project's folder: $out"
agent "$K/work/repo" VERSION 1 "A change of the lab"
V1="$(git -C "$K/work/repo" rev-parse HEAD)"
out="$(lab upgrade 2>&1)" || fail "upgrade preview failed: $out"
[[ "$out" == *"kit has: "*"A change of the lab"* && "$out" == *"--apply ${V1:0:12}"* ]] || fail "the upgrade does not offer what the agent committed: $out"
if out="$(STUB_DOWN=1 lab upgrade 2>&1)"; then fail "the upgrade went on without reading the project: $out"; fi
[[ "$out" == *"./lab chat kit"* ]] && [ "$(git -C "$L" rev-parse HEAD)" = "$V0" ] || fail "with the agent down the upgrade does not stop with what to do: $out"
out="$(lab upgrade --apply "${V1:0:12}" 2>&1)" || fail "upgrade failed: $out"
[ "$(git -C "$L" rev-parse HEAD)" = "$V1" ] && [ "$(cat "$L/VERSION")" = 1 ] || fail "the agent's version was not installed"
[ -z "$(git -C "$L" status --porcelain --untracked-files=no)" ] || fail "the upgrade left the lab's checkout changed"
ok "lab upgrade installs from a project without repositories, and stops when it cannot read it"

# --- lab import: another project's main arrives in the agent's own clone
echo draft > "$P/work/repo/DRAFT.md"   # the agent is in the middle of something
out="$(lab import demo own 2>&1)" || fail "lab import failed: $out"
[ "$(git -C "$P/work/repo" rev-parse from-own)" = "$(git -C "$L/projects/own/work/repo" rev-parse main)" ] || fail "the other project's main is not the branch from-own of the agent's clone"
[[ "$out" == *"branch from-own in the clone of demo's chat agent"* ]] || fail "lab import does not say where the branch is: $out"
[ "$(git -C "$P/work/repo" symbolic-ref --short HEAD)" = main ] && [ -f "$P/work/repo/DRAFT.md" ] || fail "lab import touched the agent's working tree"
ok "lab import hands the branch to the agent's clone when there is no shared repository"

# --- lab team: the repositories are made when a team arrives, from what the agent committed
if out="$(STUB_DOWN=1 lab team demo --spec "$SRC/templates/SPEC.example.md" 2>&1)"; then fail "a team started without the agent's work: $out"; fi
[[ "$out" == *"./lab chat demo"* && "$out" == *"nothing was changed"* ]] && [ ! -e "$P/upstream.git" ] && grep -q '^AGENTS=0' "$P/project.env" \
  || fail "lab team with the agent down does not stop cleanly: $out"
: > "$CALLS"
out="$(lab team demo --spec "$SRC/templates/SPEC.example.md" --agents 2 2>&1)" || fail "lab team failed: $out"
[ "$(git --git-dir "$P/upstream.git" rev-parse main)" = "$(git -C "$P/work/repo" rev-parse main)" ] || fail "the team's repository does not start at the agent's main"
[ "$(git --git-dir "$P/upstream.git" rev-parse team)" = "$(git -C "$P/work/repo" rev-parse main)" ] || fail "the team's branch does not start at the agent's main"
ws="$(git --git-dir "$P/workspace.git" ls-tree -r --name-only main)"
for f in SPEC.md NOTES.md .lab/branch .planning/STATE.md CLAUDE.md; do grep -qxF "$f" <<< "$ws" || fail "the shared workspace lacks $f: $ws"; done
[ "$(cat "$P/upstream.git/HEAD")" = 'ref: refs/heads/lab-unused' ] && [ "$(git --git-dir "$P/upstream.git" config receive.denyDeletes)" = true ] || fail "the new repository is not set up like any shared one"
w="$(grep -- '--name lab-demo-1 ' "$CALLS")"
[[ "$w" == *"$P/upstream.git:/upstream:ro"* && "$w" == *"$P/workspace.git:/outer:ro"* && "$w" == *"-e BRANCH=team"* ]] || fail "the workers are not given the new repositories: $w"
[[ "$out" == *"now has the two shared repositories"* && "$out" == *"./lab chat-stop demo, then ./lab chat demo"* ]] || fail "lab team does not say that the repositories are new and how the chat agent reaches them: $out"
[[ "$(lab origins demo 2>&1)" == *"a worker team works on them"* ]] || fail "lab origins does not see the team: $(lab origins demo 2>&1)"
out="$(lab view demo 2>&1)" || fail "lab view failed once the project has repositories: $out"
[[ "$out" == *"worker team commits to the branch team"* ]] || fail "lab view does not read the shared repositories now: $out"
ok "lab team makes the two repositories from the agent's committed main and workspace, and says how the agent reaches them"

# --- the container's side: the agent's clones take the new repositories as remotes
fns="$(sed -n -e '/^kept_clones() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^late_remote() {$/,/^}$/p' -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
for f in kept_clones remote_for late_remote lab_notes; do [[ "$fns" == *"$f() {"* ]] || fail "$f not found in worker/loop.sh"; done
eval "$fns"
lab_all() { local t; lab_notes; for t in $(lab_topic list); do lab_topic "$t"; done; }   # all an agent is told: the block, and the skills it names
box() { ROOT="${ROOT_IS:-/work}" WORK="$P/work/repo" PROJECT=demo LAB_TOOLS= KEYDIR="${KEYDIR_IS:-$T/nokeys}" FILES="$T/nofiles" "$@"; }
alone="$(UPSTREAM="$T/none" OUTER="$T/none" box lab_all)"
for want in 'It has no remote' 'This project has no worker team, and so no repository' 'What others see is the `main` you have committed in `/work/repo`' 'asks git in this container' './lab publish demo'; do
  [[ "$alone" == *"$want"* ]] || fail "an agent alone is not told: $want"
done
[[ "$alone" != *"/upstream"* && "$alone" != *"/outer"* && "$alone" != *"upstream.git"* ]] || fail "an agent alone is told about repositories it does not have"
mkdir -p "$T/keys"; echo "write acme/demo" > "$T/keys/repos"
keyed="$(KEYDIR_IS="$T/keys" UPSTREAM="$T/none" OUTER="$T/none" box lab_all)"
[[ "$keyed" == *'remote add origin git@github.com:acme/demo.git'* && "$keyed" != *'remote rename origin lab'* && "$keyed" == *"the lab keeps no copy"* ]] || fail "an agent alone with a key is not told to make GitHub its origin"
git -C "$P/work/repo" remote add origin "git@github.com:acme/demo.git"     # as an agent with a key has it
ROOT_IS="$P/work" UPSTREAM="$P/upstream.git" OUTER="$P/workspace.git" box kept_clones 2>"$T/clone.err" || fail "kept_clones failed: $(cat "$T/clone.err")"
[ "$(git -C "$P/work/repo" config remote.lab.url)" = "$P/upstream.git" ] && [ "$(git -C "$P/work/repo" config remote.origin.url)" = "git@github.com:acme/demo.git" ] \
  || fail "the code's clone did not get the shared repository as the remote lab beside GitHub: $(git -C "$P/work/repo" remote -v)"
[ "$(git -C "$P/work" config remote.origin.url)" = "$P/workspace.git" ] || fail "the workspace did not get the shared one as its origin"
git -C "$P/work" pull -q 2>"$T/pull.err" || fail "the agent cannot pull the team's board into its workspace: $(cat "$T/pull.err")"
[ -f "$P/work/SPEC.md" ] && [ -f "$P/work/.planning/STATE.md" ] || fail "the board did not arrive in the agent's workspace"
[ "$(git -C "$P/work/repo" rev-parse lab/team)" = "$(git -C "$P/work/repo" rev-parse main)" ] && [ -f "$P/work/repo/DRAFT.md" ] || fail "the team's branch is not visible, or the agent's files were touched"
before="$(git -C "$P/work/repo" remote | sort | tr '\n' ' ')"; ROOT_IS="$P/work" UPSTREAM="$P/upstream.git" OUTER="$P/workspace.git" box kept_clones
[ "$(git -C "$P/work/repo" remote | sort | tr '\n' ' ')" = "$before" ] || fail "a second start added remotes again"
led="$(KEYDIR_IS="$T/keys" UPSTREAM="$P/upstream.git" OUTER="$P/workspace.git" box lab_all)"
[[ "$led" == *'Its remote `lab` is `/upstream`'* && "$led" == *'git -C /work/repo log main..lab/team'* && "$led" == *'git push lab HEAD:team'* ]] || fail "the agent is not told the name its clone has for the team's repository"
if (ROOT="$T/empty/repo" WORK="$T/empty/repo" UPSTREAM="$T/none" OUTER="$T/none" kept_clones 2>"$T/clone.err"); then fail "a chat agent started without any code"; fi
grep -q 'no repository to clone it from' "$T/clone.err" || fail "a missing folder is not explained: $(cat "$T/clone.err")"
ok "the agent's clones get the team's repositories as remotes at its next start, and its instructions follow what the project has"

# --- lab origins --retire: an existing project whose agent works alone gives the repositories up
if out="$(lab origins demo --retire 2>&1)"; then fail "the repositories were set aside under a running team: $out"; fi
[[ "$out" == *"./lab stop demo"* ]] || fail "retire under a team does not say what to do: $out"
lab stop demo >/dev/null 2>&1 || fail "lab stop failed"
git clone -q -b main "$P/upstream.git" "$T/w1"; agent "$T/w1" team.txt "by the team" "merged by someone else"; git -C "$T/w1" push -q origin HEAD:main
if out="$(lab origins demo --retire 2>&1)"; then fail "the repositories were set aside while their main had commits the agent lacks: $out"; fi
[[ "$out" == *"does not contain"*"./lab ask demo"*"Nothing was changed"* ]] && [ -d "$P/upstream.git" ] || fail "retire does not stop on commits the agent lacks: $out"
git -C "$P/work/repo" pull -q lab main 2>/dev/null || fail "the agent could not pull"
git -C "$T/w1" push -q origin HEAD:refs/heads/side; git -C "$T/w1" commit -q --allow-empty -m "only on a branch"; git -C "$T/w1" push -q origin HEAD:refs/heads/elsewhere
if out="$(STUB_DOWN=1 lab origins demo --retire 2>&1)"; then fail "retired without asking the agent: $out"; fi
out="$(lab origins demo --retire 2>&1)" || fail "lab origins --retire failed: $out"
[ ! -e "$P/upstream.git" ] && [ ! -e "$P/workspace.git" ] && [ ! -e "$P/view" ] || fail "the repositories are still the project's: $(ls "$P")"
R="$(echo "$P"/retired-*)"; [ -d "$R/upstream.git" ] && [ -d "$R/workspace.git" ] || fail "the repositories were deleted, not set aside: $(ls "$P")"
[ "$(git --git-dir "$R/upstream.git" rev-parse main)" = "$(git -C "$T/w1" rev-parse HEAD~1)" ] || fail "the repository set aside is not whole"
grep -qx 'AGENTS=0' "$P/project.env" && grep -qx 'BRANCH=main' "$P/project.env" || fail "the project still records a team: $(cat "$P/project.env")"
[[ "$out" == *"set aside in projects/demo/retired-"* && "$out" == *"exist only there now: elsewhere"* && "$out" != *" side"* && "$out" == *"./lab team demo makes the repositories again"* ]] \
  || fail "retire does not say where things are, or which branches the agent lacks: $out"
[[ "$(lab origins demo 2>&1)" == *"no shared repositories"* ]] || fail "lab origins still sees repositories"
agent "$P/work/repo" AFTER.md after "after the retirement"
lab view demo >/dev/null 2>&1 && [ -f "$P/view/AFTER.md" ] && [ -f "$P/view/team.txt" ] || fail "after the retirement the view is not read from the agent's folder"
[[ "$(lab status demo 2>&1)" == *"chat only"* ]] || fail "lab status still shows a team: $(lab status demo 2>&1)"
git -C "$P/work/repo" remote set-url lab /upstream; git -C "$P/work" remote set-url origin /outer   # what the agent's clones name in a container
gone="$(UPSTREAM="$T/none" OUTER="$T/none" box lab_all)"
[[ "$gone" == *'these remotes still name them: `lab` of `/work/repo` `origin` of `/work`'* && "$gone" == *'git remote remove <name>'* ]] || fail "the agent is not told that its remotes name repositories that are gone"
out="$(lab team demo --spec "$SRC/templates/SPEC.example.md" --no-start 2>&1)" || fail "a later team failed: $out"
[ "$(git --git-dir "$P/upstream.git" rev-parse main)" = "$(git -C "$P/work/repo" rev-parse main)" ] || fail "a later team does not start from the agent's main"
ok "lab origins --retire sets the repositories aside after checking that the agent holds their main; a later team gets new ones"

echo "PASS $passed/9"
