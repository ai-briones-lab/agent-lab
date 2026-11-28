#!/usr/bin/env bash
# Agent Lab worker loop. Runs inside each agent container.
# One iteration = a fresh clone of the shared repo + one headless Claude Code session.
#
# Mounts (set up by ./lab start):
#   /upstream  shared bare git repo (only objects/ and refs/ are writable)
#   /logs      this agent's log folder on the host (read-write)
#   /control   project control folder on the host (read-only; PAUSE file lives here)
#   /files     documents the human gave the project outside git (read-only)
set -uo pipefail

AGENT_ID="${AGENT_ID:?AGENT_ID is required}"
AGENT_COUNT="${AGENT_COUNT:-1}"
ROLE="${ROLE:-builder}"
PROJECT="${PROJECT:-project}"
SESSION_TIMEOUT="${SESSION_TIMEOUT:-3h}"
KEEP_LOGS="${KEEP_LOGS:-200}"
UPSTREAM=/upstream
LOGS=/logs
CONTROL=/control
WORK=/work/repo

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
git config --global user.name "agent-$AGENT_ID"
git config --global user.email "agent-$AGENT_ID@lab.local"
git config --global --add safe.directory '*'
git config --global pull.rebase true
git config --global init.defaultBranch main

state() { # state <state> [detail]  -> /logs/state.json, read by the dashboard
  local detail="${2:-}"
  detail="${detail//\\/}"; detail="${detail//\"/}"
  printf '{"state":"%s","detail":"%s","since":%s,"agent":%s,"role":"%s"}\n' \
    "$1" "$detail" "$(date +%s)" "$AGENT_ID" "$ROLE" > "$LOGS/state.json.tmp" \
    && mv -f "$LOGS/state.json.tmp" "$LOGS/state.json"
}

# One line for the session header when the human gave the project documents outside git.
files_line() {
  local n; n="$(find "${FILES:-/files}" -type f 2>/dev/null | wc -l)"
  [ "$n" -gt 0 ] || return 0
  echo "- The human gave this project $n document(s) that are not in git: ${FILES:-/files} (read-only). Look there when a task refers to a document or needs reference material; don't copy large files into the repo."
}

header() {
  cat <<EOF
# Session context (written by the lab loop)
- You are agent $AGENT_ID of $AGENT_COUNT working in parallel on project "$PROJECT". Your role: $ROLE.
- Session started $(date -u '+%Y-%m-%d %H:%M UTC'). Hard time limit: $SESSION_TIMEOUT, then you are stopped mid-work. Commit and push early and often.
- No human is watching this session and nobody will answer questions. Make reasonable decisions and record them in the project's notes.
- The environment variable AGENT_ID=$AGENT_ID is set; use it to seed anything random (like test sampling).
$(files_line)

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
    [ -n "${t:-}" ] && [ $((now - t)) -lt 21600 ] && [ "${who:-}" != "agent-${AGENT_ID:-}" ] || return 1
  done <<< "$open"
}

