#!/usr/bin/env bash
# Tests "./lab update-claude": a newer Claude Code in the worker image, only when there is
# one and only when the build proves it; idle chat agents recreated on it, the others named;
# the way back; and what "./lab doctor" says. The stub docker keeps images and containers as
# files:
#   $I/<image>: the Claude Code in it     $T/newest: what npm calls the newest
#   $T/nonpm: npm does not answer   $T/nobuild: the build fails   $T/wrongbuild: the build
#   installs something else   $T/norun: no container can be created
#   $C/<container>/{state,claude,model,image,agent}   $C/<container>/ask: a "lab ask" is working
#   $C/<container>/ps: what runs in it (else: an idle chat container)   $C/<container>/nops: it does not say
# Run: tests/update.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab" "$T/c" "$T/i"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$SRC/worker" "$T/lab/"
: > "$T/lab/lab.conf"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
git -C "$T/lab" init -q; git -C "$T/lab" add lab; git -C "$T/lab" commit -qm kit

cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
cmd="$1"; shift
all=" $* "
for last in "$@"; do :; done
arg() { local want="$1"; shift; while [ $# -gt 1 ]; do [ "$1" != "$want" ] || { echo "$2"; return; }; shift; done; }
case "$cmd" in
  image) [ "$1" = inspect ] && [ -e "$I/$2" ] || exit 1 ;;
  images) ls "$I" ;;
  tag) [ -e "$I/$1" ] || exit 1; cp "$I/$1" "$I/$2" ;;
  rmi) [ -e "$I/$1" ] || exit 1; rm -f "$I/$1" ;;
  build)
    tag="$(arg -t "$@")"
    if [ "$last" = - ]; then   # a project's tools, on the worker image
      from="$(sed -n '1s/^FROM //p')"; [ -e "$I/$from" ] || exit 1
      cp "$I/$from" "$I/$tag"; exit 0
    fi
    [ ! -e "$T/nobuild" ] || { echo "npm error network request failed"; exit 1; }
    v="$(arg --build-arg "$@")"; v="${v#CLAUDE_CODE_VERSION=}"
    [ ! -e "$T/wrongbuild" ] || v=2.0.1
    echo "${v:-$(cat "$T/newest")}" > "$I/$tag" ;;
  run)
    if [[ "$all" == *" --rm "* ]]; then
      case "$(arg --entrypoint "$@")" in
        claude) img="$4"; [ -e "$I/$img" ] || exit 125; echo "$(cat "$I/$img") (Claude Code)" ;;
        npm) [ ! -e "$T/nonpm" ] || { echo "npm error ENOTFOUND" >&2; exit 1; }; cat "$T/newest" ;;
      esac
      exit 0
    fi
    name="$(arg --name "$@")" model=""
    while [ $# -gt 1 ]; do case "$1 $2" in "-e MODEL="*) model="${2#MODEL=}" ;; esac; shift; done
    [ ! -e "$C/$name" ] || { echo "name in use" >&2; exit 125; }
    [ ! -e "$T/norun" ] || { echo "docker: no space left on device" >&2; exit 125; }
    mkdir -p "$C/$name"; echo running > "$C/$name/state"; echo chat > "$C/$name/agent"
    cp "$I/$last" "$C/$name/claude"; echo "$last" > "$C/$name/image"; echo "$model" > "$C/$name/model" ;;
  ps)
    [[ "$all" != *"label=lab.auth"* ]] || exit 0
    for d in "$C"/*/; do
      [ -d "$d" ] || continue
      n="${d%/}"; n="${n##*/}"; agent="$(cat "$d/agent")"; p="${n#lab-}"; p="${p%-*}"
      case "$all" in
        *"label=lab.project="*) [[ "$all" == *"label=lab.project=$p "* ]] || continue
          printf '%s\t%s\t%s\t%s\t\t%s\n' "$agent" "$n" "$(cat "$d/state")" "Up 2 hours" "" ;;
        *"label=lab.agent=chat"*) [ "$agent" != chat ] || echo "$p" ;;
        *"label=lab.agent "*) [ "$(cat "$d/state")" != running ] || printf '%s\t%s\t%s\n' "$n" "$p" "$agent" ;;
      esac
    done ;;
  stop) for a in "$@"; do [ ! -d "$C/$a" ] || echo exited > "$C/$a/state"; done ;;
  start) for a in "$@"; do [ ! -d "$C/$a" ] || echo running > "$C/$a/state"; done ;;
  rm) for a in "$@"; do [ "$a" = -f ] || rm -rf "${C:?}/$a"; done ;;
  inspect)
    [ "$1" = -f ] && [ -d "$C/$3" ] || exit 1
    case "$2" in *Mounts*) printf '%s\n' /login /work ;; *lab.version*) echo x ;; *) cat "$C/$3/state" ;; esac ;;
  exec)
    c=""; for a in "$@"; do case "$a" in lab-*) [ -n "$c" ] || c="$a" ;; esac; done
    [ "$(cat "$C/$c/state" 2>/dev/null)" = running ] || exit 1
    case "$all" in
      *" claude --version "*) echo "$(cat "$C/$c/claude") (Claude Code)" ;;
      *" ps -eo "*)
        [ ! -e "$C/$c/nops" ] || exit 126
        printf '%s\n' '      1       0 /sbin/docker-init -- /usr/local/bin/lab-loop' '      7       1 bash /usr/local/bin/lab-loop' \
          '    282       7 bash /usr/local/bin/lab-loop' '    308       7 claude remote-control --name x --spawn same-dir --capacity 4' \
          '    317     308 /usr/local/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe --print --sdk-url https://example.invalid' \
          '   2159     282 sleep 15' '   2163       0 ps -eo pid=,ppid=,args='
        [ ! -e "$C/$c/ps" ] || cat "$C/$c/ps" ;;
      *" pgrep "*) [ -e "$C/$c/ask" ] || exit 1 ;;
    esac ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export T CALLS="$T/calls" C="$T/c" I="$T/i" LAB_DOCKER="$T/docker"
