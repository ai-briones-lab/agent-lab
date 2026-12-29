#!/usr/bin/env bash
# Tests "./lab link": the human types "lab" in any directory instead of "./lab" in the lab's.
# Run: tests/link.sh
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

mkdir -p "$T/lab/projects/demo/upstream.git" "$T/home" "$T/elsewhere"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$T/docker"
export HOME="$T/home" LAB_DOCKER="$T/docker"
unset LAB_ROOT LAB_BIN_DIR
BIN="$HOME/.local/bin"
BASE_PATH="/usr/local/bin:/usr/bin:/bin"

out="$(cd "$T/lab" && PATH="$BIN:$BASE_PATH" ./lab link 2>&1)" || fail "lab link failed: $out"
[ -L "$BIN/lab" ] && [ "$(readlink -f "$BIN/lab")" = "$(readlink -f "$T/lab/lab")" ] || fail "no link to the lab in ~/.local/bin: $out"
[[ "$out" == *"'lab' now runs"* && "$out" != *"not on your PATH"* ]] || fail "unexpected message: $out"
ok "links the command into ~/.local/bin"

out="$(cd "$T/elsewhere" && PATH="$BIN:$BASE_PATH" lab list 2>&1)" || fail "lab failed from another directory: $out"
[ "$out" = demo ] || fail "'lab' typed elsewhere does not see this lab's projects: $out"
out="$(cd "$T/elsewhere" && PATH="$BIN:$BASE_PATH" lab help 2>&1)" || fail "lab help failed through the link"
[[ "$out" == *"lab link"* ]] || fail "help does not mention lab link"
[ "$(cd "$T/lab" && ./lab list)" = demo ] || fail "./lab stopped working"
ok "'lab' typed in another directory runs this lab, and ./lab still works"

out="$(cd "$T/elsewhere" && PATH="$BIN:$BASE_PATH" lab link 2>&1)" || fail "a second lab link failed: $out"
[[ "$out" == *"already runs this lab"* ]] || fail "a second lab link did not say that nothing was to do: $out"
ok "running it again changes nothing"

out="$(cd "$T/lab" && PATH="$BASE_PATH" ./lab link 2>&1)" || fail "lab link failed with the directory off PATH: $out"
[[ "$out" == *"not on your PATH"* && "$out" == *"$BIN"* ]] || fail "no hint about PATH: $out"
ok "says what to do when the directory is not on PATH"

rm "$BIN/lab"; echo other > "$BIN/lab"
if out="$(cd "$T/lab" && PATH="$BIN:$BASE_PATH" ./lab link 2>&1)"; then fail "replaced a file that is not ours: $out"; fi
[ "$(cat "$BIN/lab")" = other ] && [[ "$out" == *"already exists"* ]] || fail "a foreign 'lab' was touched or not explained: $out"
rm "$BIN/lab"; ln -s "$T/nowhere/lab" "$BIN/lab"
if out="$(cd "$T/lab" && PATH="$BIN:$BASE_PATH" ./lab link 2>&1)"; then fail "replaced a link to another lab: $out"; fi
[ "$(readlink "$BIN/lab")" = "$T/nowhere/lab" ] || fail "a link to another lab was changed"
ok "never replaces a 'lab' that is something else"

rm "$BIN/lab"
out="$(cd "$T/lab" && LAB_BIN_DIR="$T/bin2" PATH="$T/bin2:$BASE_PATH" ./lab link 2>&1)" || fail "LAB_BIN_DIR refused: $out"
[ -L "$T/bin2/lab" ] && [ ! -e "$BIN/lab" ] || fail "LAB_BIN_DIR not used"
ok "LAB_BIN_DIR chooses another directory"

out="$(cd "$T/lab" && PATH="$BASE_PATH" ./lab doctor 2>&1 || true)"
[[ "$out" == *"./lab link"* ]] || fail "doctor does not say that 'lab' is not a command yet: $out"
out="$(cd "$T/lab" && PATH="$T/bin2:$BASE_PATH" ./lab doctor 2>&1 || true)"
[[ "$out" != *"./lab link"* ]] || fail "doctor still asks for ./lab link once the command exists: $out"
ok "doctor says when 'lab' is not a command yet"

grep -q '^\./lab link ||' "$SRC/setup.sh" || fail "setup.sh does not install the command"
ok "setup.sh installs it"

echo "PASS $passed/8"
