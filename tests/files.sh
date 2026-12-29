#!/usr/bin/env bash
# Tests the project documents folder: "./lab files", the read-only /files mount, and how
# agents are told about it. Stub docker. Run: tests/files.sh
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

mkdir -p "$T/lab/secrets"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
echo 'ANTHROPIC_API_KEY=test' > "$T/lab/secrets/worker.env"
# Containers exist once "run" was called; they have the mounts listed in $CALLS.mounts.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  ps) [ -e "$CALLS.created" ] && echo c1 ;;
  inspect) [ "$2" = -f ] && { [ -e "$CALLS.created" ] || exit 1; case "$3" in *Mounts*) cat "$CALLS.mounts" ;; *) echo running ;; esac; } ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset LAB_ROOT
lab() { "$T/lab/lab" "$@"; }
. "$SRC/tests/origins.inc"
F="$T/lab/projects/demo/files"
printf '/login\n/files\n' > "$CALLS.mounts"

lab new demo --spec "$SRC/templates/SPEC.example.md" --agents 1 >/dev/null 2>&1 || fail "lab new failed"
[[ "$(grep '^run ' "$CALLS")" == *"-v $F:/files:ro "* ]] || fail "a worker container does not get the documents read-only: $(grep '^run ' "$CALLS")"
[ -d "$F" ] || fail "the documents folder was not created"
rm -f "$CALLS.created"; : > "$CALLS"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
[[ "$(grep '^run ' "$CALLS")" == *"-v $F:/files:ro "* ]] || fail "the chat container does not get the documents read-only"
ok "every container of a project gets its documents folder, read-only"

out="$(lab files demo 2>&1)" || fail "lab files failed: $out"
[[ "$out" == *"$F"* && "$out" == *"no documents yet"* && "$out" == *"/files"* ]] || fail "lab files does not say where documents go: $out"
mkdir -p "$F/papers"; head -c 3000 /dev/zero > "$F/papers/survey.pdf"; echo hi > "$F/notes.txt"
out="$(lab files demo 2>&1)"
[[ "$out" == *"papers/survey.pdf"* && "$out" == *"notes.txt"* && "$out" == *"3.0K"* && "$out" != *"no documents yet"* ]] || fail "lab files does not list the documents: $out"
[[ "$out" != *"created before"* ]] || fail "containers that have the folder were reported as lacking it: $out"
ok "lab files says where documents go and lists them"

echo /login > "$CALLS.mounts"
out="$(lab files demo 2>&1)"
[[ "$out" == *"created before"* && "$out" == *"./lab chat-stop demo"* ]] || fail "no hint that older containers must be recreated: $out"
if lab files nosuch >/dev/null 2>&1; then fail "lab files accepted an unknown project"; fi
ok "says when running containers were created before the folder existed"

git -C "$T/lab/projects/demo/view" pull -q 2>/dev/null || true
[ -z "$(git -C "$T/lab/projects/demo/view" ls-files | grep survey || true)" ] || fail "documents ended up in git"
ok "documents stay out of the project's repository"

# What agents are told, with the functions of worker/loop.sh run on their own.
fns="$(sed -n -e '/^files_line() {$/,/^}$/p' -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' -e '/^  chat_notes() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"files_line()"* && "$fns" == *"chat_notes()"* ]] || fail "files_line or chat_notes not found in worker/loop.sh"
eval "$fns"
grep -q '^\$(files_line)$' "$SRC/worker/loop.sh" || fail "the session header no longer carries the documents line"
mkdir "$T/nofiles"
[ -z "$(FILES="$T/nofiles" files_line)" ] || fail "a project without documents gets a line about them"
line="$(FILES="$F" files_line)"
[[ "$line" == *"2 document(s)"* && "$line" == *"$F"* ]] || fail "workers are not told about the documents: $line"
ok "a worker session is told about documents only when there are some"

H="$T/home"; mkdir -p "$H/.claude"; echo "my own note" > "$H/.claude/CLAUDE.md"
HOME="$H" PROJECT=demo FILES="$F" chat_notes; HOME="$H" PROJECT=demo FILES="$F" chat_notes
[ "$(grep -c -- "$F" "$H/.claude/CLAUDE.md")" = 1 ] && grep -q "my own note" "$H/.claude/CLAUDE.md" || fail "the chat agent's memory file: $(cat "$H/.claude/CLAUDE.md")"
HOME="$T/home2" PROJECT=demo FILES="$T/missing" chat_notes
! grep -q -- "$T/missing" "$T/home2/.claude/CLAUDE.md" || fail "a note about documents without the folder"
ok "a chat agent is told once, in its own memory file, next to what is there"

echo "PASS $passed/6"
