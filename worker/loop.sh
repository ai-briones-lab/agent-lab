#!/usr/bin/env bash
# Agent Lab worker loop. Runs inside each agent container.
# One iteration = a fresh clone of the shared repo + one headless Claude Code session.
#
# Mounts (set up by ./lab start):
#   /upstream  shared bare git repo of the code (only objects/ and refs/ are writable)
#   /outer     shared bare git repo of the agents' workspace, in a project that has one
# Both exist only in a project that has, or had, a worker team. A chat agent alone has
# neither: its folder /work arrives with the workspace and the code in it ("lab chat").
#
# In a project with a workspace, sessions start in /work, a clone of /outer: the agents'
# own files (CLAUDE.md, .claude/, plans, a worker team's board, locks and notes). The code is
# a repository of its own inside it, /work/repo, a clone of /upstream. In a project from
# before workspaces there is only /work/repo, and a team's files are in the code.
#   /logs      this agent's log folder on the host (read-write)
#   /control   project control folder on the host (read-only; PAUSE file lives here)
#   /files     documents the human gave the project outside git (read-only)
#   /keys      a chat agent's deploy keys for GitHub (read-only, see "lab key")
set -uo pipefail

AGENT_ID="${AGENT_ID:?AGENT_ID is required}"
AGENT_COUNT="${AGENT_COUNT:-1}"
ROLE="${ROLE:-builder}"
PROJECT="${PROJECT:-project}"
SESSION_TIMEOUT="${SESSION_TIMEOUT:-3h}"
KEEP_LOGS="${KEEP_LOGS:-200}"
UPSTREAM=/upstream
OUTER=/outer
LOGS=/logs
CONTROL=/control
WORK=/work/repo
BRANCH="${BRANCH:-main}"   # where a worker team's code goes
# Where sessions start: the workspace if the project has one, else the code.
if [ -d "$OUTER" ] || { [ "${MODE:-}" = chat ] && [ -d /work/.git ]; }; then ROOT=/work; else ROOT="$WORK"; fi
# How many chats may be open at once from the Claude app ("lab limits <name> --chats N"): read
# from the control folder each time the connection starts, so a new number needs no new container.
chats() { local n; n="$(cat "$CONTROL/CHATS" 2>/dev/null)"; if [[ "$n" =~ ^[1-9][0-9]?$ ]]; then echo "$n"; else echo 4; fi; }

# Empty lines in secrets/worker.env arrive as empty variables: drop them so they can't shadow the real credential.
[ -n "${ANTHROPIC_API_KEY:-}" ] || unset ANTHROPIC_API_KEY
[ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || unset CLAUDE_CODE_OAUTH_TOKEN
# Who pays for this agent's sessions: "plan" (the subscription token) or "api" (the API key).
# ./lab passes one credential and names it in LAB_AUTH; with both around, only that one is kept.
case "${LAB_AUTH:-}" in
  plan) unset ANTHROPIC_API_KEY ;;
  api) unset CLAUDE_CODE_OAUTH_TOKEN ;;
  *) if [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] && [ -z "${ANTHROPIC_API_KEY:-}" ]; then LAB_AUTH=plan; else LAB_AUTH=api; fi ;;
esac

# The container runs as the host user's uid, which has no home dir in the image.
# Chat agents get a persistent one mounted at /home/chat (it holds their login).
if [ "${MODE:-}" = chat ]; then export HOME=/home/chat; else export HOME=/tmp/home; fi
mkdir -p "$HOME" "$LOGS"
# Who a commit is by: the agent, named with its project so that a commit can be traced back
# from any clone. The e-mail belongs to no account: the human is credited by the hook below.
git config --global user.name "$PROJECT/agent-$AGENT_ID"
git config --global user.email "agent-$AGENT_ID@lab.local"

