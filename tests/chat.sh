#!/usr/bin/env bash
# Tests "./lab chat" with a stub docker that records how the container is created.
# Run: tests/chat.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
# Nor the setting an agent's container carries for its own commits: the lab under test has none.
unset LAB_GIT_COAUTHOR

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"

# The stub knows no container until "run" was called, then reports it as running.
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  cp) # "docker cp <container>:/work/. <folder>": what a container from before permanent folders holds
    [ -n "${STUB_OLD_WORK:-}" ] || exit 1
    cp -a "$STUB_OLD_WORK/." "$3" ;;
  exec)
    # "lab chat --new": the session script would write its link; the stub does it in its place
    if [[ "$*" == *" lab-new "* ]] && [ -n "${STUB_URL:-}" ]; then
      all="$*"; mkdir -p "$STUB_LOGS/sessions"; echo "$STUB_URL" > "$STUB_LOGS/sessions/${all##* lab-new }.url"
    fi ;;
  inspect) [ "$2" = -f ] && { [ -e "$CALLS.created" ] || exit 1; case "$3" in *Mounts*) printf '%s\n' ${STUB_MOUNTS:-/login /work} ;; *) echo "${STUB_STATE:-running}" ;; esac; } ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
P="$T/lab/projects/demo"
. "$SRC/tests/origins.inc"

out="$(lab chat demo 2>&1)" || fail "lab chat failed without a worker token: $out"
grep -q '^AGENTS=0' "$P/project.env" || fail "a chat-only project must have no worker agents"
grep -q '^CHAT_MODEL=claude-fable-5-2' "$P/project.env" || fail "default chat model not recorded"
ok "creates a chat-only project without needing a worker token"

run="$(grep '^run ' "$CALLS")"
[ "$(printf '%s\n' "$run" | wc -l)" = 1 ] || fail "expected exactly one container, got: $run"
[[ "$run" == *"--hostname demo "* ]] || fail "the container is not named after the project, so its environment can't be found in the Claude app: $run"
[[ "$run" == *"--name lab-demo-chat"* && "$run" == *"-e MODE=chat"* && "$run" == *"-e MODEL=claude-fable-5-2"* ]] \
  || fail "chat container not started as expected: $run"
[[ "$run" == *"$P/chat-home:/home/chat"* ]] || fail "the login directory is not mounted"
[[ "$run" == *"-v $P/work:/work "* ]] && [ -d "$P/work" ] || fail "the agent's folder is not the project's permanent one: $run"
[ "$(stat -c %a "$P/chat-home")" = 700 ] || fail "the login directory must be private"
[[ "$run" == *"-e LAB_TOOLS= "* ]] || fail "the container is not told that the project has no tools of its own: $run"
[[ "$run" == *"-e LAB_GIT_COAUTHOR= "* ]] || fail "the container is not given the lab's co-author setting: $run"
ok "starts one chat container with a private, persistent home"

[[ "$run" != *"--env-file"* && "$run" != *"worker.env"* && "$run" != *"secrets:"* && "$run" != *"secrets/:"* ]] \
  || fail "worker secrets reached the chat container: $run"
ok "keeps the worker secrets out of the chat container"

[[ "$out" == *"chat-login demo"* ]] || fail "no hint to sign in: $out"
ok "tells the human to sign in the first time"

L="$T/lab/secrets/chat-login"
[[ "$run" == *"$L:/login"* ]] || fail "the shared login directory is not mounted"
[ "$(stat -c %a "$L")" = 700 ] || fail "the shared login directory must be private"
echo '{"fake":"login"}' > "$L/.credentials.json"
rm -f "$CALLS" "$CALLS.created"
out2="$(lab chat other 2>&1)" || fail "lab chat failed for a second project: $out2"
[[ "$out2" != *"chat-login"* && "$out2" == *'open the "other" session'* ]] || fail "a second project asked for a sign-in again: $out2"
[[ "$(grep '^run ' "$CALLS")" == *"$L:/login"* ]] || fail "the second project does not get the shared login"
ok "a second project reuses the shared login without a new sign-in"

