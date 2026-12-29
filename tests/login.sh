#!/usr/bin/env bash
# Tests "./lab chat-login --all": one sign-in that brings every project's chat agent back,
# and the hint of "./lab status" that names it. The stub docker keeps containers as folders;
# the stub tmux is the sign-in, which succeeds when the code typed into it is "good".
#   $C/<container>/{state,version,model}   $C/<container>/ask: a "lab ask" is working there
#   $C/<container>/deaf: this container never takes up the login   $T/signed: the login is valid
#   $T/deaf-after-run: a container that is created is deaf too   $T/norun: none can be created
#   $C/<container>/hung: it does not answer whether an ask is working in it
# Run: tests/login.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab" "$T/c" "$T/bin" "$T/tmux"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
# The lab is a checkout, so that it has a version to mark its containers with.
git -C "$T/lab" init -q; git -C "$T/lab" add lab; git -C "$T/lab" commit -qm kit
VERSION="$(git -C "$T/lab" rev-parse --short=12 HEAD)"

cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
cmd="$1"; shift
case "$cmd" in
  image) ;;
  run)
    name="" version="" model=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift ;;
        --label) case "$2" in lab.version=*) version="${2#lab.version=}" ;; esac; shift ;;
        -e) case "$2" in MODEL=*) model="${2#MODEL=}" ;; esac; shift ;;
      esac
      shift
    done
    [ ! -e "$C/$name" ] || { echo "name in use" >&2; exit 125; }
    [ ! -e "$T/norun" ] || { echo "docker: no space left on device" >&2; exit 125; }
    mkdir -p "$C/$name"; echo running > "$C/$name/state"; echo "$version" > "$C/$name/version"; echo "$model" > "$C/$name/model"
    [ ! -e "$T/deaf-after-run" ] || touch "$C/$name/deaf" ;;
  ps)
    all="$* "
    for d in "$C"/*/; do
      [ -d "$d" ] || continue
      n="${d%/}"; n="${n##*/}"; p="${n#lab-}"; p="${p%-chat}"
      case "$all" in
        *"label=lab.project="*) [[ "$all" == *"label=lab.project=$p "* ]] || continue
          printf 'chat\t%s\t%s\t%s\t\t%s\n' "$n" "$(cat "$d/state")" "Up 2 hours" "$(cat "$d/version")" ;;
        *"label=lab.agent=chat"*) echo "$p" ;;
      esac
    done ;;
  stop) for a in "$@"; do [ ! -d "$C/$a" ] || echo exited > "$C/$a/state"; done ;;
  start) for a in "$@"; do [ ! -d "$C/$a" ] || echo running > "$C/$a/state"; done ;;
  rm) for a in "$@"; do [ "$a" = -f ] || rm -rf "${C:?}/$a"; done ;;
  inspect)
    [ "$1" = -f ] && [ -d "$C/$3" ] || exit 1
    case "$2" in *Mounts*) printf '%s\n' /login /work ;; *lab.version*) cat "$C/$3/version" ;; *) cat "$C/$3/state" ;; esac ;;
  exec)
    all=" $* "
    for a in "$@"; do case "$a" in lab-*-chat) c="$a" ;; esac; done
    [ "$(cat "$C/$c/state" 2>/dev/null)" = running ] || exit 1
    case "$all" in
      *" claude auth status "*) [ -e "$T/signed" ] && [ ! -e "$C/$c/deaf" ] || exit 1 ;;
      *" pgrep "*) [ ! -e "$C/$c/hung" ] || exit 126; [ -e "$C/$c/ask" ] || exit 1 ;;
    esac ;;