# The end of every commit message, written by a commit-msg hook and not left to the agents:
#   Assisted-by: <model>          which model did the work. The name is taken from the
#                                 attribution line Claude Code adds by itself, which is then
#                                 removed with its session link: Claude is no co-author.
#   Co-authored-by: <the human>   LAB_GIT_COAUTHOR, when the lab has one: GitHub counts the
#                                 commit for the account that e-mail belongs to.
# The hook reaches each new clone through git's template folder; "commit_hook <clone>" puts
# it into one that exists already and chains to a commit-msg hook or hooks path of the project's own.
commit_hook() {
  local d="$HOME/.lab-git-template/hooks" h
  mkdir -p "$d" || return 1
  # Ours takes the place of git's own template folder: keep what that one gives a clone (info/exclude).
  [ ! -d /usr/share/git-core/templates ] || cp -rn /usr/share/git-core/templates/. "$HOME/.lab-git-template/" 2>/dev/null
  {
    echo '#!/usr/bin/env bash'
    echo '# Agent Lab commit hook, written again at each start of the container (worker/loop.sh).'
    printf 'coauthor=%q\nfallback=%q\n' "${LAB_GIT_COAUTHOR:-}" "Claude${MODEL:+ ($MODEL)}"
    cat <<'EOF'
f="$1"
[ -f "$f" ] || exit 0
# An empty message (comments and the diff of "commit -v" set aside): git refuses it, so must we.
c="$(git config core.commentChar)"; [ "${#c}" = 1 ] || c='#'
[ -n "$(awk -v s="$c ------------------------ >8 ------------------------" '$0 == s { exit } { print }' "$f" | git stripspace --strip-comments)" ] || exit 0
claude='^[Cc][Oo]-[Aa]uthored-[Bb]y: *Claude.*<noreply@anthropic\.com> *$'
model="$(sed -n "/$claude/{s/^[^:]*: *//;s/ *<.*//;p;q}" "$f")"
[ "$model" != Claude ] || model=""
sed -i -e "/$claude/d" -e '/^Claude-Session: /d' -e '/^[^[:alnum:]]*Generated with \[Claude Code\]([^)]*) *$/d' "$f"
[ -z "$(tail -c 1 "$f")" ] || echo >> "$f"   # a merge message ends without a newline: the lines would join its subject
# --no-divider: a "---" line in the body is text here, not the start of a patch.
t=()
git interpret-trailers --parse --no-divider "$f" | grep -qi '^Assisted-by:' || t+=(--trailer "Assisted-by: ${model:-$fallback}")
[ -z "$coauthor" ] || t+=(--trailer "Co-authored-by: $coauthor")
[ "${#t[@]}" -eq 0 ] || git interpret-trailers --in-place --no-divider --if-exists addIfDifferent "${t[@]}" "$f"
# Chain to the project's own commit-msg hook: the lab moved it to commit-msg.project, or it is in
# the hooks path (husky) that the lab's hook folder stands in for (lab.hookspath).
o="$(git config --get lab.hookspath)"
if [ -n "$o" ]; then p="$o/commit-msg"; else p="$(dirname "$0")/commit-msg.project"; fi
if [ -x "$p" ]; then exec "$p" "$@"; elif [ -f "$p" ]; then exec sh "$p" "$@"; fi
exit 0
EOF
  } > "$d/commit-msg.tmp" && chmod 755 "$d/commit-msg.tmp" && mv -f "$d/commit-msg.tmp" "$d/commit-msg" || return 1
  git config --global init.templateDir "$HOME/.lab-git-template"
  [ -n "${1:-}" ] || return 0
  h="$(git -C "$1" rev-parse --git-common-dir 2>/dev/null)" || return 0
  case "$h" in /*) ;; *) h="$1/$h" ;; esac
  local hp lh="$h/lab-hooks" n
  hp="$(git -C "$1" config --local core.hooksPath)"
  if [ -n "$hp" ] && [ "$hp" != "$lh" ]; then
    # The project's hooks path (husky) would keep our hook out: a folder of ours takes its place,
    # runs our commit-msg hook, and passes every hook on to the project's folder.
    git -C "$1" config --local lab.hookspath "$hp"
    git -C "$1" config --local core.hooksPath "$lh"
  fi
  if [ "$(git -C "$1" config --local core.hooksPath)" = "$lh" ]; then
    mkdir -p "$lh" && cp -f "$d/commit-msg" "$lh/commit-msg" || return 1
    for n in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit prepare-commit-msg post-commit pre-rebase post-checkout post-merge pre-push post-rewrite; do
      printf '#!/bin/sh\no="$(git config --get lab.hookspath)"\nif [ -x "$o/%s" ]; then exec "$o/%s" "$@"; fi\nexit 0\n' "$n" "$n" > "$lh/$n" && chmod 755 "$lh/$n"
    done
    return 0
  fi
  h="$h/hooks/commit-msg"
  if [ -e "$h" ] && ! grep -qs '^# Agent Lab commit hook' "$h" && [ ! -e "$h.project" ]; then
    mv -f "$h" "$h.project"                  # the project's own hook: ours runs it at its end
  fi
  if [ ! -e "$h" ] || grep -qs '^# Agent Lab commit hook' "$h"; then
    mkdir -p "${h%/*}" && cp -f "$d/commit-msg" "$h"
  else
    echo "commit_hook: $h and $h.project are hooks of the project's own, left as they are: commits get no Assisted-by or Co-authored-by line" >&2
  fi
}
commit_hook 2>>"$LOGS/loop.err"
git config --global --replace-all safe.directory '*'   # a chat home lasts: --add would grow the file at each start
git config --global pull.rebase true
git config --global init.defaultBranch main

# Claude Code reads a folder's CLAUDE.md and settings only when the folder is trusted, and
# nobody can answer the trust dialog or the "Enable Remote Control?" prompt in here: accept
# both up front. Only while Claude Code is not running: it rewrites ~/.claude.json all the time.
trust_dir() { # trust_dir <folder>
  local cfg="$HOME/.claude.json"
  [ -s "$cfg" ] || echo '{}' > "$cfg"
  jq --arg d "$1" '.hasCompletedOnboarding = true | .remoteDialogSeen = true
    | .projects[$d] = ((.projects[$d] // {}) + {hasTrustDialogAccepted: true, hasCompletedProjectOnboarding: true})' \
    "$cfg" > "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg"
}

# fresh_clones: what a worker session starts from. Fails when a clone does.
fresh_clones() {
  cd /
  if [ "$ROOT" = "$WORK" ]; then
    rm -rf "$WORK"
    git clone -q -b main "$UPSTREAM" "$WORK"
  else
    find "$ROOT" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null
    git clone -q -b main "$OUTER" "$ROOT" && git clone -q -b "$BRANCH" "$UPSTREAM" "$WORK"
  fi
}

# kept_clones: a chat agent's clones outlive the start that made them, and the container:
# /work is the project's permanent folder on the server. The workspace is fetched into the
# folder as it is, because the code's clone may be in it already. Trees for other branches
# go under /work/.trees, which the workspace does not track.
kept_clones() {
  if [ "$ROOT" != "$WORK" ] && [ ! -d "$ROOT/.git" ]; then
    git init -q "$ROOT" && git -C "$ROOT" remote add origin "$OUTER" && git -C "$ROOT" fetch -q origin \
      && git -C "$ROOT" checkout -q -f -B main --track origin/main || { rm -rf "$ROOT/.git"; return 1; }
  fi
  if [ ! -d "$WORK/.git" ]; then
    [ -d "$UPSTREAM" ] || { echo "kept_clones: no code in $WORK, and this project has no repository to clone it from" >&2; return 1; }
    rm -rf "$WORK"
    git clone -q -b main "$UPSTREAM" "$WORK" || return 1
  fi
  if [ "$ROOT" != "$WORK" ] && ! grep -qx '/.trees/' "$ROOT/.git/info/exclude" 2>/dev/null; then
    mkdir -p "$ROOT/.git/info" && echo '/.trees/' >> "$ROOT/.git/info/exclude"
  fi
  # Shared repositories that the project got after these clones were made (a worker team
  # arrived, "lab team"): each becomes a remote of its clone, and nothing else is changed.
  [ "$ROOT" = "$WORK" ] || late_remote "$ROOT" "$OUTER"
  late_remote "$WORK" "$UPSTREAM"
  return 0
}
# remote_for <clone> <address>: the name of the clone's remote with that address
remote_for() {
  local n
  for n in $(git -C "$1" remote 2>/dev/null); do
    [ "$(git -C "$1" config --get "remote.$n.url")" != "$2" ] || { echo "$n"; return 0; }
  done
}
late_remote() {
  local n=origin
  [ -d "$2" ] && [ -d "$1/.git" ] && [ -z "$(remote_for "$1" "$2")" ] || return 0
  [ -z "$(git -C "$1" config --get remote.origin.url)" ] || n=lab
  [ -z "$(git -C "$1" config --get "remote.$n.url")" ] || return 0
  git -C "$1" remote add "$n" "$2" && git -C "$1" fetch -q "$n" || return 0
  # A branch that follows nothing follows the new remote: "git pull" and "git push" then work.
  git -C "$1" rev-parse -q --verify '@{upstream}' >/dev/null 2>&1 || [ "$(git -C "$1" symbolic-ref -q --short HEAD)" != main ] \
    || git -C "$1" branch -q --set-upstream-to="$n/main" main 2>/dev/null
  return 0
}

# Claude Code keeps a project's memory under the folder its sessions start in. A chat agent
# that moves from /work/repo to the workspace takes its memory along, once.
move_memory() {
  local old="$HOME/.claude/projects/-work-repo/memory" new="$HOME/.claude/projects/-work/memory"
  [ "$ROOT" != "$WORK" ] && [ -d "$old" ] && [ ! -e "$new" ] || return 0
  mkdir -p "${new%/*}" && cp -a "$old" "$new"
}

state() { # state <state> [detail]  -> /logs/state.json, read by the dashboard
  local detail="${2:-}" oom
  detail="${detail//\\/}"; detail="${detail//\"/}"
  # How often the kernel ended a process of this container for lack of memory.
  oom="$(awk '$1 == "oom_kill" { print $2 }' "${CGROUP:-/sys/fs/cgroup}/memory.events" 2>/dev/null || true)"
  [[ "$oom" =~ ^[0-9]+$ ]] || oom=null
  printf '{"state":"%s","detail":"%s","since":%s,"agent":%s,"role":"%s","oom_kills":%s}\n' \
    "$1" "$detail" "$(date +%s)" "$AGENT_ID" "$ROLE" "$oom" > "$LOGS/state.json.tmp" \
    && mv -f "$LOGS/state.json.tmp" "$LOGS/state.json"
}

# One line for the session header when the human gave the project documents outside git.
files_line() {
  local n; n="$(find "${FILES:-/files}" -type f 2>/dev/null | wc -l)"
  [ "$n" -gt 0 ] || return 0
  echo "- The human gave this project $n document(s) that are not in git: ${FILES:-/files} (read-only). Look there when a task refers to a document or needs reference material; don't copy large files into the repo."
}

# What the image holds, for the agents: they guess otherwise, and have noted browsers that
# are not there. Keep the first sentence in step with worker/Dockerfile (tests/worker.sh
# compares them). LAB_TOOLS is the project's own package list ("lab tools"), given to the
# container when it is created, which is also when its image is built.
tools_text() {
  local own="none" browser="There is no browser (no Chromium, no Playwright), no Docker"
  [ -z "${LAB_TOOLS:-}" ] || own="$LAB_TOOLS"
  # A project that was given a browser ("lab tools <project> add chromium") is not told it has none.
  case " ${LAB_TOOLS:-} " in
    *" chromium "*)    browser="The browser is \`chromium\`, from that list; there is no Playwright, no Docker" ;;
    *" firefox-esr "*) browser="The browser is \`firefox-esr\`, from that list; there is no Playwright, no Docker" ;;
  esac
  echo "Debian 12 with Node 22 (npm), Python 3 (pip, venv), git, jq, ripgrep, curl, unzip, build-essential and Claude Code. Debian packages added for this project: $own. $browser and no \`gh\`, and you are not root: \`apt-get\` and \`sudo\` don't work. Check with \`command -v <tool>\` before you rely on a tool or write down that it exists.$( [ "${LAB_PODMAN:-}" != 1 ] || echo " This container is set up for rootless Podman: skill \`lab-container\`.")"
}

# key_repos write|push|read: the GitHub repositories a chat agent has a deploy key for ("lab key").
KEYDIR="${KEYDIR:-/keys}"
GH_HOST="${LAB_GITHUB_HOST:-github.com}"
key_repos() {
  [ -r "${KEYDIR:-/keys}/repos" ] || return 0
  awk -v m="$1" '$1 == m && $2 ~ /^[A-Za-z0-9-]+\/[A-Za-z0-9._-]+$/ { print $2 }' "${KEYDIR:-/keys}/repos"
}

# Git and tools as they are in a worker container, for the session header: without these
# lines agents ask, or assume GitHub.
facts_lines() {
  local where="\`origin\` (/upstream) is the project's shared repository on the lab server and your only remote. Commit on \`main\`" only="\`main\`"
  if [ "${ROOT:-}" = /work ]; then
    where="two repositories, each with its own \`origin\` on the lab server and no other remote: the workspace you stand in (\`/work\`, branch \`main\`: the team's board, locks and notes, never published) and the code in \`/work/repo\` (branch \`$BRANCH\`). Commit workspace files in the first and code in the second, never one in the other"
    only="\`main\` in the workspace and \`$BRANCH\` in the code"
  fi
  cat <<EOF
- Git: $where under the identity that is set ($PROJECT/agent-$AGENT_ID <agent-$AGENT_ID@lab.local>: the lab tells the agents' task locks apart by that name) and push to \`origin\`. It refuses force-pushes and branch deletions, so a pushed commit or branch stays for good: push no branch but $only. It is not GitHub: this container has no GitHub token and no \`gh\`, so there are no pull requests or issues. The human publishes \`main\` of the code when they choose (\`./lab publish\`, on the server). Commit messages: a hook ends each \`git commit\` with \`Assisted-by:\` (the model)${LAB_GIT_COAUTHOR:+ and the human as \`Co-authored-by:\`}: write neither yourself, keep the attribution lines Claude Code asks for (the hook reads the model from them and removes them), never use \`--no-verify\`, and after a revert or cherry-pick run \`git commit --amend --no-edit\`, which the hook does not see otherwise.
- Tools: $(tools_text) When a task needs a system tool that is missing, don't build a substitute: write under **Decisions** in \`NOTES.md\` which Debian package is needed and for what, and go on with what can be done. The human adds it with \`./lab tools $PROJECT add <package>\` on the server.
EOF
}

header() {
  cat <<EOF
# Session context (written by the lab loop)
- You are agent $AGENT_ID of $AGENT_COUNT working in parallel on project "$PROJECT". Your role: $ROLE.
- Session started $(date -u '+%Y-%m-%d %H:%M UTC'). Hard time limit: $SESSION_TIMEOUT, then you are stopped mid-work. Commit and push early and often.
- No human is watching this session and nobody will answer questions. Make reasonable decisions and record them in the project's notes.
- The environment variable AGENT_ID=$AGENT_ID is set; use it to seed anything random (like test sampling).
$( [ "$ROOT" != /work ] || echo "- The code branch of this team is \`$BRANCH\`: \`/work/repo\` has it checked out, and code is pushed with \`git -C /work/repo push origin HEAD:$BRANCH\`." )
$(facts_lines)
$(files_line)
$(swarm_lines)

---

EOF
}

result_field() { # result_field <log> <jq expr>: field from the final "result" event
  jq -rR "fromjson? | select(.type==\"result\") | $2" "$1" 2>/dev/null | tail -n1
}

# context_stats <log>: "<start> <peak>", the tokens of context the main conversation sent with
# its first request and with its largest one. Every request pays for its whole context again,
# so the peak says how expensive the session's later steps were.
context_stats() {
  jq -rR 'fromjson? | select(.type == "assistant" and .parent_tool_use_id == null) | .message.usage // empty
          | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)' "$1" 2>/dev/null \
    | awk 'NR == 1 { s = $1 } $1 > m { m = $1 } END { print s + 0, m + 0 }'
}

# Unhandled messages from the human in NOTES.md (counted as ./lab status counts them).
pending_messages() {
  awk '/^## / { s = ($0 ~ /^## Messages from the human/) }
       s && /^### / { n++ }
       s && tolower($0) ~ /handled by agent *[0-9]+/ { h++ }
       END { exit !(n > h) }' NOTES.md 2>/dev/null
}

# True when a session would find nothing to do: every open task is held by another agent's
# lock (younger than the six hours after which a lock is stale) and the human left no new
# message. A lock this agent committed itself is its own unfinished task: that is work. Such a session would still cost a full start. With no open task at all, a session
# is needed: it checks the definition of done and writes DONE.md.
all_claimed() {
  local open id t who now
  compgen -G 'tasks/*.json' >/dev/null || return 1
  open="$(jq -r 'select(.status != "done") | .id' tasks/*.json 2>/dev/null)" || return 1
  [ -n "$open" ] || return 1
  ! pending_messages || return 1
  now="$(date +%s)"
  while IFS= read -r id; do
    [ -f "current_tasks/$id.txt" ] || return 1
    read -r t who <<< "$(git log -1 --format='%ct %an' -- "current_tasks/$id.txt" 2>/dev/null)"
    [ -n "${t:-}" ] && [ $((now - t)) -lt 21600 ] && [ "${who##*/}" != "agent-${AGENT_ID:-}" ] || return 1   # the name is <project>/agent-N, and agent-N in older commits
  done <<< "$open"
}

prune_logs() {
  local old
  old="$(ls -1t "$LOGS"/*.jsonl 2>/dev/null | tail -n +"$((KEEP_LOGS + 1))")" || true
  [ -n "$old" ] || return 0
  while IFS= read -r f; do rm -f -- "$f" "${f%.jsonl}.stderr"; done <<< "$old"
}