# The link logic of worker/loop.sh, run on its own against a fake home.
H="$T/home"; mkdir -p "$H/.claude" "$T/login"
share="$(sed -n -e '/^  share_login() {$/,/^  }$/p' -e '/^  use_account() {$/,/^  }$/p' "$SRC/worker/loop.sh" | sed "s|/login|$T/login|g")"
[[ "$share" == *"share_login()"* && "$share" == *"use_account()"* ]] || fail "share_login or use_account not found in worker/loop.sh"
eval "$share"
echo first > "$H/.claude/.credentials.json"
echo '{"oauthAccount":{"organizationUuid":"org-1"},"other":1}' > "$H/.claude.json"
HOME="$H" share_login
[ -L "$H/.claude/.credentials.json" ] && [ "$(cat "$T/login/.credentials.json")" = first ] || fail "a project's login was not moved to the shared one"
[ "$(stat -c %a "$T/login/.credentials.json")" = 600 ] || fail "the shared login file must be private"
[ "$(jq -r .organizationUuid "$T/login/account.json")" = org-1 ] || fail "the account details were not shared"
[ "$(stat -c %a "$T/login/account.json")" = 600 ] || fail "the shared account file must be private"
H3="$T/home3"; mkdir -p "$H3"; echo '{"keep":true}' > "$H3/.claude.json"
HOME="$H3" share_login; HOME="$H3" use_account
[ "$(jq -c '[.keep, .oauthAccount.organizationUuid]' "$H3/.claude.json")" = '[true,"org-1"]' ] || fail "a fresh home did not get the account details"
rm "$H/.claude/.credentials.json"; echo second > "$H/.claude/.credentials.json"
touch -d '+2 seconds' "$H/.claude/.credentials.json"
HOME="$H" share_login
[ -L "$H/.claude/.credentials.json" ] && [ "$(cat "$H/.claude/.credentials.json")" = second ] || fail "a newer login did not replace the shared one"
rm "$H/.claude/.credentials.json"; echo stale > "$H/.claude/.credentials.json"
touch -d '-1 hour' "$H/.claude/.credentials.json"
HOME="$H" share_login
[ "$(cat "$H/.claude/.credentials.json")" = second ] || fail "an older login overwrote the shared one"
H2="$T/home2"; HOME="$H2" share_login
[ "$(cat "$H2/.claude/.credentials.json")" = second ] || fail "a fresh home does not see the shared login"
ok "the worker links each home to the shared login, newest sign-in wins"

# The settings that keep permission prompts away, written by worker/loop.sh at each start.
hand="$(sed -n '/^  free_hand() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$hand" == *"free_hand()"* ]] || fail "free_hand not found in worker/loop.sh"
eval "$hand"
grep -q '^    free_hand' "$SRC/worker/loop.sh" || fail "the chat loop never calls free_hand"
H4="$T/home4"; S="$H4/.claude/settings.json"
HOME="$H4" free_hand
[ "$(jq -r .permissions.defaultMode "$S")" = bypassPermissions ] || fail "a fresh chat home does not get the no-prompt mode"
for tool in Bash Read Edit Write NotebookEdit WebFetch WebSearch; do
  jq -e --arg t "$tool" '.permissions.allow | index($t)' "$S" >/dev/null || fail "$tool is not allowed in a fresh chat home"
done
echo '{"model":"opus","permissions":{"defaultMode":"default","allow":["Bash","mcp__x"],"deny":["Read(./secret)"]}}' > "$S"
HOME="$H4" free_hand
[ "$(jq -c '[.model, .permissions.defaultMode, .permissions.deny]' "$S")" = '["opus","bypassPermissions",["Read(./secret)"]]' ] \
  || fail "existing settings were not kept next to the no-prompt mode: $(cat "$S")"
[ "$(jq -c '[.permissions.allow | (index("mcp__x") != null), (map(select(. == "Bash")) | length), length]' "$S")" = '[true,1,8]' ] \
  || fail "the allow list was not merged: $(cat "$S")"
before="$(stat -c %Y%i "$S")"; HOME="$H4" free_hand
[ "$(stat -c %Y%i "$S")" = "$before" ] || fail "an up-to-date settings file was rewritten"
echo 'not json' > "$S"
err="$(HOME="$H4" free_hand 2>&1)"
[ "$(cat "$S")" = 'not json' ] && [[ "$err" == *"not valid JSON"* ]] || fail "a broken settings file was overwritten or passed silently"
ok "every session in a chat container gets a free hand from the user settings, other settings kept"

