#!/usr/bin/env bash
# Tests the control room's local commands: slash commands that a hook runs as a script,
# so the prompt never reaches the model. The hook is fed the JSON Claude Code would send.
# Run: tests/localcmd.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

# A throwaway lab whose "lab" only says how it was called and from where.
mkdir -p "$T/lab" "$T/elsewhere"
cp -r "$SRC/.claude" "$T/lab/"
printf '#!/bin/sh\necho "lab called: $*"\necho "in: $PWD"\n' > "$T/lab/lab"
chmod +x "$T/lab/lab"
HOOK="$T/lab/.claude/hooks/local-cmd.sh"
CMDS="$T/lab/.claude/local-commands"

# hook <name> <args>: sets $out (stdout), $err (stderr) and $rc as Claude Code would see them
hook() {
  local json
  json="$(python3 -c 'import json,sys; print(json.dumps({"hook_event_name":"UserPromptExpansion","expansion_type":"slash_command","command_name":sys.argv[1],"command_args":sys.argv[2],"cwd":sys.argv[3]}))' "$1" "$2" "$T/elsewhere")"
  rc=0
  out="$(cd "$T/elsewhere" && "$HOOK" <<<"$json" 2>"$T/err")" || rc=$?
  err="$(cat "$T/err")"
}

# What Claude Code is told to run is the hook, for every typed command.
python3 - "$SRC/.claude/settings.json" <<'PY' || fail "settings.json does not register the hook for every typed command"
import json, sys
s = json.load(open(sys.argv[1]))
entries = s["hooks"]["UserPromptExpansion"]
assert any(e.get("matcher", "") == "" and any(h["type"] == "command" and h["command"].endswith("/.claude/hooks/local-cmd.sh") for h in e["hooks"]) for e in entries)
assert s["permissions"]["deny"] and s["permissions"]["ask"] and s["permissions"]["allow"]
PY
[ -x "$SRC/.claude/hooks/local-cmd.sh" ] || fail "the hook is not executable"
ok "the hook is registered and the permissions are still there"

hook lab-status ""
[ "$rc" -eq 2 ] || fail "/lab-status was not blocked (exit $rc): the prompt would reach the model"
[[ "$err" == *"lab called: status"* ]] || fail "/lab-status did not show ./lab status: $err"
[[ "$err" == *"in: $T/lab"* ]] || fail "the command did not run in the lab's directory: $err"
[ -z "$out" ] || fail "output on stdout would be added to the model's context: $out"
hook lab-status "demo"
[[ "$rc" -eq 2 && "$err" == *"lab called: status demo"* ]] || fail "/lab-status demo: exit $rc, $err"
ok "/lab-status runs ./lab status and blocks the prompt"

hook lab-logs "demo 2 -n 40"
[[ "$rc" -eq 2 && "$err" == *"lab called: logs demo 2 -n 40"* ]] || fail "/lab-logs: exit $rc, $err"
ok "/lab-logs passes its arguments on"

hook some-skill "whatever"
[[ "$rc" -eq 0 && -z "$out$err" ]] || fail "a command without a script must pass untouched: exit $rc, $out$err"
hook "plugin:lab-status" ""
[[ "$rc" -eq 0 && -z "$out$err" ]] || fail "a plugin's command must pass untouched: exit $rc, $out$err"
rc=0; out="$("$HOOK" <<<"not json" 2>&1)" || rc=$?
[[ "$rc" -eq 0 && -z "$out" ]] || fail "unreadable input must let the prompt through: exit $rc, $out"
ok "everything else goes to the model as before"

printf '#!/bin/sh\necho "ran outside"\n' > "$T/outside.sh"
hook "../../../outside" ""
[[ "$rc" -eq 0 && "$err" != *"ran outside"* ]] || fail "a name with a path ran a script outside local-commands"
ok "a command name cannot point outside local-commands"

printf 'echo "$# arguments"; for a in "$@"; do echo "[$a]"; done; echo "to stderr" >&2; exit 3\n' > "$CMDS/probe.sh"
hook probe 'one $(touch '"$T"'/pwned) ; * `id`'
[ "$rc" -eq 2 ] || fail "a failing command must still block the prompt (exit $rc)"
[ ! -e "$T/pwned" ] || fail "an argument was run as a command"
[[ "$err" == *'[$(touch'* && "$err" == *'[*]'* && "$err" == *'[`id`]'* ]] || fail "arguments were expanded instead of passed as typed: $err"
[[ "$err" == *"to stderr"* && "$err" == *"exit code 3"* ]] || fail "the command's errors and exit code are not shown: $err"
ok "arguments are never expanded, and a failure is shown"

mkdir -p "$T/nojq"
for b in bash python3 cat dirname sh; do ln -s "$(command -v "$b")" "$T/nojq/$b"; done
rc=0; err="$(PATH="$T/nojq" "$HOOK" <<<'{"command_name":"lab-status","command_args":"demo"}' 2>&1 >/dev/null)" || rc=$?
[[ "$rc" -eq 2 && "$err" == *"lab called: status demo"* ]] || fail "does not work without jq: exit $rc, $err"
ok "works without jq"

# Every local command has its entry in the / menu, kept out of the model's context, and
# only runs a "./lab" command that changes nothing.
rm "$CMDS/probe.sh"
for s in "$SRC"/.claude/local-commands/*.sh; do
  n="$(basename "$s" .sh)"
  skill="$SRC/.claude/skills/$n/SKILL.md"
  [ -f "$skill" ] || fail "/$n has no stub skill, so it is not in the / menu"
  grep "^disable-model-invocation: true" "$skill" >/dev/null || fail "the stub skill of /$n is loaded into the model's context"
  grep -E '^exec \./lab (status|logs|help|doctor)\b' "$s" >/dev/null || fail "/$n runs something else than a read-only ./lab command: hooks skip the permission list"
done
ok "each local command has a stub skill and only reads"

echo "PASS $passed"