# A swarm ("lab swarm"): a worker team that a project's own agent asked for, with a total to
# spend. Each agent has a fixed share of it (SWARM_SHARE), a session may spend what is left of
# the share, and so the sum over the agents holds without anyone adding it up. Two phases: work,
# and then agent 1 alone for the report, with a share of its own (SWARM_PHASE).
#
# /logs/session.open holds what the session at work may spend, from before it starts until its
# line is in sessions.tsv. One still there at the next start belongs to a session that was
# killed: it counts as spent in full, for nobody knows what it cost.
swarm_settle() {
  local open="$LOGS/session.open" t amount kind
  [ -s "$open" ] || return 0
  read -r t amount kind < "$open"
  printf '%s\t%s\t137\t%s\t0\ttrue\t%s\t-\t%s\t0\t0\n' "$t" "$(date +%s)" "$amount" "$kind" "$LAB_AUTH" >> "$LOGS/sessions.tsv"
  rm -f "$open"
}
# swarm_left: what is left of this agent's share in this phase, in dollars; empty when it is
# too little for a session to do anything.
swarm_left() {
  touch "$LOGS/sessions.tsv"
  awk -F'\t' -v share="$SWARM_SHARE" -v phase="${SWARM_PHASE:-work}" \
    '($7 == "report") == (phase == "report") { n += $4 } END { left = share - n; if (left >= 0.3) printf "%.2f\n", left }' "$LOGS/sessions.tsv"
}
# swarm_cost <log> <cost told, or empty> <allowance>: a session that ended without telling its
# cost counts as its whole allowance, unless the model never answered it.
swarm_cost() {
  if [[ "$2" =~ ^[0-9]+(\.[0-9]+)?([eE]-?[0-9]+)?$ ]]; then echo "$2"
  elif grep -q '"type":"assistant"' "$1" 2>/dev/null; then echo "$3"
  else echo 0; fi
}
# True when the swarm has a task list and nothing on it is open.
swarm_finished() {
  compgen -G 'tasks/*.json' >/dev/null || return 1
  [ -z "$(jq -r 'select(.status != "done") | .id' tasks/*.json 2>/dev/null || echo unreadable)" ]
}
# An agent whose share is spent gives its unfinished task back, for one that can still pay.
swarm_release() {
  local f i mine=()
  for f in current_tasks/*.txt; do
    [ -f "$f" ] && [ "$(git log -1 --format=%an -- "$f" 2>/dev/null)" = "$PROJECT/agent-$AGENT_ID" ] && mine+=("$f")
  done
  [ "${#mine[@]}" -gt 0 ] || return 0
  git rm -q -- "${mine[@]}" && git commit -q -m "agent $AGENT_ID has spent its share: its task is free again" || return 1
  for i in 1 2 3; do git push -q origin HEAD:main 2>/dev/null && return 0; git pull -q --rebase || return 1; done
  return 1
}
swarm_lines() { # for the session header
  [ -n "${SWARM_SHARE:-}" ] || return 0
  echo "- This is a swarm: the agent of the project \"${SWARM_OF:-}\" asked for this work and gets the report and the code branch back. This session may spend about \$${allowance:-$SWARM_SHARE}, and is cut off there: push what you have early."
  [ ! -d "${SOURCE_DIR:-/source}" ] || echo "- \`/source\` is the live folder of that project, read-only, with the data git does not track (the code there may change while you read: use \`/work/repo\` for code). You have little memory: read large files in pieces. Never copy passwords or keys you come across, and never use them: name the file in the report instead."
}

nap() { sleep "$1" & wait $! || true; }   # interruptible sleep
# idle <seconds>: wait with nothing to do, but notice "lab pause" (and a stop) within 20 s
# so that the state shown to the human follows what they asked for.
idle() {
  local left="$1"
  while [ "$left" -gt 0 ] && [ "$stopping" = 0 ] && [ ! -e "$CONTROL/PAUSE" ]; do
    nap "$((left < 20 ? left : 20))"; left=$((left - 20))
  done
}

stopping=0
cpid=""
on_signal() {
  stopping=1
  state stopping "container is being stopped"
  # SIGINT lets Claude Code end its turn cleanly; timeout forwards it to claude.
  [ -n "$cpid" ] && kill -INT "$cpid" 2>/dev/null
}
trap on_signal TERM INT

# Chat mode: one Remote Control server instead of headless sessions, so the human can
# talk to this agent from the Claude app. Needs a claude.ai login (./lab chat-login, once
# for all chat agents); the worker token can't drive Remote Control.
if [ "${MODE:-}" = chat ]; then
  unset ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN   # would take priority over the login
  [ -n "${MODEL:-}" ] && export ANTHROPIC_MODEL="$MODEL"
  kept_clones 2>>"$LOGS/loop.err" || { state error "git clone failed, see loop.err"; nap 60; exit 1; }
  cd "$ROOT" || exit 1
  commit_hook "$WORK" 2>>"$LOGS/loop.err"   # this clone outlives the start that made it
  [ "$ROOT" = "$WORK" ] || commit_hook "$ROOT" 2>>"$LOGS/loop.err"
  move_memory 2>>"$LOGS/loop.err"
  # One login for all chat agents: the credentials file in $HOME is a link to the copy in
  # /login (secrets/chat-login on the host), so a sign-in or token refresh by one agent
  # reaches the others. Claude Code may replace the link with a regular file when it
  # writes: the newer of the two wins, then the link is put back. Remote Control also
  # needs the account details that the sign-in stores in ~/.claude.json: they are kept
  # next to the shared credentials and given to homes that have none.
  share_login() {
    local cred="$HOME/.claude/.credentials.json" shared=/login/.credentials.json
    local cfg="$HOME/.claude.json" acct=/login/account.json fresh=0
    [ -d /login ] || return 0
    mkdir -p "$HOME/.claude"
    if [ -f "$cred" ] && [ ! -L "$cred" ]; then
      if [ ! -s "$shared" ] || [ "$cred" -nt "$shared" ]; then
        cp -p "$cred" "$shared.tmp.$$" && chmod 600 "$shared.tmp.$$" && mv -f "$shared.tmp.$$" "$shared" && fresh=1
      fi
    fi
    if [ "$(readlink "$cred" 2>/dev/null)" != "$shared" ]; then
      ln -s "$shared" "$cred.link.$$" && mv -Tf "$cred.link.$$" "$cred"
    fi
    if [ -s "$cfg" ] && { [ "$fresh" = 1 ] || [ ! -s "$acct" ]; }; then
      if (umask 077; jq -e '.oauthAccount // empty' "$cfg" > "$acct.tmp.$$") 2>/dev/null; then
        mv -f "$acct.tmp.$$" "$acct"
      else
        rm -f "$acct.tmp.$$"
      fi
    fi
  }
  # Only while Claude Code is not running: it rewrites ~/.claude.json all the time.
  use_account() {
    local cfg="$HOME/.claude.json" acct=/login/account.json
    [ -s "$acct" ] || return 0
    [ -s "$cfg" ] || echo '{}' > "$cfg"
    jq -e '.oauthAccount' "$cfg" >/dev/null 2>&1 && return 0
    jq --slurpfile a "$acct" '.oauthAccount = $a[0]' "$cfg" > "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg"
  }
  # Every interactive session in this container works without permission prompts, whoever
  # opens it. Sessions started from the Claude app get that from --permission-mode below;
  # one that another session creates (the control room's side sessions) starts in mode
  # "default" whatever is asked for, and only these user settings give it a free hand.
  # Other keys, and rules the human added, are kept. Known limit: a write into .claude/
  # can still ask, depending on the mode (DEVELOPING.md); the human may also change a
  # session's mode in the app, which nothing here sees.
  free_hand() {
    local f="$HOME/.claude/settings.json"
    mkdir -p "$HOME/.claude"
    [ -s "$f" ] || echo '{}' > "$f"
    if jq '.permissions = ((.permissions // {}) + {defaultMode: "bypassPermissions"})
        | .permissions.allow = (((.permissions.allow // []) + ["Bash", "Read", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch"]) | unique)' \
        "$f" > "$f.tmp.$$" 2>/dev/null; then
      cmp -s "$f.tmp.$$" "$f" && rm -f "$f.tmp.$$" || mv -f "$f.tmp.$$" "$f"
    else
      rm -f "$f.tmp.$$"
      echo "free_hand: $f is not valid JSON, left as it is: side sessions will ask before they act" >&2
    fi
  }
  # Deploy keys ("lab key" on the server): /keys/repos names the repositories, one "write"
  # (the code's), any number of "push" (other repositories to push to, "lab key --write")
  # and of "read", and /keys/OWNER.REPO is the private key for each. GitHub tells
  # repositories apart by the key that is shown, so each repository gets a host name of its
  # own in an ssh configuration, and git is told to use that name for the repository's usual
  # address. The agent then works with git@<host>:OWNER/REPO.git as with any remote.
  # ssh reads its configuration from the home in /etc/passwd, which is not ours: git is
  # given the file by name. Written again when the keys change, never the keys themselves.
  github_keys() {
    local d="$HOME/.ssh" repo f alias t g; t="$d/lab_config.tmp.$$"; g="$HOME/.gitconfig-lab-keys.tmp.$$"
    mkdir -p "$d" && chmod 700 "$d" || return 1
    {
      echo "# Agent Lab: the project's deploy keys (worker/loop.sh writes this file again)."
      [ "${GH_HOST:-github.com}" != github.com ] || echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > "$d/lab_known_hosts"
      for repo in $(key_repos write; key_repos push; key_repos read); do
        f="$KEYDIR/${repo%%/*}.${repo#*/}"; [ -r "$f" ] || continue
        alias="lab-key-${repo%%/*}--${repo#*/}"
        printf 'Host %s\n  HostName %s\n  HostKeyAlias %s\n  User git\n  IdentityFile %s\n  IdentitiesOnly yes\n  UserKnownHostsFile %s\n  StrictHostKeyChecking %s\n' \
          "$alias" "${GH_HOST:-github.com}" "${GH_HOST:-github.com}" "$f" "$d/lab_known_hosts" "$( [ "${GH_HOST:-github.com}" = github.com ] && echo yes || echo accept-new )"
        for u in "git@${GH_HOST:-github.com}:$repo.git" "ssh://git@${GH_HOST:-github.com}/$repo.git" "https://${GH_HOST:-github.com}/$repo.git"; do
          printf '[url "git@%s:%s.git"]\n\tinsteadOf = %s\n' "$alias" "$repo" "$u" >&3
        done
      done
    } > "$t" 3> "$g" || { rm -f "$t" "$g"; return 1; }
    if cmp -s "$t" "$d/lab_config"; then rm -f "$t"; else mv -f "$t" "$d/lab_config"; fi
    if cmp -s "$g" "$HOME/.gitconfig-lab-keys"; then rm -f "$g"; else mv -f "$g" "$HOME/.gitconfig-lab-keys"; fi
    [ "$(git config --global --get core.sshCommand)" = "ssh -F $d/lab_config" ] || git config --global core.sshCommand "ssh -F $d/lab_config"
    [ "$(git config --global --get-all include.path)" = "$HOME/.gitconfig-lab-keys" ] || git config --global --replace-all include.path "$HOME/.gitconfig-lab-keys"
  }
  github_keys 2>>"$LOGS/loop.err"
  # Scripts and rules are ordinary folders of the workspace, /work/scripts and /work/rules,
  # and .claude/scripts and .claude/rules are links to them, so every old path still leads
  # there (the start script below, a hook in the project's settings, Claude Code reading
  # its rules). The reason: Claude Code asks before a write into .claude/ in some permission
  # modes (acceptEdits; auto, most surely when the path goes through a link into it, which
  # the .agent/ links of earlier workspaces do), and a prompt that nobody is there to answer
  # holds the whole session. A new workspace is made so (workspace_tree in lab). One from
  # before is brought to it here: at the start of the container and before the start
  # script, when nothing of the project runs yet. Each folder is moved as it is, with what
  # is not committed in it, and the move is one commit of its own, of these paths alone.
  # Where the workspace has a scripts/ or rules/ of its own already, that folder is left
  # alone and .claude/ keeps its own: loop.err says so. Skills and agent definitions stay
  # in .claude/, where Claude Code looks for them.
  plain_folders() {
    local r="$ROOT" d moved="" paths=() p
    [ "$r" != "$WORK" ] && [ -d "$r/.claude" ] && [ -e "$r/.git" ] || return 0
    for d in scripts rules; do
      if [ ! -L "$r/.claude/$d" ]; then
        if [ -e "$r/$d" ] || [ -L "$r/$d" ]; then
          echo "plain_folders: $r/$d exists already, so $r/.claude/$d stays a folder: writes into it may ask the human" >&2; continue
        fi
        if [ -d "$r/.claude/$d" ]; then mv "$r/.claude/$d" "$r/$d" || continue
        elif [ -e "$r/.claude/$d" ]; then continue
        else mkdir "$r/$d" && : > "$r/$d/.gitkeep" || continue
        fi
        if ! ln -s "../$d" "$r/.claude/$d"; then
          echo "plain_folders: no link $r/.claude/$d, the folder goes back" >&2; mv "$r/$d" "$r/.claude/$d"; continue
        fi
        moved="$moved $d"
      fi
      # The link of an earlier workspace led into .claude/: it leads to the folder itself now.
      if [ "$(readlink "$r/.agent/$d" 2>/dev/null)" = "../.claude/$d" ] && [ "$(readlink "$r/.claude/$d")" = "../$d" ]; then
        ln -sfn "../$d" "$r/.agent/$d" && moved="$moved .agent/$d"
      fi
    done
    [ -n "$moved" ] || return 0
    for p in scripts rules .claude/scripts .claude/rules .agent/scripts .agent/rules; do
      if [ -e "$r/$p" ] || [ -L "$r/$p" ] || [ -n "$(git -C "$r" ls-files -- "$p" 2>/dev/null | head -n 1)" ]; then paths+=("$p"); fi
    done
    git -C "$r" add -A -- "${paths[@]}" \
      && git -C "$r" -c user.name="Agent Lab" -c user.email=lab@lab.local commit -q --no-verify \
        -m "Scripts and rules are folders of the workspace, .claude/ links to them" \
        -m "Done by the lab at the start of the container: /work/scripts and /work/rules are ordinary folders, and .claude/scripts and .claude/rules are links to them, so the old paths still work. A write into .claude/ can stop at a prompt that holds the session; a write into these folders does not." \
        -- "${paths[@]}" >/dev/null \
      || echo "plain_folders: moved$moved, but could not commit it in $r: the change is in the working tree" >&2
  }
  plain_folders 2>>"$LOGS/loop.err"
  # The project's start script: an executable /work/.claude/scripts/on-start is run once at
  # each start of this container (a new container, a restart, a reboot of the server), for
  # what must be up before anyone opens a session. Claude Code has no such event. It runs
  # here, as this container's user, in the background and in a session of its own, with a
  # time limit; nothing waits for it, and whatever it does, the loop goes on. What happened
  # is in /logs/on-start.json, which the status file passes on, and its output in
  # /logs/on-start.log. Without the script there is neither a run nor a record.
  on_start() {
    local hook="${ON_START:-/work/.claude/scripts/on-start}" log="$LOGS/on-start.log" rec="$LOGS/on-start.json"
    local limit="${ON_START_TIMEOUT:-120}" t0 rc st
    rm -f "$rec"
    [ -f "$hook" ] && [ -x "$hook" ] || return 0
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=120
    if [ "$(stat -c %s "$log" 2>/dev/null || echo 0)" -gt 1000000 ]; then tail -c 200000 "$log" > "$log.tmp.$$" 2>/dev/null && mv -f "$log.tmp.$$" "$log"; fi
    t0="$(date +%s)"
    printf '{"state":"running","at":%s}\n' "$t0" > "$rec.tmp.$$" && mv -f "$rec.tmp.$$" "$rec"
    (
      trap - TERM INT
      echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) $hook" >> "$log"
      cd "${hook%/.claude/scripts/*}" 2>/dev/null || cd /
      setsid -w timeout -k 10 "$limit" "$hook" < /dev/null >> "$log" 2>&1; rc=$?
      # timeout says 124 when it ended the script, and dies with it (137) when it had to
      # kill. A script that ends so before its time is up was killed by something else.
      case "$rc" in 0) st=ok ;; 124|137) [ $(( $(date +%s) - t0 )) -ge "$limit" ] && st=timeout || st=failed ;; *) st=failed ;; esac
      echo "=== $(date -u +%Y-%m-%dT%H:%M:%SZ) $st (exit $rc, $(( $(date +%s) - t0 )) s)" >> "$log"
      printf '{"state":"%s","at":%s,"code":%s,"seconds":%s}\n' "$st" "$t0" "$rc" "$(( $(date +%s) - t0 ))" > "$rec.tmp.$$" && mv -f "$rec.tmp.$$" "$rec"
    ) > /dev/null 2>&1 &
  }
  on_start 2>>"$LOGS/loop.err"
  # The chats open here, one JSON object a line: Claude Code keeps a file per running session
  # (~/.claude/sessions/<pid>.json) and leaves it behind when the process dies, so only one whose
  # process still runs, and was started when the file says, counts. A chat is told by its title,
  # whether it works, its id in the Claude app and its subagents: never by what was said in it.
  # These files are Claude Code's own and undocumented: what is missing is left out.
  open_chats() {
    local f pid born sid bridge dir title t m log first made moved subs
    for f in "$HOME"/.claude/sessions/*.json; do
      [ -f "$f" ] || continue
      IFS=$'\t' read -r pid born sid bridge < <(jq -r 'select(.kind == "interactive" or .kind == null) | [.pid, .procStart, .sessionId, (.bridgeSessionId // "-")] | map(tostring) | @tsv' "$f" 2>/dev/null)
      [[ "$pid" =~ ^[0-9]+$ && "$sid" =~ ^[0-9a-f-]{36}$ ]] || continue
      # Field 22 of the process's stat is its start; the name before it may hold spaces.
      [ "$(sed 's/.*) //' "${PROC:-/proc}/$pid/stat" 2>/dev/null | awk '{ print $20 }')" = "$born" ] || continue
      title=""; dir=""; log=""
      for t in "$HOME"/.claude/projects/*/"$sid"; do [ ! -d "$t" ] || dir="$t"; done
      for t in "$HOME"/.claude/projects/*/"$sid.jsonl"; do [ ! -f "$t" ] || log="$t"; done
      [ ! -f "$dir/custom-title.json" ] || title="$(jq -r '.customTitle // "" | tostring' "$dir/custom-title.json" 2>/dev/null)"
      if [ -z "$title" ] && [[ "$bridge" =~ ^session_[A-Za-z0-9]+$ ]]; then   # one opened with "lab chat --new" has its title here
        for t in "$LOGS"/sessions/*.url; do
          if [ -f "${t%.url}.title" ] && grep -q "$bridge" "$t" 2>/dev/null; then title="$(head -n 1 "${t%.url}.title")"; fi
        done
      fi
      # Its subagents: those not finished that wrote within the hour (a long command writes
      # nothing), and those that finished within the hour. The file's times are theirs.
      subs="$(for m in "$dir"/subagents/agent-*.meta.json; do
          t="${m%.meta.json}.jsonl"; [ -n "$dir" ] && [ -f "$m" ] && [ -f "$t" ] || continue
          read -r made moved < <(stat -c '%W %Y' "$t" 2>/dev/null)
          [ "$(( $(date +%s) - ${moved:-0} ))" -lt 3600 ] || continue
          jq -c --arg made "$made" --arg moved "$moved" '{role: (.agentType // "agent" | tostring), task: (.description // "" | tostring), finished: (.finished == true),
            started: (($made | tonumber? | select(. > 0)) // null), moved: ($moved | tonumber)}' "$m" 2>/dev/null
        done | jq -s -c 'sort_by(.finished, -.moved) | .[:30]' 2>/dev/null)"
      jq -c --arg title "$title" --arg active "$(stat -c %Y "$log" 2>/dev/null)" --argjson agents "${subs:-[]}" \
        'def sec: if type == "number" then (. / 1000 | floor) else null end;
         {id: .sessionId, title: $title, state: (.status // "" | tostring), started: (.startedAt | sec), since: (.statusUpdatedAt | sec),
          active: ($active | tonumber? // null), link: (.bridgeSessionId // "" | tostring), agents: $agents}' "$f" 2>/dev/null
    done
  }
  # The status file: what this agent's place looks like right now, for the lab to show
  # (./lab status, the dashboard). The lab never looks into /work, which is the agent's: it
  # reads this file instead, the same format as for projects outside the lab (README,
  # "Status files"). Subagents are those of the sessions here whose transcript moved in the
  # last ten minutes and is not marked finished; the headline is the agent's own line.
  write_status() {
    local out="$LOGS/status.json" commits agents chats=null headline="" sessions count branch ahead dirty repos d f m oom oom_at="" was steer="" state="" hook
    # What every session of this project reads at its start, beyond the lab's own block: the
    # workspace's CLAUDE.md, rules without "paths:" and the index of the memory folder. And
    # how long the state file is. Both only grow unless someone tidies: the lab shows them.
    if [ -f "$ROOT/CLAUDE.md" ]; then
      steer="$( { cat "$ROOT/CLAUDE.md"
                  for f in "$ROOT"/.claude/rules/*.md; do if [ -f "$f" ] && ! grep -q '^paths:' "$f"; then cat "$f"; fi; done
                  cat "$HOME/.claude/projects/${ROOT//\//-}/memory/MEMORY.md"; } 2>/dev/null | wc -c )"
    fi
    if [ -f "$ROOT/.planning/STATE.md" ]; then state="$(wc -l < "$ROOT/.planning/STATE.md" 2>/dev/null)"; fi
    # How often the kernel ended a process here because the container was at its memory limit.
    # The count starts again with the container; when it moved since the last file, a
    # process was killed in this last minute: that time is kept, for the lab to say how
    # long ago it was.
    oom="$(awk '$1 == "oom_kill" { print $2 }' "${CGROUP:-/sys/fs/cgroup}/memory.events" 2>/dev/null)"
    if [[ "$oom" =~ ^[1-9][0-9]*$ ]]; then
      was="$(jq -r '"\(.oom_kills // 0) \(.oom_at // "")"' "$out" 2>/dev/null)"
      if [ -n "$was" ] && [ "${was%% *}" = "$oom" ]; then oom_at="${was#* }"; else oom_at="$(date +%s)"; fi
    fi
    # The project's start script, when this start of the container ran one (on_start).
    hook="$(jq -c -s 'first | select(type == "object") | {state: (.state | tostring), at: .at, code: (.code // null), seconds: (.seconds // null)}' "$LOGS/on-start.json" 2>/dev/null)"
    # One repository, as the file tells it: status_repo <folder> <how many commits>
    status_repo() {
      git -C "$1" log -n "$2" --format='%h%x09%ct%x09%an%x09%s' 2>/dev/null \
        | jq -R -s -c --arg branch "$(git -C "$1" symbolic-ref -q --short HEAD 2>/dev/null)" \
            --arg count "$(git -C "$1" rev-list --count HEAD 2>/dev/null)" \
            --arg ahead "$(git -C "$1" rev-list --count '@{upstream}..HEAD' 2>/dev/null)" \
            --arg dirty "$(git -C "$1" status --porcelain 2>/dev/null | wc -l | tr -dc 0-9)" \
            '{branch: $branch, commit_count: ($count | tonumber? // null), unpushed: ($ahead | tonumber? // null), dirty: ($dirty | tonumber? // null),
              commits: [split("\n")[] | select(length > 0) | split("\t") | select(length >= 4) | {sha: .[0], time: (.[1] | tonumber), author: .[2], subject: (.[3:] | join(" "))}]}' 2>/dev/null
    }
    commits="$(status_repo "$WORK" 10)"; [ -n "$commits" ] || commits='{}'
    # The project's further repositories, each a folder of /work/repos ("lab repo").
    repos="$(for d in "$ROOT"/repos/*/; do
        [ "$ROOT" != "$WORK" ] && [ -e "$d.git" ] || continue
        d="${d%/}"; status_repo "$d" 3 | jq -c --arg name "${d##*/}" '{name: $name} + .' 2>/dev/null
      done | jq -s -c '.[:20]' 2>/dev/null)"
    agents="$(find "$HOME/.claude/projects" -path '*/subagents/agent-*.jsonl' -mmin -10 2>/dev/null | while read -r f; do
        m="${f%.jsonl}.meta.json"; [ -f "$m" ] || continue
        jq -c 'select(.finished != true) | {role: (.agentType // "agent" | tostring), task: (.description // "" | tostring)}' "$m" 2>/dev/null
      done | jq -s -c '.[:30]' 2>/dev/null)"
    [ ! -f "$ROOT/.planning/HEADLINE.md" ] || headline="$(grep -m 1 '[^[:space:]]' "$ROOT/.planning/HEADLINE.md" 2>/dev/null | sed 's/^#* *//' | cut -c1-200)"
    sessions="$(tail -c 16384 "$LOGS/remote-control.log" 2>/dev/null | grep -o 'Capacity: [0-9]*/' | tail -n 1 | tr -dc 0-9)"
    # Without the folder this Claude Code keeps no such files: the chats are then not told, which is not "none".
    [ ! -d "$HOME/.claude/sessions" ] || chats="$(open_chats | jq -s -c '.[:20]' 2>/dev/null)"
    jq -n -c --arg name "$PROJECT" --arg headline "$headline" \
      --argjson written "$(date +%s)" --argjson code "$commits" --argjson agents "${agents:-[]}" \
      --argjson repos "${repos:-[]}" --arg sessions "$sessions" --arg oom "$oom" --arg oom_at "$oom_at" --arg steer "$steer" --arg state "$state" --argjson hook "${hook:-null}" --argjson chats "${chats:-null}" \
      '{format: 1, name: $name, written: $written, headline: $headline, sessions: (if $chats then ($chats | length) else ($sessions | tonumber? // null) end),
        branch: ($code.branch // ""), commit_count: $code.commit_count, unpushed: $code.unpushed, dirty: $code.dirty,
        commits: ($code.commits // []), agents: $agents, repos: $repos, oom_kills: ($oom | tonumber? // null), oom_at: ($oom_at | tonumber? // null),
        steering_bytes: ($steer | tonumber? // null), state_lines: ($state | tonumber? // null)}
        + (if $hook then {on_start: $hook} else {} end) + (if $chats then {chats: $chats} else {} end)' > "$out.tmp.$$" 2>/dev/null && mv -f "$out.tmp.$$" "$out" || rm -f "$out.tmp.$$"
  }
  write_status 2>>"$LOGS/loop.err"
  # A chat agent has no session header: what it must know about its surroundings (what
  # lasts, git, GitHub, the other sessions, tools) goes into its own memory file, which
  # every session in this container reads, "lab ask" and "lab chat --new" included.
  # What a chat agent is told has two parts. lab_notes is the block at the top of its
  # memory file: what is true in every session, and nothing else, because every session of
  # every project reads all of it. lab_topic is what is needed now and then (a worker team,
  # GitHub keys, further repositories, the commit hook's edge cases, the container), as
  # skills in the agent's home that are loaded when their topic comes up; the block names
  # each one. lab_facts is what both say about this project.
  lab_facts() {
    local n u; ws=0 og=0 gone="" cr="" wr="" ru="" ro="" wsd=""; [ "${ROOT:-}" != /work ] || ws=1
    wr="$(key_repos write)"   # the GitHub repository this project has a deploy key for, if any
    # cr: the remote of the code that already is that repository. What is said once it is
    # set is one line: the steps to set it are told only while they are still to do.
    [ -z "$wr" ] || cr="$(git -C "${WORK:-/work/repo}" config --get-regexp '^remote\..*\.url$' 2>/dev/null | awk -v r="$wr" '
      { u = $2; sub(/\.git$/, "", u); n = length(u) - length(r)
        if (n > 1 && substr(u, n + 1) == r && substr(u, n, 1) ~ /[:\/]/) { split($1, a, "."); print a[2]; exit } }')"
    # og: the project has the shared repositories of a worker team. ru and ro: what the
    # clones call them. gone: remotes that still name one the project no longer has.
    [ ! -d "${UPSTREAM:-/upstream}" ] || og=1
    ru="$(remote_for "${WORK:-/work/repo}" "${UPSTREAM:-/upstream}")"; ru="${ru:-origin}"
    wsd="${WORK:-/work/repo}"; wsd="${wsd%/repo}"   # the workspace's folder, /work
    ro="$(remote_for "$wsd" "${OUTER:-/outer}")"; ro="${ro:-origin}"
    if [ "$og" = 0 ]; then
      for n in $(git -C "${WORK:-/work/repo}" remote 2>/dev/null); do
        u="$(git -C "${WORK:-/work/repo}" config --get "remote.$n.url")"; [ "$u" != /upstream ] || gone="$gone \`$n\` of \`/work/repo\`"
      done
      for n in $( [ "$ws" = 0 ] || git -C "$wsd" remote 2>/dev/null ); do
        u="$(git -C "$wsd" config --get "remote.$n.url")"; [ "$u" != /outer ] || gone="$gone \`$n\` of \`/work\`"
      done
    fi
  }
  lab_notes() {
    local ws og gone cr wr ru ro wsd n f; lab_facts
    cat <<EOF
<!-- lab:begin (the lab writes this block again at each start of the container: what you change between the two markers is lost, the rest of the file is yours) -->
## Where you are: the chat agent of project "$PROJECT" in Agent Lab
You run in a container on the human's lab server. The human talks to you from the Claude app. The lab's control room, another Claude session on that server, runs the \`./lab\` commands for the human and may hand you a message with \`./lab ask\`. You cannot run \`./lab\`: when something needs it, ask the human to tell the control room.

This block holds what is true in every session. The rest is in skills named \`lab-...\`, which the lab writes for this project into \`~/.claude/skills/\`: load the one named below before you act on its topic, also when you think you remember it.

### Your folders
$( if [ "$ws" = 1 ]; then cat <<WS
- \`/work\` is the **workspace**, where every session starts: a git repository for what belongs to the agents of this project (its \`CLAUDE.md\`, \`.planning/\`, \`scripts/\`, \`rules/\`, \`.claude/\`), never published. $( if [ "$og" = 1 ]; then echo "Its remote \`$ro\` is \`/outer\`, \`projects/$PROJECT/workspace.git\` on the server."; else echo "It has no remote: it lives in this folder and nowhere else, so commit there, and there is nothing to push."; fi )
- \`/work/repo\` is the **code**, a separate repository inside it: the only thing that is published or upgraded from. $( if [ "$og" = 1 ]; then echo "Its remote \`$ru\` is \`/upstream\`, \`projects/$PROJECT/upstream.git\`."; elif [ -n "$wr" ]; then echo "Its remote is the project's repository on GitHub (skill \`lab-github-keys\`); the lab keeps no copy of it."; else echo "The lab keeps no repository for it: it is in this folder, and on GitHub once it is published (skill \`lab-github-keys\`)."; fi ) No agent file goes there (plans, notes, prompts, task lists, locks): whatever is in it gets published with it.
- The git status shown at the start of a session is the workspace's; for the code: \`git -C /work/repo status\`. Each has its own commits and its own push.
- Scripts go in \`/work/scripts\` and rules in \`/work/rules\`: write there, by those paths. \`.claude/scripts\` and \`.claude/rules\` are links to them, for what reads the old paths (Claude Code loads the rules through the link). Skills and agent definitions go straight into \`.claude/skills/\` and \`.claude/agents/\`. Never write through \`.agent/\`, also when \`/work/CLAUDE.md\` still says so (correct that line): depending on the session's permission mode, a write that goes into \`.claude/\` by a link asks the human, and a session nobody watches then waits for them, with everything queued behind it. Keep out of \`.claude/\` what does not have to be there.$( for n in scripts rules; do if [ -d "$wsd/.claude/$n" ] && [ ! -L "$wsd/.claude/$n" ]; then echo " In this workspace \`/work/$n\` was taken when the lab changed the layout, so \`.claude/$n\` is still a folder of its own: tell the human, who decides which of the two moves."; fi; done )
- Further code repositories go in \`/work/repos/<REPO>\`, and data that several repositories share in \`/work/data\`, which the workspace tracks.$( pu="$(key_repos push)"; [ -z "$pu" ] || echo " This project has a key for: $(for r in $pu; do printf '`%s`, ' "$r"; done | sed 's/, $//')." ) Before you add either, or commit data: skill \`lab-more-repositories\`.
WS
else echo "- \`/work/repo\` is your clone of the code, and where every session starts."; fi )
- \`/work\` is the project's permanent folder on the server: it stays through restarts, upgrades and a new container, with its uncommitted changes, and $( if [ "$og" = 1 ]; then echo "what is not pushed exists nowhere else: push what matters."; elif [ -n "$wr" ]; then echo "code that is not pushed to GitHub exists nowhere else: push what matters."; else echo "it is the only place your work exists until the code is published: commit what matters."; fi ) \`/home/chat\` (memory, settings, the login) stays too, and is not versioned. \`/tmp\` and whatever is installed outside those two are gone when the container is recreated.
$( [ ! -d "${FILES:-/files}" ] || echo "- \`${FILES:-/files}\`: documents the human gives this project without putting them in git (read-only, filled on the server, see \`./lab files\`). Look there when they mention a document." )

### The work is yours to lead
$( [ "$ws" = 0 ] || cat <<LEAD
- For separate roles (a builder, a tester, a reviewer, someone to search or to read), start subagents of your own with the Agent tool; definitions you want to keep go in \`.claude/agents/\`. Give each one that writes code a tree of its own (below), and merge what it made yourself.
- $( [ "$og" = 1 ] && echo "This project has the shared repositories of a worker team." || echo "This project has no worker team." ) A team is optional: containers that work unattended through many sessions, for a long job with a checkable end. Before you propose one, give it directions or merge its work: skill \`lab-leading-a-team\`.
LEAD
)
- The lab does not look into \`/work\`: it shows the human your commits, what is not pushed, the sessions open and the subagents at work.$( [ "$og" = 1 ] || echo " The control room reads your files only as the \`main\` you have committed." ) One line of it is yours: the first line of $( [ "$ws" = 1 ] && echo "\`/work/.planning/HEADLINE.md\`" || echo "\`/work/repo/.planning/HEADLINE.md\`" ) is shown as the project's headline. Keep it to what is being worked on and what waits for them.

### Git
- Git here is yours: commit, branch, merge and push when you decide$( [ "$ws" = 0 ] || echo ", in both repositories" ). Nobody pushes for you, and nothing of the lab stands between you and $( [ "$og" = 1 ] && echo origin || echo "your remotes" ). $( if [ "$og" = 0 ] && [ -z "$wr" ]; then echo "What others see is the \`main\` you have committed in \`/work/repo\`: the control room (\`./lab view\`), \`./lab publish\` and \`./lab upgrade\` read it from this folder, through this container. So finished work goes on \`main\`, committed"; elif [ -n "$wr" ]; then echo "What others see is \`main\` on GitHub, where the code is published (see **GitHub** below; in the lab's own project, \`./lab upgrade\` installs from there). So finished work goes to \`main\` and is pushed"; else echo "What others see is \`main\` of $( [ "$ws" = 1 ] && echo "the code's origin" || echo origin ): the human, the control room (\`./lab view\`), \`./lab publish\` and \`./lab upgrade\` read that and nothing else. So finished work goes there (\`git push origin HEAD:main\`)"; fi ); other branches are for you, pushed or not.
- $( if [ "$og" = 1 ]; then echo "While the project has no worker team, the repositories on the server take force-pushes and deletions too: rewrite or remove branches of your own as you see fit."; else echo "Branches of your own are yours to rewrite or remove."; fi ) Leave alone what has left the lab: a \`main\` that is on GitHub is what others cloned, \`./lab publish\` is a plain push, which fails once GitHub has commits it is not given, and \`./lab upgrade\` only moves forward.$( [ "$og" = 0 ] || echo " While a worker team's containers exist (until \`./lab stop\`), the server refuses force-pushes and deletions in both repositories, because the workers build on what is pushed: a rejected \`--force\` then means exactly that." )
- When a push is rejected, someone else pushed ($( [ "$og" = 1 ] && echo "another session, a worker team, the lab itself with \`./lab steer\` or a license at publishing" || echo "another session, or the human on GitHub" )): \`git pull --rebase\`, then push again.$( [ -z "$gone" ] || printf '\n%s' "- The lab set this project's shared repositories aside (it has no worker team), and these remotes still name them:$gone. Fetches and pushes there stop working with this container at the latest. Remove each (\`git remote remove <name>\`) once you have made a local branch of anything of it you still want$( [ -z "$wr" ] || echo "; if it was \`origin\`, the GitHub address takes that name (see **GitHub** below)" )." )
- Your commits carry \`$PROJECT/agent-0 <agent-0@lab.local>\`: agent work is committed as agent work. Don't use the human's name or e-mail as the author on your own.
- A hook from the lab ends the message of every \`git commit\` and merge with \`Assisted-by: <model>\`$( [ -z "${LAB_GIT_COAUTHOR:-}" ] || echo " and with \`Co-authored-by:\` naming the human" ). End your commit messages with the attribution lines Claude Code asks for: the hook takes the model's name from them and removes them. Write no \`Assisted-by\` or \`Co-authored-by\` line of your own, and never commit with \`--no-verify\`. After a \`git revert\` or \`git cherry-pick\`, which don't run the hook: \`git commit --amend --no-edit\`. Look at \`git log -1\` after the first commit of a session. When the lines are missing, when the project has hooks of its own, or for another identity: skill \`lab-commit-hook\`.

### GitHub
- $( if [ -n "$wr" ] && [ -n "$cr" ]; then echo "You push the code to \`git@${GH_HOST:-github.com}:$wr.git\` yourself, when you decide: it is the remote \`$cr\` of \`/work/repo\`, with a deploy key that reaches that repository and nothing else. Nothing else publishes the code."; elif [ -n "$wr" ]; then echo "This project has a deploy key for \`git@${GH_HOST:-github.com}:$wr.git\`, with write access: you push the code there yourself, and nothing else publishes it. It is not a remote of \`/work/repo\` yet: the skill below has the steps."; else echo "Nothing pushes this project's code to GitHub by itself: the control room runs \`./lab publish $PROJECT\` when the human asks, and that takes \`main\` and nothing else. Commits wait until then: say so when it matters."; fi )
- This container has no GitHub token and no \`gh\`: no pull requests, issues, releases or Actions. Never ask for a token in the chat. What needs an account on GitHub, the human does there.
- Before the first push to a repository, when a push or a fetch is refused (\`Permission denied\`, \`Repository not found\`), for a second repository or a read-only key, and for what publishing does: skill \`lab-github-keys\`.

### Other sessions in this clone
- Every session with you works in $( [ "$ws" = 1 ] && echo "\`/work\` and \`/work/repo\`" || echo "\`/work/repo\`" ): up to $(chats) from the Claude app, each \`./lab ask\`, each \`./lab chat --new\`. They share one working tree, one index and one checked-out branch$( [ "$ws" = 0 ] || echo " in each of the two" ).
- Run \`git status\` before you edit. Uncommitted changes that are not yours belong to another session: leave them, and commit your own files by name (\`git add <paths>\`, not \`git add -A\`).
- Switching branch, \`git stash\`, \`git reset --hard\` and a rebase change the files under every other session, and under your subagents. Stay on \`main\` there. For work on another branch, and for each subagent that writes code, use a tree of its own: \`git -C /work/repo worktree add $( [ "$ws" = 1 ] && echo /work/.trees || echo /work )/<branch> -b <branch>\` (it stays with the folder$( [ "$ws" = 0 ] || echo ", and the workspace does not track \`.trees/\`" )). If it has to happen in \`/work/repo\`, find the other sessions with ListAgents, ask them with SendMessage, and wait for their answer.

$( [ "$ws" = 0 ] || cat <<STEER
### The files that steer you
- Every session reads this block, \`/work/CLAUDE.md\` and the index of your memory folder. Keep \`/work/CLAUDE.md\` to what is true in every session and \`.planning/STATE.md\` to what is open (what waits for the human, what is in progress, what comes next). What was done is in git: a file that lists finished work only grows, and what it says goes stale.
- Lasting feedback from the human about this project goes into \`/work/CLAUDE.md\`, with its reason: the workspace is versioned and your home is not. Memory is for what no project file can hold.
- The skill \`tidy\` (\`/tidy\`) audits these files against the code and git, and cleans them when you or the human ask. It, the \`lab-\` skills and this block are the lab's: report what is wrong in them to the human, a change belongs in the lab's own project. A worker team's board keeps the shape the team works with.
STEER
)

### Tools
- $(tools_text)
$( for f in "${SERVICES:-/services}"/*.env; do [ -r "$f" ] || continue; n="${f##*/}"; n="${n%.env}"
  echo "- The lab runs the service \`$n\` beside this container, for this project alone: \`$(sed -n 's/^HOST=//p' "$f" | head -n 1):$(sed -n 's/^PORT=//p' "$f" | head -n 1)\`, user and password in \`$f\` (read-only: keep the password out of every repository)."; done )
- For a system package, more memory or cores, a service that does not answer, what installs without root and where it stays, or something that must run whenever this container starts (the lab runs an executable \`/work/.claude/scripts/on-start\`): skill \`lab-container\`.
<!-- lab:end -->
EOF
  }
  # lab_topic list | <name>: the names of the skills, or the text of one
  lab_topic() {
    local ws og gone cr wr ru ro wsd; [ "$1" = list ] || lab_facts
    case "$1" in
      # A project from before workspaces has neither further repositories nor a team to lead.
      list) [ "${ROOT:-}" = /work ] && echo "leading-a-team github-keys more-repositories commit-hook container" || echo "github-keys commit-hook container" ;;
      leading-a-team) cat <<EOF
---
name: lab-leading-a-team
description: How the chat agent of a lab project works with a worker team - what a team is and when to propose one, where its board and its branch are, how to merge its code and give it directions. Read before proposing, directing, merging or waiting for a worker team.
---
# A worker team in this project

Written by the lab for the project "$PROJECT", again whenever something it says changes. Its facts are this project's.

- A worker team is optional: containers that work unattended through many sessions, on the workers' credential. Propose one to the human for a long job with a checkable end; otherwise do without.
$( if [ "$og" = 1 ]; then cat <<TEAM
- The control room can give this project a worker team (\`./lab team $PROJECT --spec FILE\`), and you lead it. Its board is in the workspace: \`SPEC.md\`, \`tasks/<id>.json\`, \`current_tasks/\` (locks), \`NOTES.md\`, \`notes/agent-N.md\`, \`DONE.md\`. Run \`git pull\` in \`/work\` to see where it stands.
- Its code goes to the branch named in \`/work/.lab/branch\` (\`team\` unless the human chose another), never to \`main\`. See it with \`git -C /work/repo fetch $ru\` and \`git -C /work/repo log main..$ru/team\`. Merge what is good into \`main\` (\`git merge $ru/team\`, tests, push): \`main\` is yours and the human's. To give the team your newer \`main\`, merge it into the branch and push that (\`git push $ru HEAD:team\` from a tree that has the merge); never rebase a pushed branch.
- Directions: add a message to \`/work/NOTES.md\` under **Messages from the human**, as \`### <UTC time> · from the lead\` and the text below it, commit and push in \`/work\`. Workers look there at each pull, treat it as top priority and mark it handled. A new task is a file \`tasks/<id>.json\` in the format of the others. Deleting \`DONE.md\` sets a finished team to work again.
- Starting, stopping and scaling the team is the control room's (\`./lab start\`, \`stop\`, \`pause\`, \`status $PROJECT\`): ask the human.
TEAM
else cat <<NOTEAM
- This project has no worker team, and so no repository of the lab's: there is your folder and, for the code, GitHub. If the human wants a team (\`./lab team $PROJECT --spec FILE\`, the control room's), the lab then makes two shared repositories on the server from what you have committed on \`main\`, in the code and in the workspace. So commit before it starts. You reach them once your container is recreated (\`./lab chat-stop $PROJECT\`, \`./lab chat $PROJECT\`): they become remotes of your two clones, and this skill then says how to lead the team.
NOTEAM
fi )
EOF
      ;;
      github-keys) cat <<EOF
---
name: lab-github-keys
description: How this lab project reaches GitHub - its deploy keys and the exact addresses to use, setting the remote of the code, a second repository or a read-only key, what ./lab publish does, and what Permission denied or Repository not found means. Read before the first push to a repository, when a push or fetch is refused, and before telling the human how the code gets published.
---
# This project and GitHub

Written by the lab for the project "$PROJECT", again whenever something it says changes. Its facts are this project's.

$( wr="$(key_repos write)"; pu="$(key_repos push)"; rd="$(key_repos read | sed "s|.*|\`git@${GH_HOST:-github.com}:&.git\`|" | paste -sd, - | sed 's/,/, /g')"
if [ -n "$wr" ]; then cat <<KEY
- This project has a deploy key for the code's repository, \`git@${GH_HOST:-github.com}:$wr.git\`, with write access: you push the code there yourself, when you decide. Nothing else publishes it, and \`./lab publish\` is not used for this project. That key reaches that repository and nothing else of the account.
$( if [ -n "$cr" ]; then echo "- It is the remote \`$cr\` of \`/work/repo\`. Write a GitHub address exactly as this block shows it, with \`.git\`: the lab's git settings pick the key by it.$( [ "$og" = 0 ] || echo " The remote \`$ru\` (\`/upstream\`) is only what a worker team works on and what \`./lab view\` shows the control room: push \`main\` there when a team should start from it or the control room asks to read the files." )"; else cat <<SETUP
$( if [ "$og" = 1 ]; then cat <<SHARED
- Make it the code's remote, once: \`git -C /work/repo remote rename origin lab\`, \`git -C /work/repo remote add origin git@${GH_HOST:-github.com}:$wr.git\`, \`git -C /work/repo fetch origin\`, then \`git -C /work/repo push -u origin main\` (merge first if GitHub has commits you lack). Write the address exactly so, with \`.git\`: the lab's git settings pick the key by it. The remote \`lab\` (\`/upstream\`) is then only what a worker team works on and what \`./lab view\` shows the control room: push \`main\` there when a team should start from it or the control room asks to read the files.
SHARED
else cat <<ALONE
- Make it the code's \`origin\`, once: \`git -C /work/repo remote add origin git@${GH_HOST:-github.com}:$wr.git\` (\`remote set-url origin ...\` if the name is taken by another address), \`git -C /work/repo fetch origin\`, then \`git -C /work/repo push -u origin main\` (merge first if GitHub has commits you lack). Write the address exactly so, with \`.git\`: the lab's git settings pick the key by it. It is the code's only remote: the lab keeps no copy.
ALONE
fi )
SETUP
fi )
- \`Permission denied (publickey)\` or \`Repository not found\` at a push means that the human has not added the key on GitHub yet, or without write access: \`./lab key $PROJECT\` on the server prints the key and the steps again, and \`./lab key $PROJECT --add\` has the lab add it with its own GitHub token, after the human's approval. Ask them; don't look for another way.
KEY
else cat <<NOKEY
$( if [ "$og" = 1 ]; then cat <<SHARED
- origin is not GitHub, and nothing keeps the two in step. Today the way out is \`./lab publish $PROJECT\`, which the control room runs on the server when the human asks. It pushes \`main\` of origin, and no other branch and no tag, to the repository named \`$PROJECT\` under the lab's GitHub account (\`LAB_GITHUB_OWNER\`), creating it private if it does not exist. It is a plain push: it fails if that repository has commits origin lacks. If the project has no license file, publishing first commits the lab's default license to \`main\`, except in a project copied from another repository (\`--from\`), which keeps its own terms.
- So commits that are ahead of GitHub wait until the human asks for a publish. Say so when it matters.
SHARED
else cat <<ALONE
- Nothing pushes this project's code to GitHub by itself. Today the way out is \`./lab publish $PROJECT\`, which the control room runs on the server when the human asks. It takes the \`main\` you have committed in \`/work/repo\` (through this container, which must be running), and no other branch and no tag, to the repository named \`$PROJECT\` under the lab's GitHub account (\`LAB_GITHUB_OWNER\`), creating it private if it does not exist. It is a plain push: it fails if that repository has commits your \`main\` lacks. The lab commits nothing into your code: if the project should have a license file, add it yourself.
- So commits wait in this folder until the human asks for a publish. Say so when it matters.
ALONE
fi )
- The human can give this project a deploy key instead (\`./lab key $PROJECT\` on the server, then one step on GitHub, or \`./lab key $PROJECT --add\`, with which the lab does that step): from then on you push to its GitHub repository yourself, and the lab's block says so.
NOKEY
fi
[ -z "$pu" ] || for r in $pu; do if [ -d "$wsd/repos/${r#*/}/.git" ]; then echo "- \`/work/repos/${r#*/}\` is \`git@${GH_HOST:-github.com}:$r.git\`, with a deploy key of its own that reaches that repository and no other. \`Permission denied\` or \`Repository not found\` there means the key is not on GitHub, or without write access, or the repository is not there: ask the human for \`./lab key $PROJECT --write $r --add\`."; else echo "- A deploy key of its own, with write access, for a second repository: \`git@${GH_HOST:-github.com}:$r.git\`. It is not the code's and is no remote of \`/work/repo\` unless you make it one: clone it to \`/work/repos/${r#*/}\`, where the lab's status shows it (or, if it is empty, \`git init\` there and \`git remote add origin git@${GH_HOST:-github.com}:$r.git\`). When it holds the content of a folder that lies elsewhere (one inside \`/work/repo\` that the code ignores, or \`/work/data\`), that folder is made a repository of its own instead, with its own commits and its own push. Write the address exactly so, with \`.git\`: git then goes through the ssh host \`lab-key-${r%%/*}--${r#*/}\`, which carries that repository's key and no other, and shows the address as \`git@lab-key-${r%%/*}--${r#*/}:$r.git\`. Each key reaches its one repository: the code's key cannot push here, nor this one there. \`Permission denied\` or \`Repository not found\` means the key is not on GitHub yet, or without write access: ask the human for \`./lab key $PROJECT --add\`."; fi; done
[ -z "$rd" ] || echo "- Read-only deploy keys: $rd. Fetch or clone from these addresses, written exactly so; a push there is refused." )
- Nothing brings commits from GitHub into your clone by itself. To take newer commits from a repository you can read, fetch its address, merge and push.
- The keys work for git over ssh and nothing else: this container has no GitHub token and no \`gh\`, so no pull requests, issues, releases or Actions. Public pages and repositories can be read without a key. Never ask for a token in the chat. What needs an account on GitHub, the human does there.
EOF
      ;;
      more-repositories) cat <<EOF
---
name: lab-more-repositories
description: How a lab project keeps more than one code repository (/work/repos) and the data they share (/work/data, SQLite files, datasets) - where each goes, how to ask for a new repository, when and how to commit data. Read before adding a repository, creating /work/data, or committing a database.
---
# More repositories in this project, and the data they share

Written by the lab for the project "$PROJECT", again whenever something it says changes. Its facts are this project's.

- A project can hold more than one code repository: a second service, a library, anything with a GitHub repository of its own that is developed together with the rest. \`/work/repo\` stays the first; each further one is a clone of its own in \`/work/repos/<REPO>\`, named as on GitHub. $( pu="$(key_repos push)"; if [ -n "$pu" ]; then echo "This project has a key for: $(for r in $pu; do printf '`%s` (in `/work/repos/%s`), ' "$r" "${r#*/}"; done | sed 's/, $//'). The skill \`lab-github-keys\` has the addresses."; else echo "This project has none yet."; fi ) For a new one, ask the human to tell the control room: \`./lab repo $PROJECT add OWNER/REPO --add\` makes its key and, if needed, the repository on GitHub; a minute later the lab's block and its skills name it.
- Databases and other data that several repositories use and improve (SQLite files, datasets) go in \`/work/data\`: outside every code repository, so that all of them read and write the same files at one path. Have the code take that path from a setting or an environment variable, never from a copy inside a repository. The workspace tracks that folder: \`git add data\` and a commit in \`/work\` at each state worth keeping (a schema change, an import, before a risky migration) give the data a history you can go back to, private like the rest of the workspace. Commit a SQLite file only when nothing writes to it, and never its \`-wal\`, \`-shm\` or \`-journal\` files (ignore them); subagents working at the same time write to the same files. Every commit of a database keeps a whole copy: for one of hundreds of megabytes, ignore the file and commit a dump or a script that rebuilds it instead.$( [ "$og" = 1 ] && echo " The workspace is pushed to the lab server, where a worker team clones it, data included: keep that in mind for its size." || echo " The workspace has no remote, so this history is on this server and nowhere else: it is not a backup. If the data must exist elsewhere, say so to the human, or give it a repository of its own on GitHub (a key as above)." )
$( grep -qsx '/repos/' "$wsd/.gitignore" || echo "- The workspace must not track the further repositories: \`/work/.gitignore\` needs the line \`/repos/\` beside \`/repo/\`. Add it, and commit that." )
- What the lab's block says under "Git" and "Other sessions in this clone" holds for each repository: its own commits and push, the lab's commit hook (a clone gets it by itself), no branch switching under other sessions, and a tree of its own for a subagent (\`git -C /work/repos/<REPO> worktree add /work/.trees/<REPO>-<branch> -b <branch>\`). Keep in \`/work/CLAUDE.md\` what each repository is for and how they depend on each other: the lab knows their names, not their purpose.
EOF
      ;;
      commit-hook) cat <<EOF
---
name: lab-commit-hook
description: How commits are signed in a lab project - the git identity of the agent, the hook that writes Assisted-by and Co-authored-by, what to do when the lines are missing, after a revert, cherry-pick or rebase, with hooks of the project or husky, or when the human wants another identity. Read in any of those cases.
---
# Identity and the commit hook

Written by the lab for the project "$PROJECT", again whenever something it says changes. Its facts are this project's.

- Your commits carry \`$PROJECT/agent-0 <agent-0@lab.local>\`: agent work is committed as agent work, also in a repository whose earlier commits carry the human's name, and it stays so when the project is published. The lab sets that in \`~/.gitconfig\` at each start of the container. Don't use the human's name or e-mail as the author on your own. If they ask for another identity, set it in the clone (\`git config user.name ...\`, \`git config user.email ...\` in \`/work/repo\`); it holds until the container is recreated.
- A hook from the lab (\`.git/hooks/commit-msg\`$( [ "$ws" = 0 ] || echo ", in both repositories" )) ends the message of every \`git commit\` and merge with \`Assisted-by: <model>\`, the record of which model did the work$( [ -z "${LAB_GIT_COAUTHOR:-}" ] || echo ", and with \`Co-authored-by:\` naming the human, which is how GitHub counts the commit for them" ). End your commit messages with the attribution lines Claude Code asks for: the hook takes the model's name from them, then removes them and the session link. Write no \`Assisted-by\` or \`Co-authored-by\` line of your own, and never commit with \`--no-verify\`. \`git revert\`, \`git cherry-pick\` and a rebase don't run the hook: after a revert or cherry-pick, run \`git commit --amend --no-edit\`, which does. A project with its own \`commit-msg\` hook or \`core.hooksPath\` (husky) keeps it: the lab's hook runs first and then passes the message on to it. If \`npm install\` sets \`core.hooksPath\` again, the lines are missing until the next session starts: then write \`Assisted-by: <your model>\` yourself. Look at \`git log -1\` after the first commit of a session.
EOF
      ;;
      container) cat <<EOF
---
name: lab-container
description: What the container of a lab project gives the agent and what survives it - the permanent folder and the home, what the lab shows of the work, a database service beside the container, cores and memory, what installs without root, how to get a system package, the start script the lab runs at each start of the container. Read before installing a tool, when a process is killed, when a service does not answer, when something must run or keep running without a session open, and before relying on a file outside /work.
---
# This container

Written by the lab for the project "$PROJECT", again whenever something it says changes. Its facts are this project's.

## What lasts and what does not
- $( if [ "$ws" = 1 ]; then echo "\`/work\`, with \`/work/repo\` in it: your clones and working trees, and whatever else you keep there. It"; else echo "\`/work\`, with your clone \`/work/repo\` in it. It"; fi ) is the project's permanent folder on the server (\`projects/$PROJECT/work\`): it stays through a restart, \`./lab chat-stop\`, new tools, a new worker image and a reboot, with its uncommitted changes, local branches and stashes. Nothing of the lab reads or changes it. It goes only when the human deletes the project, and $( if [ "$og" = 1 ]; then echo "what is not pushed exists nowhere else: push what matters."; elif [ -n "$wr" ]; then echo "code that is not pushed to GitHub exists nowhere else: push what matters."; else echo "it is the only place your work exists until the code is published: commit what matters."; fi )
- \`/tmp\` and whatever you install outside \`/work\` and \`/home/chat\` live in the container and are gone when it is recreated (\`./lab chat-stop\`, new tools, a new worker image).
- $( if [ "$og" = 0 ]; then echo "Nothing of this project is kept on the server outside this folder and your home: no repository of the lab stands between you and GitHub."; elif [ "$ws" = 1 ]; then echo "The two shared repositories, \`projects/$PROJECT/workspace.git\` and \`projects/$PROJECT/upstream.git\` on the server, are outside the container and stay.$( [ -n "$wr" ] && echo " With the code's repository on GitHub, they are your remotes." || echo " They are your only remotes." )"; else echo "\`origin\` = \`/upstream\`: the project's repository, \`projects/$PROJECT/upstream.git\` on the server. It is outside the container and stays. It is your only remote."; fi )
- \`/home/chat\`: your home (memory, settings, the login). It is on the server and stays, but it is not versioned, and it is deleted with the project.$( [ "$ws" = 0 ] || echo " What should be versioned belongs in the workspace." )
$( [ ! -d "${FILES:-/files}" ] || echo "- \`${FILES:-/files}\`: documents the human gives this project without putting them in git (read-only, filled on the server, see \`./lab files\`). Look there when they mention a document." )

## What the lab shows of you
- The lab does not look into \`/work\`. Every minute its loop in this container writes \`/logs/status.json\` from the outside of your work, and \`./lab status\` and the dashboard show that: the last commits of the branch checked out in \`/work/repo\` and how many are not pushed, the same for each repository in \`/work/repos\` with the number of files not committed, the sessions open, and the subagents at work with their role. Nothing to do for it.$( [ "$og" = 1 ] || echo " When the control room wants to read your files (\`./lab view\`), it asks git in this container for the \`main\` you have committed, in \`/work/repo\` and in \`/work\`: what is not committed on \`main\` it never sees." )
- One line is yours: the first line of $( [ "$ws" = 1 ] && echo "\`/work/.planning/HEADLINE.md\`" || echo "\`/work/repo/.planning/HEADLINE.md\`" ) is shown as the project's headline. Keep it to what the human should know at a glance (what is being worked on, what waits for them), and change it when that changes.

## What runs when the container starts
- Nothing of yours runs by itself after this container is started or recreated (\`./lab chat-stop\` and \`./lab chat\`, new tools, a restart of the server): a Claude Code \`SessionStart\` hook runs only once someone opens a session. For what must be up before that (a watcher, a scheduler, a local server), the lab runs one script: \`/work/.claude/scripts/on-start\`, if it is a file and executable (\`chmod +x\`; it is the file \`/work/scripts/on-start\`, and that is the path to write it by). No setting and no word to the control room is needed, and without the file nothing changes.
- It runs once at each start of the container, as your user, with no arguments and no terminal, from \`/work\`, in the background: nothing waits for it. It is not run when you create or change it: run it yourself that once. So make it safe to run twice (check what is already running), and have it start long-running work detached (\`setsid nohup ... > some.log 2>&1 &\`) and return within seconds: a script still running after ${ON_START_TIMEOUT:-120} seconds is ended, together with what it had started without \`setsid\`. Programs it needs must be in \`/work\` or \`/home/chat\`: what was installed elsewhere is gone in a new container.
- Its output is appended to \`/logs/on-start.log\`, and \`/logs/on-start.json\` says how the last run went (\`ok\`, \`failed\` with its exit code, \`timeout\`). \`./lab status\` shows the human when it last ran, and warns when it failed or was ended: exit with 0 unless something is really wrong. What it started is yours to watch; the lab does not restart it while the container runs.

$( sv="$(for f in "${SERVICES:-/services}"/*.env; do [ -r "$f" ] || continue; f="${f##*/}"; echo "${f%.env}"; done)"
[ -z "$sv" ] || { echo "## Services"; for n in $sv; do
  echo "- The lab runs \`$n\` beside this container, for this project alone: reach it as \`$(sed -n 's/^HOST=//p' "${SERVICES:-/services}/$n.env" | head -n 1):$(sed -n 's/^PORT=//p' "${SERVICES:-/services}/$n.env" | head -n 1)\`. Host, port, user and password are the lines \`HOST=\`, \`PORT=\`, \`USER=\` and \`PASSWORD=\` of \`${SERVICES:-/services}/$n.env\` (read-only). Read the file where the password is needed, and keep it out of every repository.$( [ "$n" != sqlserver ] || echo " It is SQL Server, Developer edition (for development and testing, not production data), with at most 3 GB of memory; \`sa\` is its administrator, so creating, dropping and resetting databases is yours to do in SQL. It has no client tools for you: install a driver or \`sqlcmd\` yourself (under \`/home/chat\`, which stays)." )"
done
echo "- A service is a container of its own that the lab starts, not yours: you cannot start, stop or restart it, it keeps running between your sessions and when your container is recreated, and only this container reaches it (no port on the server, no Internet for it, no other project). Its data is on the server (\`projects/$PROJECT/services/<service>/data\`), stays through restarts and upgrades, and is deleted only when the human asks for that. If it does not answer, ask the human to tell the control room: \`./lab service $PROJECT\` shows its state (also when it was killed for memory), \`./lab service $PROJECT restart <service>\` restarts it."; } )

## Tools, cores and memory
- $(tools_text)
- This container may use the cores and the memory the lab gives it: \`nproc\` and \`cat /sys/fs/cgroup/memory.max\` (bytes) tell them as they are now. \`cat /sys/fs/cgroup/memory.swap.max\` tells the swap it may use on top (0: none; work that reaches into swap gets slow, so watch \`memory.swap.current\` in a job that crawls). A process that takes the container past both is ended by the kernel (a build or a job that dies with "Killed"; \`oom_kill\` in \`/sys/fs/cgroup/memory.events\` counts them), and the lab's status shows that it happened. More, or less, is the human's to give: \`./lab limits $PROJECT --cpus N --memory SIZE --swap SIZE\` through the control room, which applies without a restart; swap exists only once the human has made a swap file on the server (\`./lab swap\` tells them how).
- What installs without root (\`python3 -m venv\`, \`pip\`, \`npm\`) works, and is gone with the container unless it is under \`/home/chat\`. A browser does not install that way: it needs system packages.$( [ "${LAB_PODMAN:-}" != 1 ] || printf '\n%s' "- Rootless Podman: the human had this container created for it (\`./lab podman $PROJECT on\`). User namespaces are allowed, \`/dev/fuse\` and \`/dev/net/tun\` are there, and \`/etc/subuid\` and \`/etc/subgid\` give you the ids 100000-165535. You are still not root, and the container has no capability more than the others: \`newuidmap\` and \`newgidmap\` carry the one each needs as a file capability, in place of setuid. Podman's warning that \`/\` is not a shared mount is expected and harmless here, unless a container of yours must see mounts made after it started. There is no systemd and no cgroup you can write: put \`cgroups = \"disabled\"\` under \`[containers]\`, and \`cgroup_manager = \"cgroupfs\"\` and \`events_logger = \"file\"\` under \`[engine]\`, in \`~/.config/containers/containers.conf\`. Images and containers are kept under \`/home/chat/.local/share/containers\`, which stays. To check an nftables ruleset, be root in a network namespace of your own: \`unshare -rn nft -c -f <file>\`. When Podman is refused something (\`Operation not permitted\`, a mount, \`newuidmap\`), report the exact message to the human: what the container is allowed is the lab's to change, in its own project.")
- Claude Code here is the version the image had when this container was created (\`claude --version\`); it does not update itself. When a model or a feature is missing because it is old, ask the human to tell the control room: \`./lab update-claude $PROJECT\` puts the newest in the image and recreates this container when no session with you was active for a while and no \`./lab ask\` is working (every session closes, \`/work\` and your home stay). Say first what you have running here (a job, a download): it ends with the container.
- For a system package, ask the human to tell the control room: \`./lab tools $PROJECT add <debian package...>\` (\`chromium\`, \`ffmpeg\`, ...). Your container is then recreated (\`./lab chat-stop $PROJECT\`, \`./lab chat $PROJECT\`): every session with you closes, and \`/work\` stays as it is. What no Debian package provides has to go into the worker image, in the lab's own project.
EOF
      ;;
    esac
  }
  # The skills are files of the lab in the agent's home, like the block: written when what
  # they say changed, and never touched otherwise.
  topic_skills() {
    local t d
    for t in $(lab_topic list); do
      d="$HOME/.claude/skills/lab-$t"; mkdir -p "$d" || return 1
      lab_topic "$t" > "$d/SKILL.md.tmp.$$" || { rm -f "$d/SKILL.md.tmp.$$"; return 1; }
      if cmp -s "$d/SKILL.md.tmp.$$" "$d/SKILL.md"; then rm -f "$d/SKILL.md.tmp.$$"; else mv -f "$d/SKILL.md.tmp.$$" "$d/SKILL.md"; fi
    done
  }
  # The block goes at the top of the memory file, in place of the one from the last start;
  # the agent's and the human's own lines are kept. A block whose end marker is gone is
  # left alone, so that nothing of theirs is cut away with it.
  chat_notes() {
    local f="$HOME/.claude/CLAUDE.md" t; t="$f.tmp.$$"
    mkdir -p "$HOME/.claude"
    {
      lab_notes
      [ ! -f "$f" ] || awk -v whole="$(grep -c '^<!-- lab:end -->$' "$f")" '
        whole > 0 && index($0, "<!-- lab:begin") == 1 { skip = 1; next }
        skip { if ($0 == "<!-- lab:end -->") { skip = 0; whole-- } next }
        index($0, "Documents the human gives this project without putting them in git are in ") == 1 { next }   # the note of earlier versions
        !seen && $0 == "" { next }
        { if (!seen) print ""; seen = 1; print }' "$f"
    } > "$t" || { rm -f "$t"; return 1; }
    if cmp -s "$t" "$f"; then rm -f "$t"; else mv -f "$t" "$f"; fi
    topic_skills
  }
  chat_notes 2>>"$LOGS/loop.err"
  # Skills the lab gives every chat agent (worker/skills/ in the kit, in the image under
  # /usr/local/share/lab/skills) go into its home at each start, where every session of
  # every project finds them: an upgrade of the lab reaches the agents this way, and the
  # lab never writes into /work. A skill of that name in the home is replaced; the
  # agent's other skills, there and in its workspace, are left alone.
  lab_skills() {
    local src="${LAB_SKILLS:-/usr/local/share/lab/skills}" d n to
    [ -d "$src" ] || return 0
    for d in "$src"/*/; do
      [ -f "$d/SKILL.md" ] || continue
      n="$(basename "$d")"; to="$HOME/.claude/skills/$n"
      ! diff -rq "$d" "$to" >/dev/null 2>&1 || continue
      mkdir -p "$HOME/.claude/skills" && rm -rf "$to.tmp.$$" && cp -r "$d" "$to.tmp.$$" || { rm -rf "$to.tmp.$$"; return 1; }
      rm -rf "$to" && mv "$to.tmp.$$" "$to"
    done
  }
  lab_skills 2>>"$LOGS/loop.err"
  share_login
  # Remote Control redraws its screen into the log all day (over a megabyte an hour): start
  # it over when it gets large. ./lab status only reads its last lines.
  trim_log() {
    local f="$LOGS/remote-control.log"
    [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -lt 4000000 ] || : > "$f"
  }
  # A key the human makes later ("lab key") is taken up, and the agent told, without a restart.
  ( n=0; while :; do sleep 15; share_login; trim_log; github_keys; chat_notes; n=$((n + 1)); [ $((n % 4)) != 0 ] || write_status; done ) 2>>"$LOGS/loop.err" &
  while [ "$stopping" = 0 ]; do
    share_login; use_account
    if ! claude auth status >/dev/null 2>&1; then
      state needs-login "run ./lab chat-login --all"; nap 20; continue
    fi
    if [ -e "$CONTROL/PAUSE" ]; then state paused; nap 20; continue; fi
    trust_dir "$ROOT"
    free_hand 2>>"$LOGS/loop.err"
    state running "Remote Control: open \"$PROJECT\" in the Claude app (${MODEL:-default model})"
    claude remote-control --name "$PROJECT" --remote-control-session-name-prefix "$PROJECT" \
      --spawn same-dir --capacity "$(chats)" --permission-mode bypassPermissions \
      >>"$LOGS/remote-control.log" 2>&1 &
    cpid=$!
    wait "$cpid"; rc=$?
    if [ "$stopping" = 1 ]; then wait "$cpid" 2>/dev/null; fi
    cpid=""
    [ "$stopping" = 1 ] && break
    state backoff "remote-control exited ($rc), restarting in 30s"
    nap 30
  done
  state stopped "container stopped"
  exit 0
fi

# Whatever a tool prints or a file read returns stays in the context and is paid for again
# on every later step: cap both, so that one careless command can't bloat a session.
export BASH_MAX_OUTPUT_LENGTH="${BASH_MAX_OUTPUT_LENGTH:-10000}"                                    # characters
export CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS="${CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS:-10000}"

backoff=60
allowance=""
while [ "$stopping" = 0 ]; do
  if [ -e "$CONTROL/PAUSE" ]; then state paused; nap 20; continue; fi
  [ -z "${SWARM_SHARE:-}" ] || swarm_settle

  if ! fresh_clones 2>>"$LOGS/loop.err"; then
    state error "git clone failed, see loop.err"; nap 60; continue
  fi
  cd "$ROOT" || continue

  if [ -n "${SWARM_SHARE:-}" ]; then
    # The lab reads these states to end a phase (labswarm.py): "done", "spent" and "reported".
    if [ "${SWARM_PHASE:-work}" = report ] && [ -e REPORT.md ]; then state reported "the report is written"; idle 300; continue; fi
    if [ "${SWARM_PHASE:-work}" = work ] && swarm_finished; then state "done" "every task is done"; idle 300; continue; fi
    allowance="$(swarm_left)"
    if [ -z "$allowance" ]; then
      swarm_release 2>>"$LOGS/loop.err"
      state spent "this agent's share of the budget (\$$SWARM_SHARE) is used up"; idle 300; continue
    fi
    if [ -n "${MAX_BUDGET_USD:-}" ]; then allowance="$(awk -v a="$allowance" -v b="$MAX_BUDGET_USD" 'BEGIN { print (b > 0 && b < a ? b : a) }')"; fi
  elif [ -e DONE.md ]; then
    # Finished. Idle cheaply; resume if someone deletes DONE.md.
    state "done" "DONE.md present"; idle 300; continue
  fi

  if [ "${SWARM_PHASE:-}" = report ]; then
    prompt_file=.lab/REPORT_PROMPT.md; kind=report
  elif [ -e .lab/bootstrapped ]; then
    prompt_file=.lab/AGENT_PROMPT.md; kind=work
  elif [ "$AGENT_ID" = 1 ]; then
    prompt_file=.lab/INIT_PROMPT.md; kind=init
  else
    state waiting "agent 1 is bootstrapping the project"; idle 60; continue
  fi
  if [ ! -f "$prompt_file" ]; then state error "missing $prompt_file in repo"; nap 300; continue; fi
  if [ "$kind" = work ] && all_claimed; then
    state waiting "every open task is claimed by another agent"; idle 120; continue
  fi

  head="$(git -C "$WORK" rev-parse --short=8 HEAD)"
  trust_dir "$ROOT" 2>>"$LOGS/loop.err"
  log="$LOGS/$(date -u +%Y%m%d-%H%M%S)_${head}.jsonl"
  prompt="$(header)$(cat "$prompt_file")"

  args=(-p "$prompt" --dangerously-skip-permissions --permission-prompts none
        --output-format stream-json --verbose)
  [ -n "${MODEL:-}" ] && args+=(--model "$MODEL")
  budget="${allowance:-${MAX_BUDGET_USD:-}}"
  [ -n "$budget" ] && args+=(--max-budget-usd "$budget")

  state running "$kind session from $head"
  start=$(date +%s)
  [ -z "$allowance" ] || echo "$start $allowance $kind" > "$LOGS/session.open"
  timeout --signal=INT --kill-after=120 "$SESSION_TIMEOUT" \
    claude "${args[@]}" >"$log" 2>"${log%.jsonl}.stderr" </dev/null &
  cpid=$!
  wait "$cpid"; rc=$?
  if [ "$stopping" = 1 ]; then wait "$cpid" 2>/dev/null; rc=$?; fi
  cpid=""
  end=$(date +%s)

  cost="$(result_field "$log" '.total_cost_usd // 0')"
  [ -z "$allowance" ] || cost="$(swarm_cost "$log" "$(result_field "$log" '.total_cost_usd // empty')" "$allowance")"
  turns="$(result_field "$log" '.num_turns // 0')"
  is_error="$(result_field "$log" '.is_error // false')"
  read -r ctx_start ctx_peak <<< "$(context_stats "$log")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$start" "$end" "$rc" "${cost:-0}" "${turns:-0}" \
    "${is_error:-unknown}" "$kind" "$(basename "$log")" "$LAB_AUTH" "${ctx_start:-0}" "${ctx_peak:-0}" >> "$LOGS/sessions.tsv"
  rm -f "$LOGS/session.open"
  [ -s "${log%.jsonl}.stderr" ] || rm -f "${log%.jsonl}.stderr"
  prune_logs

  [ "$stopping" = 1 ] && break

  # Fast failures usually mean auth problems or usage limits: back off instead of hammering.
  # 124 = hit the session time limit, which is normal.
  if { [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; } || [ "$is_error" = true ]; then
    if [ $((end - start)) -lt 300 ]; then
      state backoff "session failed fast (exit $rc), retrying in ${backoff}s"
      nap "$backoff"
      backoff=$(( backoff * 2 > 1800 ? 1800 : backoff * 2 ))
      continue
    fi
  fi
  backoff=60
  nap 5
done

state stopped "container stopped"
exit 0