lab() { "$T/lab/lab" "$@"; }
made() { grep -c "^run .*--name lab-$1-chat " "$CALLS" || true; }   # how often its container was created
builds() { grep -c '^build .*-t lab-worker:claude-new ' "$CALLS" || true; }
line() { printf '%s\n' "$out" | grep "^  $1: "; }
image() { cat "$I/lab-worker:$1" 2>/dev/null || echo none; }
quiet() { mkdir -p "$T/lab/projects/$1/chat-home/.claude/projects/-work"; touch -d '3 hours ago' "$T/lab/projects/$1/chat-home/.claude/projects/-work/s.jsonl"; }

# The image has 2.1.353 and npm knows 2.1.355. Six chat agents: one idle, one idle with tools
# of its own, one with a "lab ask" at work, one with a session that just wrote, one that runs
# a trader and a download (on a still older version), one whose container was stopped. And a
# worker team.
echo 2.1.353 > "$I/lab-worker:latest"; echo 2.1.355 > "$T/newest"
for p in idle tooled busy active trader down; do
  lab chat "$p" --model "model-$p" >/dev/null 2>&1 || fail "lab chat $p failed"
  quiet "$p"
done
echo ffmpeg > "$T/lab/projects/tooled/tools"
touch "$C/lab-busy-chat/ask" "$T/lab/projects/active/chat-home/.claude/projects/-work/s.jsonl"
echo 2.1.348 > "$C/lab-trader-chat/claude"
printf '%s\n' '    400       1 python3 trader.py --live' '    401       1 curl -sO https://example.invalid/ticks.csv.gz' > "$C/lab-trader-chat/ps"
echo exited > "$C/lab-down-chat/state"
mkdir -p "$C/lab-team-1"; echo running > "$C/lab-team-1/state"; echo 1 > "$C/lab-team-1/agent"; echo 2.1.353 > "$C/lab-team-1/claude"

