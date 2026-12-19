#!/usr/bin/env bash
# Tests the control room's local commands: slash commands that the plugin .claude/lab-local
# answers with the output of a "./lab" command, so the prompt never reaches the model.
# The plugin itself runs inside Claude Code, so what is checked here is what surrounds it:
# that the control room loads it, what it may run, and the fallback when it is not loaded.
# Run: tests/localcmd.sh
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

P="$SRC/.claude/lab-local"
python3 - "$P" <<'PY' || fail "the plugin .claude/lab-local is not complete"
import json, os, sys
p = sys.argv[1]
assert json.load(open(p + "/.claude-plugin/plugin.json"))["name"] == "lab-local"
for m in json.load(open(p + "/hooks/hooks.json"))["modules"]:
    assert os.path.isfile(os.path.join(p, "hooks", m)), m
PY
ok "the plugin has its manifest and its module"

# The earlier way, a UserPromptExpansion hook, blocked the prompt and showed its output as
# a warning that the Claude app does not draw: the command then answered nothing at all.
python3 - "$SRC/.claude/settings.json" <<'PY' || fail "settings.json: the hook is back, or the permissions are gone"
import json, sys
s = json.load(open(sys.argv[1]))
assert "UserPromptExpansion" not in s.get("hooks", {})
assert s["permissions"]["deny"] and s["permissions"]["ask"] and s["permissions"]["allow"]
# What throws work away or makes a repository is the human's to approve, on their phone.
for rule in ("Bash(./lab chat-stop *--force*)", "Bash(./lab publish *--create*)", "Bash(./lab publish *--public*)", "Bash(./lab key *--add*)", "Bash(./lab github *)", "Bash(./lab podman * on*)", "Bash(./lab origins *--retire*)", "Bash(./lab rm *)"):
    assert rule in s["permissions"]["ask"], rule
PY
ok "no hook blocks the commands, and the permissions are still there"

# A plugin command skips the permission list: it may only run a "./lab" command that changes
# nothing, with the typed arguments passed without a shell.
M="$P/hooks/register.ts"
names="$(grep -oE "^  '[a-z0-9-]+': \{ sub: '[a-z]+'" "$M" | sed -E "s/^  '([a-z0-9-]+)': \{ sub: '([a-z]+)'/\1 \2/")"
[ -n "$names" ] || fail "no commands found in $M"
while read -r n sub; do
  case "$sub" in status|logs|help|doctor) ;; *) fail "/$n runs './lab $sub', which is not a read-only command" ;; esac
  skill="$SRC/.claude/skills/$n/SKILL.md"
  [ -f "$skill" ] || fail "/$n has no stub skill: where the plugin is not loaded, the command would not exist"
  grep "^disable-model-invocation: true" "$skill" >/dev/null || fail "the stub skill of /$n is loaded into the model's context"
done <<<"$names"
[ "$(grep -c 'process\.run(' "$M")" -eq 1 ] && grep -F "\$.process.run(['./lab', c.sub, ...argv]" "$M" >/dev/null \
  || fail "the plugin runs something else than ./lab <sub> <arguments>"
! grep -E '\$\.(fs|model|tool|agent)\b|process\.spawn' "$M" >/dev/null || fail "the plugin does more than run a command"
ok "each command only reads, and has a stub skill to fall back on"

# The control room hands the plugin to its sessions through the environment.
mkdir -p "$T/lab/.claude" "$T/bin" "$T/home"
cp "$SRC/lab" "$T/lab/"; cp -r "$P" "$T/lab/.claude/"; : > "$T/lab/lab.conf"
printf '#!/bin/sh\necho "$CLAUDE_CODE_PLUGIN_DIRS" > "%s"\nsleep 30\n' "$T/seen" > "$T/bin/claude"
chmod +x "$T/bin/claude"
(unset LAB_ROOT; HOME="$T/home" PATH="$T/bin:$PATH" CLAUDE_CODE_PLUGIN_DIRS=/some/other \
  timeout 5 "$T/lab/lab" control --foreground >/dev/null 2>&1) || true
[ "$(cat "$T/seen" 2>/dev/null)" = "$T/lab/.claude/lab-local:/some/other" ] \
  || fail "the control room's sessions do not get the plugin: '$(cat "$T/seen" 2>/dev/null)'"
ok "the control room loads the plugin, beside the ones already set"

# The control room's CLAUDE.md is loaded in every one of its sessions: procedures are skills,
# which load when their command comes up. The table in CLAUDE.md and the folders must agree.
C="$SRC/CLAUDE.md"
[ "$(wc -c < "$C")" -le 12000 ] || fail "CLAUDE.md is over 12000 bytes: a procedure that is used now and then belongs in a skill (.claude/skills/)"
table="$(grep -oE '\| `lab-[a-z-]+` \|$' "$C" | grep -oE 'lab-[a-z-]+' | sort)"
[ -n "$table" ] || fail "CLAUDE.md names no skills"
for n in $table; do
  f="$SRC/.claude/skills/$n/SKILL.md"
  [ -f "$f" ] && [ "$(sed -n 1p "$f")" = "---" ] && grep -qx "name: $n" "$f" && grep -q '^description: .\{40,\}' "$f" \
    || fail "the skill $n that CLAUDE.md names is missing, or has no name and description"
  ! grep -q '^disable-model-invocation' "$f" || fail "the control room could not load the skill $n by itself"
done
have="$(cd "$SRC/.claude/skills" && grep -L '^disable-model-invocation: true' */SKILL.md | sed 's|/SKILL.md||' | sort)"
[ "$have" = "$table" ] || fail "skills and the table in CLAUDE.md differ: table '$table', folders '$have'"
# What must hold before any skill is loaded stays in CLAUDE.md.
for must in 'secrets/' 'auth set' 'approval prompt' "projects/<name>/work" 'dangerously-skip-permissions'; do
  grep -qF -- "$must" "$C" || fail "CLAUDE.md lost a rule that holds in every session: $must"
done
ok "the control room's procedures are skills that its CLAUDE.md names, and the rules stay in CLAUDE.md"

echo "PASS $passed"
