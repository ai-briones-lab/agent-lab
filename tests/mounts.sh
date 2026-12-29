#!/usr/bin/env bash
# Tests that agent containers get the shared repo read-only except objects/ and refs/,
# with a stub docker that records how containers are created. Run: tests/mounts.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }
# In a pipe, plain grep and not "grep -q": -q stops reading at the first match, and the
# command before it then fails on the closed pipe every now and then.

mkdir -p "$T/lab/secrets"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
echo 'ANTHROPIC_API_KEY=test' > "$T/lab/secrets/worker.env"
printf '#!/usr/bin/env bash\necho "$*" >> "$CALLS"\n[ "$1 $2" = "inspect -f" ] && exit 1\nexit 0\n' > "$T/docker"
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
U="$T/lab/projects/demo/upstream.git"

check_mounts() { # check_mounts <docker run line>
  [[ "$1" == *"-v $U:/upstream:ro "* ]] || fail "shared repo not read-only: $1"
  [[ "$1" == *"-v $U/objects:/upstream/objects "* && "$1" == *"-v $U/refs:/upstream/refs "* ]] \
    || fail "objects/ and refs/ must stay writable so agents can push: $1"
  [[ "$1" != *"$U:/upstream "* ]] || fail "shared repo also mounted read-write: $1"
}

"$T/lab/lab" new demo --spec "$SRC/templates/SPEC.example.md" --agents 2 >/dev/null 2>&1 || fail "lab new failed"
[ "$(grep -c '^run ' "$CALLS")" = 2 ] || fail "expected two worker containers"
while read -r line; do check_mounts "$line"; done < <(grep '^run ' "$CALLS")
ok "worker containers cannot write the shared repo's config or hooks"

[ "$(cat "$U/HEAD")" != "ref: refs/heads/main" ] || fail "HEAD names main: agents' pushes would need to lock the read-only HEAD"
[ "$(git -C "$T/lab/projects/demo/view" symbolic-ref --short HEAD)" = main ] || fail "the human's view is not on main"
git -C "$T/lab/projects/demo/view" commit -q --allow-empty -m "from the human"
git -C "$T/lab/projects/demo/view" push -q origin HEAD:main || fail "the human side cannot push to main"
git --git-dir "$U" log --format=%s main | grep >/dev/null "from the human" || fail "the push did not reach main"
ok "pushes to main do not need the shared repo's HEAD"

if command -v python3 >/dev/null; then
  "$T/lab/lab" status demo | grep >/dev/null 'from the human' || fail "status does not show main's commits"
  ok "status reads main although HEAD is parked"
else
  echo "skip status reads main although HEAD is parked (no python3 here)"
fi

echo 'ref: refs/heads/main' > "$U/HEAD"   # a project created by an older kit
"$T/lab/lab" stop demo >/dev/null 2>&1; "$T/lab/lab" start demo >/dev/null 2>&1 || fail "lab start failed"
[ "$(cat "$U/HEAD")" != "ref: refs/heads/main" ] || fail "start did not fix an older project's HEAD"
ok "starting an older project moves its HEAD off main"

: > "$CALLS"
"$T/lab/lab" chat demo >/dev/null 2>&1 || fail "lab chat failed"
check_mounts "$(grep '^run ' "$CALLS")"
ok "the chat container cannot either"

# The control room reads project files through "lab view", with no git permission of its own.
W="$T/agent"; git clone -q -b main "$U" "$W"
echo "from an agent" > "$W/RESULT.md"; git -C "$W" add RESULT.md; git -C "$W" commit -q -m "agent result"; git -C "$W" push -q origin HEAD:main
echo scribble >> "$T/lab/projects/demo/view/NOTES.md"
out="$("$T/lab/lab" view demo 2>&1)" || fail "lab view failed: $out"
[ "$(cat "$T/lab/projects/demo/view/RESULT.md")" = "from an agent" ] || fail "lab view did not bring the view up to date"
[ -z "$(git -C "$T/lab/projects/demo/view" status --porcelain)" ] || fail "lab view left changes in the view"
[[ "$out" == *"projects/demo/view/"* && "$out" == *"agent result"* ]] || fail "lab view does not say where the files are and how recent: $out"
if "$T/lab/lab" view nosuch >/dev/null 2>&1; then fail "lab view accepted an unknown project"; fi
! grep -q 'Bash(git' "$SRC/.claude/settings.json" || fail "the control room is allowed git commands again: lab view is there for reading"
grep -q '"Bash(./lab \*)"' "$SRC/.claude/settings.json" || fail "the control room may no longer run ./lab"
ok "lab view brings the human's clone up to date, and the control room needs no git"

echo "PASS $passed"