out="$(lab doctor 2>&1 || true)"
[[ "$out" == *"ok    Claude Code 2.1.353 in the worker image"* ]] || fail "doctor does not name the image's Claude Code: $out"
[[ "$out" == *"note  the chat agent of trader runs Claude Code 2.1.348, older than the image's 2.1.353: ./lab update-claude trader"* ]] || fail "doctor does not name the agent on an older version: $out"
[ "$(printf '%s\n' "$out" | grep -c 'runs Claude Code')" = 1 ] || fail "doctor names agents that are on the image's version: $out"
ok "./lab doctor names the image's Claude Code and the agent on an older one"

out="$(lab update-claude --all --check 2>&1)" || fail "--check failed: $out"
[[ "$out" == *"has Claude Code 2.1.353, the newest is 2.1.355: ./lab update-claude would build it"* ]] || fail "--check does not say what would be built: $out"
[[ "$(line trader)" == *"LEFT ALONE on Claude Code 2.1.348"* && "$(line idle)" == *"on Claude Code 2.1.353, like the image"* ]] || fail "--check does not list the agents: $out"
[ "$(builds)" = 0 ] && [ "$(made idle)" = 1 ] && [ "$(image latest)" = 2.1.353 ] || fail "--check changed something"
ok "--check says what would happen and changes nothing"

touch "$T/nonpm"
if out="$(lab update-claude 2>&1)"; then fail "passed although npm did not answer: $out"; fi
rm "$T/nonpm"
[[ "$out" == *"couldn't ask npm"*"stays on 2.1.353"* ]] && [ "$(builds)" = 0 ] || fail "an unanswered version check is not reported, or something was built: $out"
touch "$T/nobuild"
if out="$(lab update-claude --all 2>&1)"; then fail "passed although the build failed: $out"; fi
rm "$T/nobuild"
[[ "$out" == *"network request failed"*"the build failed"*"stays as it is, on 2.1.353"* ]] || fail "a failed build is not explained: $out"
[ "$(image latest)" = 2.1.353 ] && [ "$(image claude-previous)" = none ] && [ "$(made idle)" = 1 ] || fail "a failed build changed the image or an agent"
touch "$T/wrongbuild"
if out="$(lab update-claude 2>&1)"; then fail "passed although the new image has another version: $out"; fi
rm "$T/wrongbuild"
[[ "$out" == *"says Claude Code '2.0.1' where 2.1.355 was installed"*"stays as it is, on 2.1.353"* ]] || fail "a build with the wrong version is not explained: $out"
[ "$(image latest)" = 2.1.353 ] && [ "$(image claude-new)" = none ] && [ "$(image claude-previous)" = none ] || fail "a build with the wrong version was kept"
ok "npm silent, a failed build, a build with another version: each is said, fails, and leaves the image as it was"

out="$(lab update-claude 2>&1)" || fail "update-claude failed: $out"
grep -q '^build --build-arg CLAUDE_CODE_VERSION=2.1.355 -t lab-worker:claude-new ' "$CALLS" || fail "the build does not name the version: $(grep '^build' "$CALLS")"
[ "$(image latest)" = 2.1.355 ] && [ "$(image claude-previous)" = 2.1.353 ] && [ "$(image claude-new)" = none ] || fail "the images are not: new as latest, old kept, no temporary tag"
[[ "$out" == *"now has Claude Code 2.1.355"*"lab-worker:claude-previous"*"--rollback"* ]] || fail "not told about the new image and the way back: $out"
[[ "$(line idle)" == *"on Claude Code 2.1.353, the image has 2.1.355: ./lab update-claude idle"* ]] || fail "the agents on the older version are not named: $out"
[[ "$(line team)" == *"1 worker agent(s) on another Claude Code"*"./lab stop team and ./lab start team"* ]] || fail "the worker team on the older version is not named: $out"
for p in idle tooled busy active trader; do [ "$(made "$p")" = 1 ] || fail "$p was recreated without being asked for"; done
n="$(builds)"
out="$(lab update-claude 2>&1)" || fail "a second update-claude failed: $out"
[[ "$out" == *"has Claude Code 2.1.355, and there is no newer one"* ]] && [ "$(builds)" = "$n" ] || fail "built again although nothing is newer: $out"
ok "a newer version is built, checked and made the worker image, the old one is kept; nothing newer, nothing built; no agent is touched without a name or --all"

