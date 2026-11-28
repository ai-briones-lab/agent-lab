#!/usr/bin/env bash
# Local commands: a slash command typed in the control room that has a script in
# .claude/local-commands/ is run here and its output shown, and the prompt is blocked,
# so it never reaches the model and uses no usage. Registered in .claude/settings.json
# as a UserPromptExpansion hook; reads that hook's JSON on stdin.
#
# A hook runs without any permission check: the allow/ask/deny list does not apply to
# these scripts. Only commands that change nothing belong in .claude/local-commands/.
set -u
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd) || exit 0
input=$(cat)

if command -v jq >/dev/null 2>&1; then
  name=$(jq -r '.command_name // ""' <<<"$input" 2>/dev/null)
  args=$(jq -r '.command_args // ""' <<<"$input" 2>/dev/null)
elif command -v python3 >/dev/null 2>&1; then
  field() { python3 -c 'import json,sys
try: v = json.load(sys.stdin).get(sys.argv[1]) or ""
except Exception: v = ""
print(v if isinstance(v, str) else "")' "$1" <<<"$input"; }
  name=$(field command_name); args=$(field command_args)
else
  exit 0
fi

# The name becomes a file name: nothing but a plain command name gets that far.
[[ "$name" =~ ^[a-z0-9][a-z0-9-]*$ ]] || exit 0
script="$root/.claude/local-commands/$name.sh"
[ -f "$script" ] || exit 0

# Arguments are split on spaces and passed as they are: no quoting, no expansion.
read -r -a argv <<<"$args"
cd "$root" || exit 0
bash "$script" "${argv[@]}" >&2 2>&1 </dev/null
rc=$?
[ "$rc" -eq 0 ] || echo "(/$name ended with exit code $rc)" >&2
exit 2
