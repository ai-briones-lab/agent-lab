#!/usr/bin/env bash
# Tests "./lab auth": which credential the worker agents get (plan or API key), with a stub
# docker that remembers the containers it was asked to create. Run: tests/auth.sh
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

mkdir -p "$T/lab" "$T/containers"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"

# The stub keeps one file per container: "<project> <agent> <auth label>".
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
D="$(dirname "$0")/containers"
case "$1" in
  run)
    name="" project="" agent="" auth=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2" ;;
        --label) case "$2" in lab.project=*) project="${2#*=}" ;; lab.agent=*) agent="${2#*=}" ;; lab.auth=*) auth="${2#*=}" ;; esac ;;
        --env-file) cp "$2" "$D/../env-of-last-run" ;;
      esac
      shift
    done
    echo "$project $agent $auth" > "$D/$name" ;;
  rm) shift; for c in "$@"; do rm -f "$D/$c"; done ;;
  inspect)
    [ -e "$D/$4" ] || exit 1
    case "$3" in *lab.auth*) cut -d' ' -f3 "$D/$4" ;; *) echo "${CONTAINER_STATE:-running}" ;; esac ;;
  ps)
    [ -z "${DOCKER_DOWN:-}" ] || exit 1
    for f in "$D"/*; do
      [ -e "$f" ] || continue
      read -r project agent auth < "$f"
      case "$*" in
        *"label=lab.project="*) [[ "$*" == *"label=lab.project=$project "* ]] || continue ;;
      esac
      case "$*" in
        *'{{.Names}}'*) printf '%s\t%s\trunning\tUp 1 hour\t%s\t%s\n' "$agent" "$(basename "$f")" "$auth" "${STUB_VERSION:-}" ;;
        *'{{.Label "lab.project"}}'*) echo "$project $agent $auth" ;;
        *-aq*) basename "$f" ;;
        *) echo "$agent" ;;
      esac
    done ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset CLAUDECODE   # the tests may be started from a Claude session; "auth set" refuses to run in one
lab() { "$T/lab/lab" "$@"; }
S="$T/lab/secrets"
PLAN=sk-ant-oat01-PLANSECRET API=sk-ant-api03-APISECRET
no_secret() { [[ "$1" != *PLANSECRET* && "$1" != *APISECRET* ]] || fail "a credential was printed: $1"; }

out="$(lab auth status 2>&1)" || fail "auth status failed on a new lab: $out"
[[ "$out" == *"plan token"*missing* && "$out" == *"API key"*missing* && "$out" == *"workers cannot start"* ]] \
  || fail "a new lab should report both credentials missing: $out"
[[ "$out" == *"./lab auth set plan"* ]] || fail "no hint how to store a credential: $out"
if lab auth plan >/dev/null 2>&1; then fail "switched to a credential that is not stored"; fi
[ ! -e "$S/worker.mode" ] || fail "a refused switch still recorded a mode"
ok "a new lab says what is missing and refuses to switch to it"

out="$(echo "$API" | lab auth set api 2>&1)" || fail "auth set api failed: $out"
no_secret "$out"
grep -qx "ANTHROPIC_API_KEY=$API" "$S/worker.env" || fail "the API key was not stored"
[ "$(stat -c %a "$S/worker.env")" = 600 ] || fail "secrets/worker.env must be private"
[[ "$out" == *"workers use the API key"* ]] || fail "the first credential stored should be the one in use: $out"
ok "stores a credential from standard input, privately, without printing it"

if echo "$PLAN" | CLAUDECODE=1 lab auth set plan >/dev/null 2>&1; then fail "auth set ran inside a Claude session"; fi
if echo "$API" | lab auth set plan >/dev/null 2>&1; then fail "an API key was accepted as plan token"; fi
if lab auth set plan "$PLAN" >/dev/null 2>&1; then fail "a credential was accepted on the command line"; fi
if echo 'x y; rm -rf /' | lab auth set plan >/dev/null 2>&1; then fail "junk was accepted as a credential"; fi
! grep -q CLAUDE_CODE_OAUTH_TOKEN "$S/worker.env" || fail "a refused credential was stored"
ok "refuses a chat session, the wrong kind of credential and the command line"

out="$(echo "$PLAN" | lab auth set plan 2>&1)" || fail "auth set plan failed: $out"
no_secret "$out"
grep -qx "CLAUDE_CODE_OAUTH_TOKEN=$PLAN" "$S/worker.env" && grep -qx "ANTHROPIC_API_KEY=$API" "$S/worker.env" \
  || fail "both credentials should stay stored"
[[ "$out" == *"workers use the API key"* ]] || fail "storing a second credential changed who pays: $out"
echo "sk-ant-oat01-PLANSECRET2" | lab auth set plan >/dev/null 2>&1 || fail "replacing a credential failed"
[ "$(grep -c CLAUDE_CODE_OAUTH_TOKEN "$S/worker.env")" = 1 ] || fail "replacing a credential left the old line"
ok "keeps both credentials, and storing one does not change who pays"

lab new demo --spec "$SRC/templates/SPEC.example.md" --agents 2 >/dev/null 2>&1 || fail "lab new failed"
run="$(grep '^run ' "$CALLS" | tail -n 1)"
[[ "$run" == *"--label lab.auth=api"* && "$run" == *"-e LAB_AUTH=api"* ]] || fail "the container is not marked with its mode: $run"
[[ "$run" != *"secrets/worker.env"* ]] || fail "the container got the file with both credentials: $run"
grep -q '^ANTHROPIC_API_KEY=' "$T/env-of-last-run" || fail "the worker did not get the API key"
! grep -q CLAUDE_CODE_OAUTH_TOKEN "$T/env-of-last-run" || fail "the worker also got the plan token"
ok "in api mode a worker receives the API key and nothing else"

: > "$CALLS"
out="$(lab auth plan 2>&1)" || fail "auth plan failed: $out"
no_secret "$out"
[[ "$out" == *"still running on the previous credential: demo"* && "$out" == *"./lab auth plan --restart"* ]] \
  || fail "switching should say that running agents keep their credential: $out"
! grep -q '^run \|^stop \|^rm ' "$CALLS" || fail "switching without --restart touched the containers"
out="$(lab auth status 2>&1)"
[[ "$out" == *"workers use your Claude plan"*"not a bill"* && "$out" == *"still running on the previous credential: demo"* ]] \
  || fail "status after the switch: $out"
ok "switching says clearly that running agents keep their credential"

if command -v python3 >/dev/null; then
  out="$(lab status 2>&1)"
  no_secret "$out"
  [[ "$out" == *"workers use your Claude plan"*"plan token stored"*"API key stored"* ]] || fail "status does not show the mode: $out"
  [[ "$out" == *"still on api until restarted"* ]] || fail "status does not flag agents on the previous credential: $out"
  lab status --json | python3 -c '
import json, sys
p = json.load(sys.stdin)[0]
assert p["auth"] == {"mode": "plan", "plan": True, "api": True}, p["auth"]
assert [a["auth"] for a in p["agents"]] == ["api", "api"], p["agents"]
' || fail "status --json does not carry the mode"
  ok "status shows the mode, what is stored, and agents still on the other credential"
  # Containers carry the version of the lab that created them: status names those from before an upgrade.
  [[ "$out" != *"before the last upgrade"* ]] || fail "a lab that is no git checkout cannot tell versions apart: $out"
  git -C "$T/lab" init -q; git -C "$T/lab" commit -q --allow-empty -m "installed version"
  out="$(lab status 2>&1)"
  [[ "$out" == *"2 agents started before the last upgrade"*"./lab stop demo and ./lab start demo"* ]] || fail "status does not name agents created by an earlier version: $out"
  out="$(STUB_VERSION="$(git -C "$T/lab" rev-parse --short=12 HEAD)" lab status 2>&1)"
  [[ "$out" != *"before the last upgrade"* ]] || fail "agents created by the installed version are marked as old: $out"
  rm -rf "$T/lab/.git"
  ok "status names the agents that were started before the last upgrade"
else
  echo "skip status shows the mode (no python3 here)"
fi

out="$(lab auth plan --restart 2>&1)" || fail "auth plan --restart failed: $out"
[ "$(grep -c '^run ' "$CALLS")" = 2 ] || fail "--restart should recreate both workers: $(cat "$CALLS")"
[[ "$(grep '^run ' "$CALLS" | tail -n 1)" == *"--label lab.auth=plan"* ]] || fail "restarted workers are not on the plan"
grep -q '^CLAUDE_CODE_OAUTH_TOKEN=' "$T/env-of-last-run" || fail "the restarted worker did not get the plan token"
! grep -q ANTHROPIC_API_KEY "$T/env-of-last-run" || fail "the restarted worker also got the API key"
[[ "$(lab auth status 2>&1)" != *"previous credential"* ]] || fail "status still reports agents on the old credential"
ok "--restart recreates the workers with the new credential only"

# A stopped container still holds the credential it was created with.
lab auth api >/dev/null 2>&1 || fail "auth api failed"
: > "$CALLS"
CONTAINER_STATE=exited lab start demo >/dev/null 2>&1 || fail "lab start failed"
grep -q '^rm lab-demo-1$' "$CALLS" && [ "$(grep -c '^run .*--label lab.auth=api' "$CALLS")" = 2 ] \
  || fail "a stopped container made for the other credential must be replaced, not started: $(cat "$CALLS")"
: > "$CALLS"
CONTAINER_STATE=exited lab start demo >/dev/null 2>&1 || fail "lab start failed"
grep -q '^start lab-demo-1$' "$CALLS" && ! grep -q '^run ' "$CALLS" || fail "a stopped container on the right credential is simply started: $(cat "$CALLS")"
ok "a stopped container is replaced when it was made for the other credential"

lab pause demo >/dev/null
lab auth plan --restart >/dev/null 2>&1 || fail "auth plan --restart failed on a paused project"
[ -e "$T/lab/projects/demo/control/PAUSE" ] || fail "--restart resumed a paused project"
lab resume demo >/dev/null
ok "--restart leaves a paused project paused"

out="$(DOCKER_DOWN=1 lab auth status 2>&1)" || fail "auth status fails when docker is not reachable: $out"
[[ "$out" == *"workers use your Claude plan"* ]] || fail "auth status without docker: $out"
ok "auth status works without docker"

out="$(lab doctor 2>&1 || true)"
no_secret "$out"
[[ "$out" == *"workers use the plan token: plan token stored, API key stored"* ]] || fail "doctor does not show the mode: $out"
ok "doctor shows the mode and what is stored"

# A lab set up before "lab auth" existed: one credential in worker.env, no mode recorded.
rm -f "$S/worker.mode"; echo "ANTHROPIC_API_KEY=$API" > "$S/worker.env"
[[ "$(lab auth status 2>&1)" == *"workers use the API key"* ]] || fail "an older lab with only an API key should stay on it"
ok "a lab with a single credential keeps using it"

echo "PASS $passed"