out="$(lab update-claude --all 2>&1)" || fail "update-claude --all failed: $out"
[[ "$(line idle)" == *"recreated, Claude Code 2.1.353 -> 2.1.355, model model-idle as before; its sessions were closed" ]] || fail "wrong line for the idle agent: $(line idle)"
[ "$(made idle)" = 2 ] && [ "$(cat "$C/lab-idle-chat/model")" = model-idle ] && grep -q '^CHAT_MODEL=model-idle$' "$T/lab/projects/idle/project.env" || fail "the idle agent was not recreated with its own model"
[[ "$(line tooled)" == *"recreated, Claude Code 2.1.353 -> 2.1.355"* ]] && [ "$(cat "$C/lab-tooled-chat/image")" = lab-tools-tooled:latest ] || fail "the project with tools is not on its own image, rebuilt on the new one: $out"
[[ "$(line busy)" == *"LEFT ALONE on Claude Code 2.1.353"*"./lab ask"* ]] && [ "$(made busy)" = 1 ] || fail "an agent with an ask at work was not left alone: $out"
[[ "$(line active)" == *"LEFT ALONE"*"active in the last 30 minutes"* ]] && [ "$(made active)" = 1 ] || fail "an agent with an active session was not left alone: $out"
[[ "$(line trader)" == *"LEFT ALONE on Claude Code 2.1.348: it runs jobs of its own (python3 trader.py --live; curl -sO"*"by name, ./lab update-claude trader" ]] && [ "$(made trader)" = 1 ] \
  || fail "the project that runs jobs of its own was not left alone and named: $out"
[[ "$(line down)" == *"not running (exited), left as it is"* ]] && [ "$(cat "$C/lab-down-chat/state")" = exited ] || fail "a stopped container was not left alone: $out"
out="$(lab update-claude --all 2>&1)" || fail "a second --all failed: $out"
[[ "$(line idle)" == *"on Claude Code 2.1.355, like the image" ]] && [ "$(made idle)" = 2 ] && [ "$(made trader)" = 1 ] || fail "a second --all did not leave things as they are: $out"
ok "--all recreates the idle agents with their own model and tools, and names the ones it left: an ask, an active session, jobs of its own, a stopped container"

out="$(lab update-claude busy 2>&1)" || fail "update-claude busy failed: $out"
[[ "$(line busy)" == *"LEFT ALONE"*"./lab ask"* ]] && [ "$(made busy)" = 1 ] || fail "by name, an agent with an ask at work was recreated: $out"
rm "$C/lab-busy-chat/ask"; touch "$C/lab-busy-chat/nops"
out="$(lab update-claude busy 2>&1)" || fail "update-claude busy failed: $out"
[[ "$(line busy)" == *"LEFT ALONE"*"did not say what is running in it"* ]] && [ "$(made busy)" = 1 ] || fail "an agent whose container does not answer was recreated: $out"
[[ "$out" != *"trader:"* && "$out" != *"team:"* ]] || fail "a run for one project speaks of others: $out"
out="$(lab update-claude trader 2>&1)" || fail "update-claude trader failed: $out"
[[ "$(line trader)" == *"recreated, Claude Code 2.1.348 -> 2.1.355, model model-trader as before"*"what ran in it has ended (python3 trader.py"* ]] && [ "$(made trader)" = 2 ] \
  || fail "asked for by name, the project with jobs of its own was not recreated: $out"
ok "by name: an ask or a silent container still protects an agent, jobs of its own no longer do, and their end is said"

touch -d '3 hours ago' "$T/lab/projects/active/chat-home/.claude/projects/-work/s.jsonl"; touch "$T/norun"
if out="$(lab update-claude active 2>&1)"; then fail "passed although the agent could not be recreated: $out"; fi
rm "$T/norun"
[[ "$(line active)" == *"COULD NOT be recreated"*"no space left"*"NO container now"*"./lab chat active"* ]] || fail "a failed recreation does not say why and where the agent is: $out"
ok "an agent that could not be recreated is reported with where it is now, and the command fails"