# What a chat agent is told about its surroundings: a block in its memory file, written by
# worker/loop.sh at each start. These are the questions an agent had to ask before.
notes="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' -e '/^  chat_notes() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$notes" == *"tools_text()"* && "$notes" == *"lab_notes()"* && "$notes" == *"chat_notes()"* ]] || fail "tools_text, lab_notes or chat_notes not found in worker/loop.sh"
eval "$notes"
grep -q '^  chat_notes 2>>' "$SRC/worker/loop.sh" || fail "the chat loop never calls chat_notes"
H5="$T/home5"; M="$H5/.claude/CLAUDE.md"; mkdir -p "$H5/.claude"
printf 'my own rule\n\nDocuments the human gives this project without putting them in git are in /files (read-only, filled with "lab files" on the server). Look there when they mention a document.\nlast line\n' > "$M"
# KEYDIR: the project has no deploy key here, whatever the machine the test runs on has in /keys.
notes_run() { HOME="$H5" PROJECT=demo FILES="$T/nofiles-here" KEYDIR="$T/nokeys-here" LAB_TOOLS="${1-}" chat_notes; }
notes_run "ffmpeg graphviz"
# told: in the block or in one of the skills it names.
told() { grep -rqF -- "$1" "$M" "$H5/.claude/skills" || fail "a chat agent is not told: $1"; }
told 'projects/demo/upstream.git'                    # what origin is
told 'projects/demo/work'                            # the folder lasts, like origin and the home
told 'stays through a restart, `./lab chat-stop`'
told 'gone when it is recreated'                     # /tmp and what is installed do not
told 'It is outside the container and stays'
told 'git push origin HEAD:main'                     # where to commit
told 'Git here is yours: commit, branch, merge and push when you decide'
told 'the repositories on the server take force-pushes and deletions too'
told 'the server refuses force-pushes and deletions in both repositories'   # with a worker team
told 'demo/agent-0 <agent-0@lab.local>'              # the identity is meant
told "Don't use the human's name or e-mail as the author on your own"
told 'ends the message of every `git commit` and merge with `Assisted-by: <model>`, the record of which model did the work.'
told 'git commit --amend --no-edit'; told 'core.hooksPath'
told 'the attribution lines Claude Code asks for'; told '--no-verify'
told './lab publish demo'                            # GitHub only through the control room
told 'no GitHub token and no `gh`'
told 'Nothing brings commits from GitHub into your clone by itself'
told './lab key demo'                                # a deploy key would let it push itself
told 'one working tree, one index and one checked-out branch'
told 'ListAgents'; told 'SendMessage'; told 'worktree add /work/<branch> -b <branch>'
told 'Debian packages added for this project: ffmpeg graphviz.'
told 'no Chromium, no Playwright'
told './lab tools demo add <debian package...>'
grep -q '^my own rule$' "$M" && grep -q '^last line$' "$M" || fail "the agent's own lines were lost: $(cat "$M")"
! grep -q '^Documents the human gives this project' "$M" || fail "the note of earlier versions stayed next to the block"
before="$(stat -c %Y%i "$M")"; notes_run "ffmpeg graphviz"
[ "$(stat -c %Y%i "$M")" = "$before" ] || fail "an up-to-date memory file was rewritten"
LAB_GIT_COAUTHOR="Ana Example <ana@example.invalid>" notes_run "ffmpeg graphviz"
told 'with `Co-authored-by:` naming the human, which is how GitHub counts the commit for them'
notes_run ""
[ "$(grep -c '^<!-- lab:begin' "$M")" = 1 ] && grep -qF 'added for this project: none.' "$M" && ! grep -q 'ffmpeg graphviz' "$M" \
  || fail "the block was not replaced at the next start"
[ "$(tail -n 3 "$M")" = $'my own rule\n\nlast line' ] || fail "the agent's own lines moved or changed: $(tail -n 5 "$M")"
sed -i '/^<!-- lab:end -->$/d' "$M"; echo "written after a broken block" >> "$M"
notes_run ""
grep -q '^written after a broken block$' "$M" && grep -q '^my own rule$' "$M" || fail "a block without its end marker took the agent's lines with it"
ok "a chat agent finds in its memory file what lasts, how to use git, what GitHub is to it, the other sessions and its tools"

rm -f "$CALLS" "$CALLS.created"; touch "$CALLS.created"

: > "$CALLS"
lab chat demo >/dev/null 2>&1 || fail "second lab chat failed"
! grep -q '^run ' "$CALLS" || fail "a second container was created"
ok "running it again does not create a second container"

if lab chat demo --model 'x; rm -rf /' >/dev/null 2>&1; then fail "bad model name accepted"; fi
lab chat demo --model opus >/dev/null 2>&1 || fail "--model refused"
grep -q '^CHAT_MODEL=opus' "$P/project.env" || fail "--model not recorded"
ok "validates and records --model"