esac
exit 0
STUB
cat > "$T/bin/tmux" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$TMUX_CALLS"
cmd="$1"; shift
arg() { local want="$1"; shift; while [ $# -gt 1 ]; do [ "$1" != "$want" ] || { echo "$2"; return; }; shift; done; }
case "$cmd" in
  new-session) s="$(arg -s "$@")"; echo "Browser didn't open? Use the url below: https://claude.ai/oauth/authorize?code=true" > "$S/$s" ;;
  has-session) [ -e "$S/$(arg -t "$@")" ] ;;
  list-sessions) ls "$S" ;;
  capture-pane) cat "$S/$(arg -t "$@")" ;;
  kill-session) rm -f "$S/$(arg -t "$@")" ;;
  send-keys)
    case "$*" in
      *" -l good") touch "$T/signed" ;;
      *" -l "*) printf 'Invalid code\n[login finished]\n' >> "$S/$(arg -t "$@")" ;;
    esac ;;
esac
STUB
chmod +x "$T/docker" "$T/bin/tmux"
export T CALLS="$T/calls" C="$T/c" S="$T/tmux" TMUX_CALLS="$T/tmux-calls" LAB_DOCKER="$T/docker" PATH="$T/bin:$PATH"
export LAB_LOGIN_PAUSE=0 LAB_LOGIN_WAIT=0
: > "$TMUX_CALLS"
lab() { "$T/lab/lab" "$@"; }
made() { grep -c "^run .*--name lab-$1-chat " "$CALLS" || true; }   # how often its container was created

# Five projects: one as it should be, one from before the last upgrade, one from before it
# with a "lab ask" at work, one on the current image that does not take up the login, and
# one whose container was stopped.
for p in cur old busy stuck down; do lab chat "$p" --model "model-$p" >/dev/null 2>&1 || fail "lab chat $p failed"; done
[ "$(cat "$C/lab-cur-chat/version")" = "$VERSION" ] || fail "the stub did not record the version of a container"
echo before > "$C/lab-old-chat/version"; echo before > "$C/lab-busy-chat/version"
touch "$C/lab-busy-chat/ask" "$C/lab-stuck-chat/deaf"
echo exited > "$C/lab-down-chat/state"
echo '{"state":"needs-login","detail":"run ./lab chat-login cur","since":1}' > "$T/lab/projects/cur/logs/chat/state.json"

out="$(lab status cur 2>&1)" || fail "lab status failed: $out"
[[ "$out" == *"needs-login"*"./lab chat-login --all"* ]] || fail "status does not name the command that brings the agents back: $out"
[[ "$out" != *"chat-login cur"* ]] || fail "status still names the sign-in of one project: $out"
grep -q 'state needs-login "run ./lab chat-login --all"' "$SRC/worker/loop.sh" || fail "the container's own hint does not name --all"
ok "./lab status points a chat agent that needs a login to ./lab chat-login --all"

if out="$(lab chat-login --all --code good 2>&1)"; then fail "took a code although no sign-in was started: $out"; fi
[[ "$out" == *"no sign-in in progress"*"./lab chat-login --all"* ]] || fail "a code without a sign-in is not explained: $out"
[ ! -e "$T/signed" ] || fail "a code was typed somewhere although no sign-in was started"
ok "a code without a sign-in in progress is refused"

out="$(lab chat-login --all 2>&1)" || fail "chat-login --all failed: $out"
[[ "$out" == *"https://claude.ai/oauth/authorize"* ]] || fail "the link is not printed: $out"
[[ "$out" == *"./lab chat-login --all --code"* ]] || fail "not told how to give the code: $out"
[ "$(grep -c '^new-session' "$TMUX_CALLS")" = 1 ] || fail "not exactly one sign-in was started: $(cat "$TMUX_CALLS")"
grep '^new-session' "$TMUX_CALLS" | grep -q -e "-s lab-login-cur .*exec -it -e HOME=/home/chat lab-cur-chat claude auth login --claudeai" \
  || fail "the sign-in does not run in a chat container of the current image: $(cat "$TMUX_CALLS")"