prune_logs() {
  local old
  old="$(ls -1t "$LOGS"/*.jsonl 2>/dev/null | tail -n +"$((KEEP_LOGS + 1))")" || true
  [ -n "$old" ] || return 0
  while IFS= read -r f; do rm -f -- "$f" "${f%.jsonl}.stderr"; done <<< "$old"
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
  if [ ! -d "$WORK/.git" ]; then
    rm -rf "$WORK"
    git clone -q -b main "$UPSTREAM" "$WORK" 2>>"$LOGS/loop.err" || { state error "git clone failed, see loop.err"; nap 60; exit 1; }
  fi
  cd "$WORK" || exit 1
  # Nobody can answer the workspace trust dialog or the "Enable Remote Control?" prompt
  # in here: accept both up front.
  trust_repo() {
    local cfg="$HOME/.claude.json"
    [ -s "$cfg" ] || echo '{}' > "$cfg"
    jq --arg d "$WORK" '.hasCompletedOnboarding = true | .remoteDialogSeen = true
      | .projects[$d] = ((.projects[$d] // {}) + {hasTrustDialogAccepted: true, hasCompletedProjectOnboarding: true})' \
      "$cfg" > "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg"
  }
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
  # Other keys, and rules the human added, are kept. Known limit: the edit tools still ask
  # before writing under .claude/, in every mode.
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
  # A chat agent has no session header: its own memory file tells it about the documents.
  files_note() {
    local f="$HOME/.claude/CLAUDE.md"
    [ -d "${FILES:-/files}" ] || return 0
    grep -qs -- "${FILES:-/files}" "$f" && return 0
    mkdir -p "$HOME/.claude"
    printf '%s\n' "Documents the human gives this project without putting them in git are in ${FILES:-/files} (read-only, filled with \"lab files\" on the server). Look there when they mention a document." >> "$f"
  }
  files_note 2>>"$LOGS/loop.err"
  share_login
  # Remote Control redraws its screen into the log all day (over a megabyte an hour): start
  # it over when it gets large. ./lab status only reads its last lines.
  trim_log() {
    local f="$LOGS/remote-control.log"
    [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -lt 4000000 ] || : > "$f"
  }
  ( while :; do sleep 15; share_login; trim_log; done ) 2>>"$LOGS/loop.err" &
  while [ "$stopping" = 0 ]; do
    share_login; use_account
    if ! claude auth status >/dev/null 2>&1; then
      state needs-login "run ./lab chat-login $PROJECT"; nap 20; continue
    fi
    if [ -e "$CONTROL/PAUSE" ]; then state paused; nap 20; continue; fi
    trust_repo
    free_hand 2>>"$LOGS/loop.err"
    state running "Remote Control: open \"$PROJECT\" in the Claude app (${MODEL:-default model})"
    claude remote-control --name "$PROJECT" --remote-control-session-name-prefix "$PROJECT" \
      --spawn same-dir --capacity 4 --permission-mode bypassPermissions \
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
while [ "$stopping" = 0 ]; do
  if [ -e "$CONTROL/PAUSE" ]; then state paused; nap 20; continue; fi

  cd /
  rm -rf "$WORK"
  if ! git clone -q -b main "$UPSTREAM" "$WORK" 2>>"$LOGS/loop.err"; then
    state error "git clone failed, see loop.err"; nap 60; continue
  fi
  cd "$WORK" || continue

  if [ -e DONE.md ]; then
    # Finished. Idle cheaply; resume if someone deletes DONE.md.
    state "done" "DONE.md present"; idle 300; continue
  fi

  if [ -e .lab/bootstrapped ]; then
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

  head="$(git rev-parse --short=8 HEAD)"
  log="$LOGS/$(date -u +%Y%m%d-%H%M%S)_${head}.jsonl"
  prompt="$(header)$(cat "$prompt_file")"

  args=(-p "$prompt" --dangerously-skip-permissions --permission-prompts none
        --output-format stream-json --verbose)
  [ -n "${MODEL:-}" ] && args+=(--model "$MODEL")
  [ -n "${MAX_BUDGET_USD:-}" ] && args+=(--max-budget-usd "$MAX_BUDGET_USD")

  state running "$kind session from $head"
  start=$(date +%s)
  timeout --signal=INT --kill-after=120 "$SESSION_TIMEOUT" \
    claude "${args[@]}" >"$log" 2>"${log%.jsonl}.stderr" </dev/null &
  cpid=$!
  wait "$cpid"; rc=$?
  if [ "$stopping" = 1 ]; then wait "$cpid" 2>/dev/null; rc=$?; fi
  cpid=""
  end=$(date +%s)

  cost="$(result_field "$log" '.total_cost_usd // 0')"
  turns="$(result_field "$log" '.num_turns // 0')"
  is_error="$(result_field "$log" '.is_error // false')"
  read -r ctx_start ctx_peak <<< "$(context_stats "$log")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$start" "$end" "$rc" "${cost:-0}" "${turns:-0}" \
    "${is_error:-unknown}" "$kind" "$(basename "$log")" "$LAB_AUTH" "${ctx_start:-0}" "${ctx_peak:-0}" >> "$LOGS/sessions.tsv"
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
