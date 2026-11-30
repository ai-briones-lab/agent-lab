#!/usr/bin/env bash
# Tests "./lab upgrade" on a small fake lab: a git checkout with one test of its own, a
# local directory in place of GitHub, stub docker and systemctl. Run: tests/upgrade.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
TOKEN=test-token-123

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset LAB_ROOT LAB_CURL

# The stubs know no container until "run" was called, and log every call.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  ps) [ -z "${STUB_PS:-}" ] || printf '%s\n' $STUB_PS ;;
  inspect) [ "$2" = -f ] && { [ -e "$CALLS.created" ] || exit 1; case "$3" in *Mounts*) echo /login ;; *) echo running ;; esac; } ;;
esac
exit 0
STUB
printf '#!/usr/bin/env bash\necho "$*" >> "$SYSCALLS"\n' > "$T/systemctl"
chmod +x "$T/docker" "$T/systemctl"
export CALLS="$T/calls" SYSCALLS="$T/syscalls" LAB_DOCKER="$T/docker" LAB_SYSTEMCTL="$T/systemctl"
: > "$CALLS"; : > "$SYSCALLS"

# The published lab ("GitHub"), then the running lab as a clone of it.
git init -q -b main "$T/seed"
mkdir -p "$T/seed/tests" "$T/seed/worker" "$T/seed/.claude"
cp "$SRC/lab" "$T/seed/"; cp -r "$SRC/templates" "$T/seed/"
echo 'FROM scratch' > "$T/seed/worker/Dockerfile"
echo '# control room' > "$T/seed/CLAUDE.md"
echo 'LAB_MODEL=' > "$T/seed/lab.conf"
printf 'projects/\nsecrets/\nlab.conf.local\n' > "$T/seed/.gitignore"
# The lab's own tests must run without seeing the lab that runs them.
printf '#!/usr/bin/env bash\n[ -z "${LAB_ROOT:-}" ] && [ -z "${LAB_DOCKER:-}" ] || { echo "the running lab leaked into the tests"; exit 1; }\necho "PASS 1/1"\n' > "$T/seed/tests/smoke.sh"
git -C "$T/seed" add -A
git -C "$T/seed" commit -q -m "first version"
git clone -q --bare "$T/seed" "$T/github.git"
git clone -q "$T/github.git" "$T/lab"
L="$T/lab"
mkdir -p "$L/secrets"
(umask 077; echo "GITHUB_TOKEN=$TOKEN" > "$L/secrets/github.env")
printf 'LAB_UPGRADE_PUSH=origin\nLAB_UPGRADE_REFUSE=noreply@anthropic.com\n' > "$L/lab.conf.local"
lab() { "$L/lab" "$@"; }
head_of() { git -C "$1" rev-parse "${2:-HEAD}"; }

lab chat agent-lab --from "$T/github.git" >/dev/null 2>&1 || fail "lab chat --from failed"
U="$L/projects/agent-lab/upstream.git"
grep -qx "SOURCE=$T/github.git" "$L/projects/agent-lab/project.env" || fail "the lab does not keep where a project was copied from"
[ "$(head_of "$U" main)" = "$(head_of "$T/github.git" main)" ] || fail "chat --from changed the history it copied"
grep -q '^AGENTS=0' "$L/projects/agent-lab/project.env" || fail "chat --from must not start worker agents"
if lab chat agent-lab --from "$T/github.git" >/dev/null 2>&1; then fail "--from accepted for a project that exists"; fi
ok "chat --from makes a project that is an unchanged copy of the repository"

out="$(lab upgrade 2>&1)" || fail "upgrade failed with nothing new: $out"
[[ "$out" == *"nothing newer"* ]] || fail "no clear message with nothing new: $out"
ok "says so when the project has nothing newer"