[ "$(made old)" = 2 ] && [ "$(cat "$C/lab-old-chat/version")" = "$VERSION" ] || fail "the agent from before the upgrade was not recreated"
[ "$(cat "$C/lab-old-chat/model")" = model-old ] && grep -q '^CHAT_MODEL=model-old$' "$T/lab/projects/old/project.env" || fail "a recreated agent lost its model"
[ "$(made busy)" = 1 ] && [ "$(cat "$C/lab-busy-chat/version")" = before ] || fail "an agent with a ./lab ask at work was recreated"
[[ "$out" == *"busy: SKIPPED"*"./lab ask"* ]] || fail "the skipped agent is not named: $out"
[ "$(made cur)" = 1 ] && [ "$(made stuck)" = 1 ] && [ "$(made down)" = 1 ] || fail "an agent of the current image was recreated before the sign-in"
ok "--all recreates the agents from before the upgrade (not one with an ask at work) and prints one sign-in link"

out="$(lab chat-login --all 2>&1)" || fail "a second chat-login --all failed: $out"
[[ "$out" == *"https://claude.ai/oauth/authorize"*"waiting for its code"* ]] || fail "a waiting sign-in is not shown again: $out"
[ "$(grep -c '^new-session' "$TMUX_CALLS")" = 1 ] || fail "a second sign-in was started beside the waiting one"
ok "asked again, it shows the waiting sign-in instead of starting another"

if out="$(lab chat-login --all --code wrong 2>&1)"; then fail "a wrong code passed: $out"; fi
[[ "$out" == *"Invalid code"*"did not go through"* ]] || fail "a failed sign-in does not show what it said: $out"
[ "$(made stuck)" = 1 ] || fail "agents were recreated although the sign-in failed"
out="$(lab chat-login --all 2>&1)" || fail "chat-login --all after a failed sign-in failed: $out"
[ "$(grep -c '^new-session' "$TMUX_CALLS")" = 2 ] && [[ "$out" != *"Invalid code"* ]] || fail "a sign-in that ended is not replaced by a fresh one: $out"
ok "a sign-in that failed says so, and the next --all starts a fresh one"

out="$(lab chat-login --all --code good 2>&1)" || fail "chat-login --all --code failed: $out"
grep -q '^send-keys -t lab-login-cur -l good$' "$TMUX_CALLS" || fail "the code was not typed into the sign-in: $(cat "$TMUX_CALLS")"
[ -z "$(ls "$S")" ] || fail "the sign-in's tmux session was left behind"
line() { printf '%s\n' "$out" | grep "^  $1: "; }
[[ "$(line cur)" == "  cur: signed in" ]] || fail "wrong line for an agent that simply took the login: $(line cur)"
[ "$(made cur)" = 1 ] || fail "an agent of the current image that is signed in was recreated"
[[ "$(line old)" == "  old: signed in" ]] && [ "$(made old)" = 2 ] || fail "wrong line for the agent recreated earlier: $(line old)"
[[ "$(line stuck)" == *"signed in, recreated because it had not taken up the login"* ]] && [ "$(made stuck)" = 2 ] || fail "an agent still not signed in was not recreated: $out"
[[ "$(line busy)" == *"SKIPPED"*"./lab ask"*"before the last upgrade"*"./lab chat-login --all again"* ]] && [ "$(made busy)" = 1 ] || fail "the agent with an ask at work was not skipped and named: $out"
[[ "$(line down)" == *"not running (exited)"*"./lab chat down"* ]] && [ "$(cat "$C/lab-down-chat/state")" = exited ] || fail "a stopped chat container was not left alone: $out"
[ "$(printf '%s\n' "$out" | grep -c '^  [a-z]*: ')" = 5 ] || fail "not one line per project: $out"
ok "--all --code signs in once, recreates the agent that did not take the login, and ends with a line per project"

rm "$C/lab-busy-chat/ask"
out="$(lab chat-login --all 2>&1)" || fail "chat-login --all with a valid login failed: $out"
[[ "$out" == *"the login is valid"* ]] && [ "$(grep -c '^new-session' "$TMUX_CALLS")" = 2 ] || fail "a sign-in was started although the login is valid: $out"
[[ "$(line busy)" == *"signed in, recreated on the current image"* ]] && [ "$(made busy)" = 2 ] || fail "the skipped agent was not recreated once its ask had ended: $out"
[ "$(made cur)" = 1 ] && [ "$(made old)" = 2 ] && [ "$(made stuck)" = 2 ] || fail "agents that are fine were recreated: $out"
ok "with a valid login it asks for no sign-in and only recreates what was left"

