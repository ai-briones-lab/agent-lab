#!/usr/bin/env bash
# Item 6: the commit hook chains to a project's own commit-msg hook or core.hooksPath (husky style).
SRC="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
eval "$(sed -n '/^commit_hook() {$/,/^}$/p' "$SRC/worker/loop.sh")"
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_CONFIG_GLOBAL
export HOME="$T/home" GIT_CONFIG_NOSYSTEM=1; mkdir -p "$HOME"
git config --global user.name demo/agent-1; git config --global user.email agent-1@lab.local
git config --global init.defaultBranch main
export LAB_GIT_COAUTHOR="Ana Example <1+ana@users.noreply.example.invalid>" MODEL=opus
msg() { git -C "$1" log -1 --format=%B; }
both() { [[ "$(msg "$1")" == *"Assisted-by: Claude (opus)"*"Co-authored-by: Ana Example"* ]] || fail "$2: attribution lines missing: $(msg "$1")"; }

# 1. a hook of its own in .git/hooks: it runs, and a failing one still stops the commit
git init -q "$T/own"; cd "$T/own"
printf '#!/bin/sh\necho ran >> "$(git rev-parse --git-dir)/own-ran"\ngrep -q WIP "$1" && exit 1\nexit 0\n' > .git/hooks/commit-msg; chmod +x .git/hooks/commit-msg
commit_hook "$T/own" 2>/dev/null
echo 1 > f; git add f; git commit -q -m "Add f" || fail "commit with own hook failed"
both . "own hook"; [ -s .git/own-ran ] || fail "the project's own commit-msg hook did not run"
commit_hook "$T/own" 2>/dev/null; echo 2 > f; git commit -q -am "Again" || fail "second start broke the chain"
[ "$(wc -l < .git/own-ran)" = 2 ] || fail "own hook not run after the hook was installed again"
echo 3 > f; git commit -q -am "WIP stuff" 2>/dev/null && fail "the project's hook could not refuse a commit"

# 2. husky style: core.hooksPath into the work tree, hook edits the message
git init -q "$T/husky"; cd "$T/husky"; mkdir -p .husky/_
printf '#!/bin/sh\nprintf "Hooked: yes\\n" >> "$1"\n' > .husky/_/commit-msg
printf '#!/bin/sh\ntouch "$(git rev-parse --git-dir)/pre-ran"\n' > .husky/_/pre-commit
chmod +x .husky/_/*; git config core.hooksPath .husky/_
commit_hook "$T/husky" 2>/dev/null; commit_hook "$T/husky" 2>/dev/null   # twice: idempotent
echo 1 > f; git add f; git commit -q -m "Add f" || fail "commit with hooksPath failed"
both . "hooksPath"; [[ "$(msg .)" == *"Hooked: yes"* ]] || fail "the hook in core.hooksPath did not run: $(msg .)"
[ -e .git/pre-ran ] || fail "the project's pre-commit hook in core.hooksPath did not run"
[ "$(git config --local lab.hookspath)" = .husky/_ ] || fail "the project's hooks path was lost"
echo ok