# --new: one more session with the agent, in one command.
export STUB_LOGS="$P/logs/chat" STUB_URL="https://claude.ai/code/session_01TestAbc" LAB_NEW_WAIT=3
: > "$CALLS"
out="$(lab chat demo --new --title "side talk" --prompt "-- look at the README; say \"hi\"" 2>&1)" || fail "lab chat --new failed: $out"
ex="$(grep '^exec -d ' "$CALLS")"
[ "$(printf '%s\n' "$ex" | wc -l)" = 1 ] || fail "expected one session to be started: $(cat "$CALLS")"
[[ "$ex" == *"-e LAB_TITLE=demo: side talk "* && "$ex" == *'-e LAB_PROMPT=-- look at the README; say "hi" '* && "$ex" == *"lab-demo-chat bash -c"* ]] \
  || fail "title or prompt did not reach the chat container as they were given: $ex"
[[ "$out" == *'opened "demo: side talk"'* && "$out" == *"$STUB_URL"* ]] || fail "--new does not give the session's title and link: $out"
! grep -q '^run ' "$CALLS" || fail "--new created a second container"
grep -q '^CHAT_MODEL=opus' "$P/project.env" || fail "--new changed the agent's model"
new_script="$(sed -n "/^NEW_SCRIPT='\$/,/^'\$/p" "$SRC/lab")"
[[ "$new_script" == *"claude --remote-control"* && "$new_script" != *"bypassPermissions"* && "$new_script" == *'-- \"\$LAB_PROMPT\"'* ]] \
  || fail "the session script changed: it must not ask for the mode that stops at a confirmation, and must pass the prompt after --"
ok "--new opens one more session with a title and an opening prompt, and prints its link"

out="$(lab chat demo --new 2>&1)" || fail "--new without a title failed: $out"
[[ "$out" == *'opened "demo: side session '* ]] || fail "--new without a title gives the session no name: $out"
out="$(STUB_URL='https://evil.example/x; rm -rf /' lab chat demo --new --title demo-b 2>&1)" || fail "--new failed on a strange link: $out"
[[ "$out" != *"evil.example"* && "$out" == *"gave no link"* && "$out" == *'"demo-b"'* ]] || fail "something that is not a session link was passed on: $out"
out="$(STUB_URL= lab chat demo --new 2>&1)" || fail "--new failed without a link: $out"
[[ "$out" == *"gave no link within 3s"* && "$out" == *"Claude app"* ]] || fail "--new without a link does not say where to look: $out"
mv "$L/.credentials.json" "$L/cred.away"
if out="$(lab chat demo --new 2>&1)"; then fail "--new passed without a login: $out"; fi
[[ "$out" == *"chat-login demo"* ]] || fail "--new without a login does not say what to do: $out"
mv "$L/cred.away" "$L/.credentials.json"
ok "--new names the session itself, passes on nothing but a session link, and needs the login"

# chat-stop: the agent's folder is the project's work/, so stopping loses nothing and asks nothing.
echo draft > "$P/work/draft.md"; : > "$CALLS"
out="$(lab chat-stop demo 2>&1)" || fail "lab chat-stop failed: $out"
grep -q '^stop .*lab-demo-chat' "$CALLS" && grep -q '^rm .*lab-demo-chat' "$CALLS" || fail "the chat container was not stopped and removed: $(cat "$CALLS")"
! grep -q '^exec \|^cp ' "$CALLS" || fail "chat-stop looked into a container whose folder is on the server: $(cat "$CALLS")"
[[ "$out" == *"sessions are closed"* && "$out" == *"projects/demo/work"* && "$out" == *"./lab chat demo"* ]] || fail "chat-stop does not say what happened, what is kept and how to come back: $out"
[ "$(cat "$P/work/draft.md")" = draft ] && [ -d "$P/chat-home" ] && [ -d "$P/work/repo/.git" ] || fail "chat-stop removed more than the container"
rm -f "$CALLS.created"; : > "$CALLS"
out="$(lab chat-stop demo 2>&1)" || fail "chat-stop failed without a container: $out"
[[ "$out" == *"demo has no chat container: nothing to stop"* && "$out" == *"./lab chat demo creates one"* ]] && ! grep -q '^rm \|^stop ' "$CALLS" \
  || fail "chat-stop without a container must say that there is none: $out"
