#!/usr/bin/env bash
# Tests the move of a workspace's scripts and rules out of .claude/ (plain_folders in
# worker/loop.sh): a workspace from before gets /work/scripts and /work/rules with links
# from .claude/, its old paths still work, and nothing else of it is touched.
# Run: tests/folders.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n[user]\n\tname = demo/agent-0\n\temail = agent-0@lab.local\n' > "$T/gitconfig"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

fns="$(sed -n '/^  plain_folders() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"plain_folders() {"* ]] || fail "plain_folders not found in worker/loop.sh"
eval "$fns"
# Before the start script, so that no job of the project runs yet, and in the chat agent's part.
line() { grep -n "$1" "$SRC/worker/loop.sh" | head -n 1 | cut -d: -f1; }
[ "$(line '^  plain_folders 2>>')" -gt "$(line '^if \[ "\${MODE:-}" = chat \]; then$')" ] && [ "$(line '^  plain_folders 2>>')" -lt "$(line '^  on_start 2>>')" ] \
  || fail "the move does not happen in the chat agent's loop before its start script"
move() { ( set +e +o pipefail; ROOT="$1" WORK="$1/repo" plain_folders ) 2> "$T/err"; }   # the loop runs without -e

old_ws() { # old_ws <folder>: a workspace as the lab made them before
  local w="$1"; git init -q "$w"
  mkdir -p "$w/.claude/agents" "$w/.claude/skills" "$w/.claude/scripts" "$w/.claude/rules" "$w/.agent" "$w/repo"
  touch "$w/.claude/agents/.gitkeep" "$w/.claude/skills/.gitkeep" "$w/.claude/scripts/.gitkeep" "$w/.claude/rules/.gitkeep"
  for d in agents skills scripts rules; do ln -s "../.claude/$d" "$w/.agent/$d"; done
  printf '/repo/\n' > "$w/.gitignore"; echo notes > "$w/CLAUDE.md"
  git -C "$w" add -A; git -C "$w" commit -q -m "workspace"
}

# --- a workspace with a start script, a rule, and work that is not committed
W="$T/w"; old_ws "$W"
printf '#!/bin/sh\necho started\n' > "$W/.claude/scripts/on-start"; chmod +x "$W/.claude/scripts/on-start"
echo "a rule" > "$W/.claude/rules/part.md"; git -C "$W" add -A; git -C "$W" commit -q -m "script and rule"
echo "# edited, not committed" >> "$W/.claude/scripts/on-start"; echo new > "$W/.claude/scripts/fresh.sh"
echo more >> "$W/CLAUDE.md"; echo staged > "$W/staged.txt"; git -C "$W" add staged.txt
ino="$(stat -c %i "$W/.claude/scripts/on-start")"
move "$W" || fail "the move failed: $(cat "$T/err")"
for d in scripts rules; do
  [ -d "$W/$d" ] && [ ! -L "$W/$d" ] || fail "$d is not an ordinary folder of the workspace"
  [ "$(readlink "$W/.claude/$d")" = "../$d" ] || fail ".claude/$d is not a link to it"
  [ "$(readlink "$W/.agent/$d")" = "../$d" ] || fail ".agent/$d still leads into .claude/"
done
[ "$(stat -c %i "$W/scripts/on-start")" = "$ino" ] && [ -x "$W/.claude/scripts/on-start" ] && [ "$("$W/.claude/scripts/on-start")" = started ] \
  || fail "the start script is not the same file, or does not run by its old path"
grep -q 'not committed' "$W/scripts/on-start" && [ -f "$W/.claude/scripts/fresh.sh" ] && [ "$(cat "$W/.claude/rules/part.md")" = "a rule" ] || fail "what was in the folders did not come along"
[ "$(readlink "$W/.agent/skills")" = ../.claude/skills ] && [ -d "$W/.claude/skills" ] && [ ! -L "$W/.claude/skills" ] || fail "skills were touched"
ok "scripts and rules become folders of the workspace, with their content as it was, and every old path leads to them"

[ "$(git -C "$W" log -1 --format='%an <%ae>')" = "Agent Lab <lab@lab.local>" ] || fail "the move is not committed as the lab's: $(git -C "$W" log -1 --format='%an %s')"
! git -C "$W" log -1 --format=%B | grep -qi 'assisted-by' || fail "the lab's commit names a model"
[ "$(git -C "$W" status --porcelain | sort | tr '\n' ' ')" = " M CLAUDE.md A  staged.txt " ] || fail "the commit took, or left, something else: $(git -C "$W" status --porcelain)"
[ "$(git -C "$W" show --format= --no-renames --name-only HEAD | sort | tr '\n' ' ')" = ".agent/rules .agent/scripts .claude/rules .claude/rules/.gitkeep .claude/rules/part.md .claude/scripts .claude/scripts/.gitkeep .claude/scripts/on-start rules/.gitkeep rules/part.md scripts/.gitkeep scripts/fresh.sh scripts/on-start " ] \
  || fail "the commit is not exactly the move: $(git -C "$W" show --format= --no-renames --name-only HEAD | tr '\n' ' ')"
ok "the move is one commit of the lab's, of those paths alone: other changes stay as they were"

n="$(git -C "$W" rev-list --count HEAD)"; move "$W" || fail "a second run failed"
[ "$(git -C "$W" rev-list --count HEAD)" = "$n" ] && [ ! -s "$T/err" ] || fail "a second start changed something: $(cat "$T/err")"
git clone -q "$W" "$T/clone" && [ -L "$T/clone/.claude/scripts" ] && [ -x "$T/clone/.claude/scripts/on-start" ] || fail "another clone of the workspace does not get the layout"
ok "a second start changes nothing, and other clones of the workspace get the layout from git"

# --- an earlier workspace without rules, and one moved by hand already
W="$T/w2"; old_ws "$W"; rm -r "$W/.claude/rules" "$W/.agent/rules"; git -C "$W" add -A; git -C "$W" commit -q -m "no rules"
move "$W"; [ -f "$W/rules/.gitkeep" ] && [ "$(readlink "$W/.claude/rules")" = ../rules ] && [ ! -e "$W/.agent/rules" ] && [ -z "$(git -C "$W" status --porcelain)" ] \
  || fail "a workspace without rules did not get the folder and its link: $(git -C "$W" status --porcelain)"
W="$T/w3"; old_ws "$W"
for d in scripts rules; do mv "$W/.claude/$d" "$W/$d"; ln -s "../$d" "$W/.claude/$d"; ln -sfn "../$d" "$W/.agent/$d"; done
git -C "$W" add -A; git -C "$W" commit -q -m "moved by the agent"; n="$(git -C "$W" rev-parse HEAD)"
move "$W"; [ "$(git -C "$W" rev-parse HEAD)" = "$n" ] && [ -z "$(git -C "$W" status --porcelain)" ] && [ ! -s "$T/err" ] || fail "a workspace that has the layout was changed"
ok "a workspace without rules gets them, and one that was moved by hand is left as it is"

# --- a workspace with a scripts/ of its own, and places that are no workspace
W="$T/w4"; old_ws "$W"; mkdir "$W/scripts"; echo mine > "$W/scripts/tool.sh"; echo x > "$W/.claude/scripts/on-start"
n="$(git -C "$W" rev-list --count HEAD)"; move "$W"
[ -d "$W/.claude/scripts" ] && [ ! -L "$W/.claude/scripts" ] && [ "$(ls "$W/scripts")" = tool.sh ] && [ "$(readlink "$W/.agent/scripts")" = ../.claude/scripts ] || fail "a scripts/ of the project's own was not left alone"
grep -q "scripts exists already" "$T/err" || fail "nothing says that scripts/ was taken: $(cat "$T/err")"
[ -L "$W/.claude/rules" ] && [ "$(git -C "$W" rev-list --count HEAD)" = "$((n + 1))" ] || fail "the rules did not move beside a scripts/ that stayed"
W="$T/w5"; git init -q "$W"; mkdir -p "$W/.claude/scripts"; echo x > "$W/.claude/scripts/a"
( set +e; ROOT="$W" WORK="$W" plain_folders ) 2> "$T/err"; [ -d "$W/.claude/scripts" ] && [ ! -L "$W/.claude/scripts" ] && [ ! -e "$W/scripts" ] || fail "a project without a workspace had folders put into its code"
ok "a scripts/ of the project's own stays, with a line in the log, and code without a workspace is never touched"

# --- a new workspace is made in this layout, and the agent is told
grep -q 'ln -s ../scripts "$r/.claude/scripts"; ln -s ../rules "$r/.claude/rules"' "$SRC/lab" || fail "lab does not make a new workspace with the links"
! grep -q '\.agent' "$SRC/templates/WORKSPACE.md" || fail "the workspace's first CLAUDE.md still sends writes through .agent/"
! grep -rq 'need no prompt\|needs no prompt' "$SRC/worker/loop.sh" "$SRC/templates" "$SRC/lab" || fail "something still says that a write through .agent/ needs no prompt"
ok "a new workspace starts in this layout, and nothing says any more that .agent/ avoids the prompt"

echo "PASS $passed"