# The agent's side: a clone of the shared repo, as in its container.
git clone -q -b main "$U" "$T/work"
agent() { # agent <commit message>: commit everything in the work clone and push it
  git -C "$T/work" add -A
  git -C "$T/work" commit -q -m "$1"
  git -C "$T/work" push -q origin HEAD:main
}
V0="$(head_of "$L")"

echo 1 > "$T/work/VERSION"; echo '# control room, v2' > "$T/work/CLAUDE.md"
# The lines the lab's own hook writes are no reason to refuse: only Claude Code's own line is.
agent "$(printf 'Add a version file\n\nAssisted-by: Claude Fable 5.2\nCo-authored-by: Ana Example <ana@example.invalid>')"
V1="$(head_of "$T/work")"
: > "$CALLS"
out="$(lab upgrade 2>&1)" || fail "preview failed: $out"
[[ "$out" == *"Add a version file"* && "$out" == *"VERSION"* ]] || fail "preview does not show the new commit and its files: $out"
[[ "$out" == *NOTE* && "$out" == *CLAUDE.md* ]] || fail "preview does not point out the changed control room instructions: $out"
[[ "$out" == *"./lab upgrade --apply ${V1:0:12}"* ]] || fail "preview does not give the command to install: $out"
[ "$(head_of "$L")" = "$V0" ] || fail "preview changed the lab"
! grep -q '^build' "$CALLS" || fail "preview built an image"
ok "without options it only shows what would be installed"

echo 'exit 1' >> "$T/work/tests/smoke.sh"; sed -i 's/^echo "PASS/echo "broken on purpose"; exit 1; echo "PASS/' "$T/work/tests/smoke.sh"
agent "Break the tests"
V2="$(head_of "$T/work")"
out="$(lab upgrade --apply "${V1:0:12}" 2>&1)" && fail "installed a commit that is no longer the project's main: $out"
[[ "$out" == *"look at ./lab upgrade again"* ]] || fail "unhelpful message for a stale commit: $out"
[ "$(head_of "$L")" = "$V0" ] || fail "a refused upgrade changed the lab"
ok "installs only the commit that was shown, not what arrived since"

out="$(lab upgrade --apply "${V2:0:12}" 2>&1)" && fail "installed a version whose tests fail: $out"
[[ "$out" == *"broken on purpose"* && "$out" == *"nothing was changed"* ]] || fail "failing test not reported: $out"
[ "$(head_of "$L")" = "$V0" ] || fail "a failed upgrade changed the lab"
[ "$(head_of "$T/github.git" main)" = "$V0" ] || fail "a failed upgrade was pushed"
! grep -q '^build' "$CALLS" || fail "a failed upgrade built an image"
ok "refuses and changes nothing when a test fails"

git -C "$T/work" checkout -q "$V1" -- tests/smoke.sh
agent "Repair the tests"
V3="$(head_of "$T/work")"
echo 'LAB_MODEL=changed-by-hand' > "$L/lab.conf"
out="$(lab upgrade --apply "${V3:0:12}" 2>&1)" && fail "installed over files changed by hand: $out"
[[ "$out" == *lab.conf.local* ]] || fail "no hint about lab.conf.local: $out"
git -C "$L" checkout -q -- lab.conf
ok "refuses when the lab's files were changed by hand"

out="$(STUB_PS="lab-demo-2 lab-agent-lab-chat" lab upgrade --apply "${V3:0:12}" 2>&1)" || fail "upgrade failed: $out"
[[ "$out" == *"still running as before the upgrade: lab-agent-lab-chat lab-demo-2"*"./lab chat-stop <name>"* ]] \
  || fail "the upgrade does not name the containers that keep the earlier version: $out"
[ "$(head_of "$L")" = "$V3" ] && [ -f "$L/VERSION" ] || fail "the new version is not installed"
[[ "$out" == *"smoke.sh: PASS 1/1"* ]] || fail "test results not shown: $out"
[ -f "$L/lab.conf.local" ] || fail "this machine's settings were lost"
ok "installs the version when every test passes"