if lab chat-stop nosuch >/dev/null 2>&1; then fail "chat-stop accepted an unknown project"; fi
if lab chat-stop demo --forse >/dev/null 2>&1; then fail "an unknown option was accepted"; fi
lab chat demo >/dev/null 2>&1 || fail "lab chat after chat-stop failed"
grep -q '^run .*--name lab-demo-chat.*-v '"$P"'/work:/work ' "$CALLS" || fail "lab chat after chat-stop did not create a new container on the same folder"
[ "$(cat "$P/work/draft.md")" = draft ] || fail "a new container did not find the folder as it was left"
ok "chat-stop removes the container only: the agent's folder stays, and lab chat comes back to it"

# A container from before permanent folders holds /work itself: its content is copied out
# before the container goes, and nothing is removed when that cannot be done.
OLD="$T/old-work"; mkdir -p "$OLD/repo/.git" "$OLD/.planning"; echo half > "$OLD/repo/feature.py"; echo plan > "$OLD/.planning/STATE.md"; ln -s ../.claude/skills "$OLD/link"
rm -rf "$P/work"; mkdir "$P/work"; : > "$CALLS"
out="$(STUB_MOUNTS=/login STUB_OLD_WORK="$OLD" lab chat-stop demo 2>&1)" || fail "chat-stop of an older container failed: $out"
[ "$(cat "$P/work/repo/feature.py")" = half ] && [ "$(cat "$P/work/.planning/STATE.md")" = plan ] && [ -L "$P/work/link" ] && [ -d "$P/work/repo/.git" ] \
  || fail "the work in an older container was not copied to the project's folder"
[[ "$out" == *"now projects/demo/work"* ]] && grep -q '^rm .*lab-demo-chat' "$CALLS" || fail "chat-stop of an older container: $out"
[ "$(grep -n '^cp \|^rm ' "$CALLS" | head -n 1 | cut -d: -f2 | cut -d' ' -f1)" = cp ] || fail "the container was removed before its work was copied"
lab chat demo >/dev/null 2>&1; : > "$CALLS"
if out="$(STUB_MOUNTS=/login lab chat-stop demo 2>&1)"; then fail "an older container was removed although its work could not be copied: $out"; fi
[[ "$out" == *"does not choose"* && "$out" == *"left as it is"* && "$out" == *"--force"* ]] && ! grep -q '^rm ' "$CALLS" && grep -q '^start ' "$CALLS" \
  || fail "two folders with work: chat-stop must keep both, say so, and start the agent again: $out"
rm -rf "$P/work"; mkdir "$P/work"; : > "$CALLS"
if out="$(STUB_MOUNTS=/login lab chat-stop demo 2>&1)"; then fail "an older container was removed although docker cp failed: $out"; fi
[[ "$out" == *"docker cp failed"* ]] && ! grep -q '^rm ' "$CALLS" && [ ! -e "$P/work.incoming" ] || fail "a failed copy: $out"
STUB_MOUNTS=/login lab chat-stop demo --force >/dev/null 2>&1 || fail "chat-stop --force refused"
grep -q '^rm .*lab-demo-chat' "$CALLS" || fail "chat-stop --force did not remove the container"
rm -f "$CALLS.created"; lab chat demo >/dev/null 2>&1 || fail "lab chat after chat-stop --force failed"
ok "the work in a container from before permanent folders moves to the project's folder, or the container stays"

# The block is read by every session of every project, so it holds what is true in every one
# and stays short; what is needed now and then is a skill the block names, written beside it.
H7="$T/home7"; M7="$H7/.claude/CLAUDE.md"; mkdir -p "$T/ws7/repo"   # a project with a workspace, in a home of its own
run7() { HOME="$H7" PROJECT=demo ROOT=/work WORK="$T/ws7/repo" UPSTREAM="$T/none" OUTER="$T/none" FILES="$T/nofiles-here" KEYDIR="$T/nokeys-here" SERVICES="$T/nosvc" LAB_TOOLS="${1-}" chat_notes; }
core() { grep -qF -- "$1" "$M7" || fail "the block every session reads lacks: $1"; }
run7 "ffmpeg"
[ "$(wc -c < "$M7")" -le 9500 ] || fail "the lab's block is $(wc -c < "$M7") bytes: what is not needed in every session belongs in a skill (lab_topic in worker/loop.sh)"
for must in '--no-verify' 'git commit --amend --no-edit' "Don't use the human's name or e-mail" 'Never ask for a token in the chat' 'git add <paths>' \
            'worktree add' 'ListAgents' 'You cannot run `./lab`' 'permanent folder' 'gone when the container is recreated' 'HEADLINE.md' '`.planning/STATE.md` to what is open' 'There is no browser'; do core "$must"; done