out="$(lab update-claude --rollback 2>&1)" || fail "--rollback failed: $out"
[ "$(image latest)" = 2.1.353 ] && [[ "$out" == *"back on Claude Code 2.1.353"*"will not build 2.1.355 again"* ]] || fail "the rollback did not put the earlier image back: $out"
n="$(builds)"
out="$(lab update-claude 2>&1)" || fail "update-claude after a rollback failed: $out"
[[ "$out" == *"2.1.355, which was rolled back here"* ]] && [ "$(builds)" = "$n" ] && [ "$(image latest)" = 2.1.353 ] || fail "the version that was rolled back was built again: $out"
[[ "$(line idle)" == *"on Claude Code 2.1.355, the image has 2.1.353"* ]] || fail "after a rollback the agents on the newer version are not named: $out"
out="$(lab update-claude idle 2>&1)" || fail "update-claude idle after a rollback failed: $out"
[[ "$(line idle)" == *"recreated, Claude Code 2.1.355 -> 2.1.353"* ]] || fail "an idle agent does not follow the image back: $out"
if out="$(lab update-claude --rollback 2>&1)"; then fail "a second rollback passed: $out"; fi
[[ "$out" == *"nothing to go back to"* ]] || fail "a second rollback is not refused clearly: $out"
echo 2.1.356 > "$T/newest"
out="$(lab update-claude 2>&1)" || fail "update-claude with a version after the rolled back one failed: $out"
[ "$(image latest)" = 2.1.356 ] && [ "$(image claude-previous)" = 2.1.353 ] && [ ! -e "$T/lab/projects/.claude-skip" ] || fail "the version after the rolled back one was not built: $out"
ok "--rollback puts the earlier image back, that version is not built again, idle agents follow, and the next version is built"

# Other builds of the image keep its Claude Code; a timer and the human do not run it twice
# at once; the lab's other commands are not disturbed by what the command keeps in projects/.
out="$(lab build 2>&1)" || fail "lab build failed: $out"
grep -q '^build --build-arg CLAUDE_CODE_VERSION=2.1.356 -t lab-worker:latest ' "$CALLS" && [[ "$out" == *"Claude Code stays at 2.1.356"* ]] || fail "lab build does not keep the image's Claude Code: $out"
grep -q '^ARG CLAUDE_CODE_VERSION=latest$' "$SRC/worker/Dockerfile" && grep -q 'claude-code@\${CLAUDE_CODE_VERSION}' "$SRC/worker/Dockerfile" || fail "the Dockerfile does not install the version it is given"
if command -v flock >/dev/null; then
  ( exec 9> "$T/lab/projects/.update-claude.lock"; flock 9; sleep 5 ) & holder=$!
  sleep 0.5
  if out="$(lab update-claude --all 2>&1 < /dev/null)"; then kill "$holder" 2>/dev/null; fail "ran beside another update-claude: $out"; fi
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null || true
  [[ "$out" == *"another ./lab update-claude is still running"* ]] || fail "a second run at the same time is not refused clearly: $out"
fi
out="$(lab list 2>&1)"; [[ "$out" != *claude* && "$out" == *trader* ]] || fail "lab list shows the command's own files as projects: $out"
out="$(lab status 2>&1)" || fail "lab status fails beside the command's files: $out"
ok "lab build keeps the image's Claude Code, two runs do not overlap, and lab list and status are as before"

if out="$(lab update-claude idle --all 2>&1)"; then fail "took a name and --all together: $out"; fi
[[ "$out" == *"usage: lab update-claude"* ]] || fail "no usage for a name with --all: $out"
if out="$(lab update-claude nosuch 2>&1)"; then fail "took a project that does not exist: $out"; fi
out="$(lab help 2>&1)"; [[ "$out" == *"update-claude [<name> | --all]"*"update-claude --rollback"* ]] || fail "help does not list update-claude"
rm "$I/lab-worker:latest"
if out="$(lab update-claude 2>&1)"; then fail "passed without a worker image: $out"; fi
[[ "$out" == *"./lab build"* ]] || fail "no clear message without a worker image: $out"
ok "wrong arguments and a missing image are refused, and help lists the command"

echo "all $passed tests passed"