grep -q '^build .*/kit/worker$' "$CALLS" || fail "worker image not rebuilt from the new version: $(cat "$CALLS")"
grep -q '^tag lab-worker:latest lab-worker:previous$' "$CALLS" || fail "previous worker image not kept"
grep -q 'restart agent-lab-dashboard.service' "$SYSCALLS" || fail "dashboard not restarted"
ok "rebuilds the worker image, keeps the previous one, restarts the dashboard"

[ "$(head_of "$T/github.git" main)" = "$V3" ] || fail "the new version was not pushed"
[[ "$out" != *"$TOKEN"* ]] || fail "token printed"
if grep -q "$TOKEN" "$L/.git/config"; then fail "token stored in git config"; fi
ok "pushes the installed version, without showing or storing the token"

: > "$CALLS"; : > "$SYSCALLS"
out="$(lab upgrade --rollback 2>&1)" || fail "rollback failed: $out"
[ "$(head_of "$L")" = "$V0" ] && [ ! -e "$L/VERSION" ] || fail "rollback did not bring the earlier version back"
grep -q '^tag lab-worker:previous lab-worker:latest$' "$CALLS" || fail "rollback did not put the earlier image back"
grep -q 'restart agent-lab-dashboard.service' "$SYSCALLS" || fail "rollback did not restart the dashboard"
[ "$(head_of "$T/github.git" main)" = "$V3" ] || fail "rollback rewrote the published history"
if lab upgrade --rollback >/dev/null 2>&1; then fail "a second rollback found something to undo"; fi
ok "rollback brings back the earlier version and image, leaves the published history alone"

echo 2 > "$T/work/VERSION"
agent "$(printf 'Bump\n\nCo-Authored-By: Claude <noreply@anthropic.com>')"
out="$(lab upgrade 2>&1)" && fail "accepted a commit message that LAB_UPGRADE_REFUSE forbids: $out"
[[ "$out" == *BLOCKED*LAB_UPGRADE_REFUSE* ]] || fail "refused message not explained: $out"
printf 'LAB_UPGRADE_REFUSE=co-authored-by\nLAB_GIT_COAUTHOR="Ana Example <ana@example.invalid>"\n' >> "$L/lab.conf.local"
[[ "$(lab upgrade 2>&1)" == *"also matches the line that LAB_GIT_COAUTHOR puts on every commit"* ]] \
  || fail "a refusal that catches the human's own line on every commit is not pointed out"
mkdir "$T/work/.lab"; touch "$T/work/.lab/bootstrapped"
# The project has a workspace, so its code repository refuses such a main by itself.
git -C "$T/work" add -A; git -C "$T/work" commit -q -m "Worker team files"
out="$(git -C "$T/work" push origin HEAD:main 2>&1)" && fail "a project with a workspace took a worker team's files into main"
[[ "$out" == *"main is the delivered code"* ]] || fail "the refused push is not explained to the agent: $out"
git -C "$T/work" reset -q --soft HEAD~1
# A project from before workspaces has no such guard: the upgrade itself must still refuse.
rm "$L/projects/agent-lab/upstream.git/hooks/pre-receive"
agent "Worker team files"
out="$(lab upgrade 2>&1)" && fail "accepted a project carrying worker team files: $out"
[[ "$out" == *"worker team's files"* ]] || fail "worker team files not explained: $out"
echo hotfix > "$L/HOTFIX"; git -C "$L" add HOTFIX; git -C "$L" commit -q -m "fix made outside the project"
out="$(lab upgrade 2>&1)" && fail "accepted a project that lacks the installed version: $out"
[[ "$out" == *"does not contain the installed version"* ]] || fail "missing commits not explained: $out"
[ ! -e "$L/VERSION" ] || fail "a blocked upgrade changed the lab"
ok "explains why a version can't be installed: forbidden message, worker files, missing commits"

echo "PASS $passed/11"