named="$(grep -oE 'skill `lab-[a-z-]+`' "$M7" | grep -oE 'lab-[a-z-]+' | sort -u)"
have="$(cd "$H7/.claude/skills" && ls -d lab-* | sort)"
[ -n "$named" ] && [ "$named" = "$have" ] || fail "the skills the block names and the ones written differ: named '$named', written '$have'"
for n in $have; do
  f="$H7/.claude/skills/$n/SKILL.md"
  [ "$(sed -n 1p "$f")" = "---" ] && [ "$(sed -n 2p "$f")" = "name: $n" ] && [ "$(sed -n 4p "$f")" = "---" ] || fail "the skill $n has no frontmatter with its name"
  d="$(sed -n 's/^description: //p' "$f")"
  [ "${#d}" -ge 80 ] && [[ "$d" != *": "* && "$d" != *"#"* && "$d" == *"Read "* ]] || fail "the description of $n would not parse as one line of YAML, or does not say when to read it: $d"
  grep -q 'project "demo"' "$f" || fail "the skill $n does not say which project its facts are of"
  ! grep -q 'this block' "$f" || fail "the skill $n speaks of itself as the block"
done
grep -q 'ffmpeg' "$H7/.claude/skills/lab-container/SKILL.md" || fail "the container skill does not name the project's tools"
before="$(stat -c %Y%i "$H7/.claude/skills/lab-container/SKILL.md")"; sleep 1; run7 "ffmpeg"
[ "$(stat -c %Y%i "$H7/.claude/skills/lab-container/SKILL.md")" = "$before" ] || fail "an unchanged skill is written again every time"
run7 "ffmpeg graphviz"
grep -q 'ffmpeg graphviz' "$H7/.claude/skills/lab-container/SKILL.md" || fail "a skill does not follow what changed in the project"
[ -z "$(find "$H7/.claude/skills" -name '*.tmp.*')" ] || fail "writing the skills left temporary files"
ok "the block holds what is true in every session and stays short; the rest is in skills it names, written for the project"

# Skills of the lab reach every chat agent through its home, at each start of its container.
sk="$(sed -n '/^  lab_skills() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$sk" == *"lab_skills()"* ]] || fail "lab_skills not found in worker/loop.sh"
eval "$sk"
grep -q '^  lab_skills 2>>' "$SRC/worker/loop.sh" || fail "the chat loop never calls lab_skills"
grep -q '^COPY skills /usr/local/share/lab/skills$' "$SRC/worker/Dockerfile" || fail "the worker image does not carry the skills"
for d in "$SRC"/worker/skills/*/; do
  n="$(basename "$d")"
  grep -qx "name: $n" "$d/SKILL.md" && grep -q '^description: ' "$d/SKILL.md" || fail "worker/skills/$n has no SKILL.md with its name and a description"
done
[ -f "$SRC/worker/skills/tidy/templates/CLAUDE.md" ] || fail "the skill tidy lost its templates"
H6="$T/home6"; mkdir -p "$H6/.claude/skills/mine"; echo own > "$H6/.claude/skills/mine/SKILL.md"
skills_run() { HOME="$H6" LAB_SKILLS="${1:-$SRC/worker/skills}" lab_skills; }
skills_run || fail "lab_skills failed on a home without the skills"
diff -r "$SRC/worker/skills/tidy" "$H6/.claude/skills/tidy" >/dev/null || fail "the skill tidy is not in the agent's home as the kit has it"
echo "an older version" > "$H6/.claude/skills/tidy/SKILL.md"; echo left > "$H6/.claude/skills/tidy/stale.md"
skills_run
diff -r "$SRC/worker/skills/tidy" "$H6/.claude/skills/tidy" >/dev/null || fail "an older skill in the home was not replaced by the kit's"
[ "$(cat "$H6/.claude/skills/mine/SKILL.md")" = own ] || fail "the agent's own skill was touched"
before="$(stat -c %Y "$H6/.claude/skills/tidy/SKILL.md")"; sleep 1; skills_run
[ "$(stat -c %Y "$H6/.claude/skills/tidy/SKILL.md")" = "$before" ] || fail "an unchanged skill is written again at each start"
skills_run "$T/no-skills-here" || fail "an image without skills stops the chat loop"
[ -z "$(ls "$H6/.claude/skills" | grep tmp)" ] || fail "lab_skills left a temporary folder"
ok "the lab's skills are in a chat agent's home at each start: a newer one replaces the older, the agent's own stay"

echo "PASS $passed/16"