# An ask in an agent that needs nothing is no reason to mention it; a container that does not
# say whether an ask is working is not recreated; a failed recreation says where the agent is.
touch "$C/lab-cur-chat/ask" "$C/lab-old-chat/hung"; echo before > "$C/lab-old-chat/version"; echo before > "$C/lab-stuck-chat/version"
touch "$T/norun"
if out="$(lab chat-login --all 2>&1)"; then fail "passed although an agent could not be recreated: $out"; fi
rm "$T/norun" "$C/lab-cur-chat/ask"
[[ "$(line cur)" == "  cur: signed in" ]] || fail "an agent that is fine, with an ask at work, is not simply signed in: $(line cur)"
[[ "$(line old)" == *"SKIPPED"*"did not say whether a ./lab ask"* ]] && [ "$(made old)" = 2 ] || fail "an agent that does not answer about its asks was recreated: $out"
[[ "$(line stuck)" == *"COULD NOT be recreated"*"no space left"*"NO container now"*"./lab chat stuck"* ]] || fail "a failed recreation does not say why and where the agent is: $out"
rm "$C/lab-old-chat/hung"
lab chat stuck >/dev/null 2>&1 || fail "lab chat stuck failed"
out="$(lab chat-login --all 2>&1)" || fail "chat-login --all failed after the repair: $out"
[[ "$(line old)" == *"signed in, recreated"* && "$(line stuck)" == "  stuck: signed in" ]] || fail "the next run did not finish the job: $out"
ok "an ask in a healthy agent changes nothing, an unanswered check skips, a failed recreation is explained"

# The process the lab looks for is the one "lab ask" starts: bash -c <script> lab-ask <id> <limit>.
if command -v pgrep >/dev/null; then
  pattern="$(sed -n "s/.* pgrep -f '\\([^']*\\)'.*/\\1/p" "$SRC/lab")"
  [ -n "$pattern" ] || fail "the pattern of a running ask was not found in lab"
  grep -q 'bash -c "\$ASK_SCRIPT" lab-ask "\$id" "\$LAB_ASK_TIMEOUT"' "$SRC/lab" || fail "lab ask no longer starts its script as lab-ask <id>"
  bash -c 'sleep 20; :' lab-ask 20261221-101010-77 30m & askpid=$!
  sleep 0.3
  pgrep -f "$pattern" | grep -qx "$askpid" || { kill "$askpid"; fail "a running ask is not found by: pgrep -f '$pattern'"; }
  kill "$askpid"; wait "$askpid" 2>/dev/null || true
  ok "a running ./lab ask is found by its process"
fi

# An agent that stays signed out even in a new container: said plainly, and the command fails.
touch "$C/lab-cur-chat/deaf" "$T/deaf-after-run"
if out="$(lab chat-login --all 2>&1)"; then fail "passed although an agent is still not signed in: $out"; fi
[[ "$(line cur)" == *"NOT signed in"*"./lab status cur"* ]] && [ "$(made cur)" = 2 ] || fail "an agent that stays signed out is not reported: $out"
[[ "$(line old)" == "  old: signed in" ]] || fail "the other agents are not reported beside the failed one: $out"
ok "an agent that stays signed out after being recreated is reported, and the command fails"

for p in cur old busy stuck down; do rm -rf "$T/c/lab-$p-chat"; done
if out="$(lab chat-login --all 2>&1)"; then fail "passed without any chat container: $out"; fi
[[ "$out" == *"no project has a chat container"* ]] || fail "no clear message without chat containers: $out"
out="$(lab help 2>&1)"; [[ "$out" == *"chat-login --all"* ]] || fail "help does not list chat-login --all"
ok "without chat containers it says so, and help lists the command"

echo "all $passed tests passed"
