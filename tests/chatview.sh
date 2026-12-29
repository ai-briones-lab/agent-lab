#!/usr/bin/env bash
# Tests the chats on the dashboard (labchat.py): who may read them, what is hidden in them, and
# how messages, tool calls, code changes and subagents are shown. On transcripts written here in
# the way Claude Code writes them: no Docker, no agents.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; PORT="${PORT:-8796}"
export CLAUDE_CONFIG_DIR="$T/server-claude"   # stands for this machine's own ~/.claude
trap 'kill "${SERVER:-}" "${WIDE:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

python3 "$SRC/tests/fixtures.py" "$T/lab"
cp "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$T/lab/"; : > "$T/lab/lab.conf"
export LAB_ROOT="$T/lab" LAB_DOCKER="$T/lab/docker" LAB_PROC="$T/lab/proc"
printf 'GITHUB_TOKEN=plainword-from-the-lab\n' > "$T/lab/secrets/github.env"
python3 "$T/lab/labstat.py" serve --port "$PORT" 2> "$T/server.log" &
SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "localhost:$PORT/app.js" && break; sleep 0.1; done
U="localhost:$PORT"; CHAT=/chat/recipe-box/00000001-0000-4000-8000-000000000000
code_of() { curl -s -o "$T/out" -w '%{http_code}' "$@"; }

# --- who may read: whoever reaches the dashboard, where no container and no foreign web page can
get() { curl -sf "$U$1"; }
get "$CHAT" > "$T/chat" || fail "the chat does not open"
get / | grep >/dev/null "href='$CHAT'" || fail "the overview does not lead to the chat"
for path in / /p/recipe-box /api/status; do
  get "$path" > "$T/out"
  ! grep -q 'keep the units\|parse_card\|knob' "$T/out" || fail "$path shows what was said in a chat"
done
for host in evil.example localhost.evil.example ""; do
  for path in /chats/recipe-box "$CHAT" "$CHAT/changes" "$CHAT/tool/toolu_01" "$CHAT/agent/a1b2c3"; do
    [ "$(code_of -H "Host: $host" "$U$path")" = 403 ] || fail "$path is served under the name '$host'"
    ! grep -q 'handwritten\|parse_card\|Import recipes' "$T/out" || fail "$path: the refusal tells something of the chat"
  done
done
for host in 127.0.0.1:8787 lab.tail1.ts.net; do [ "$(code_of -H "Host: $host" "$U$CHAT")" = 200 ] || fail "the chat is refused under $host"; done
python3 "$T/lab/labstat.py" serve --bind 0.0.0.0 --port "$((PORT + 1000))" 2> /dev/null &
WIDE=$!
for _ in $(seq 50); do curl -sf -o /dev/null "localhost:$((PORT + 1000))/app.js" && break; sleep 0.1; done
[ "$(code_of "localhost:$((PORT + 1000))$CHAT")" = 403 ] && grep -q 'project containers could read' "$T/out" || fail "a dashboard that containers can reach serves the chats"
kill "$WIDE"
ok "chats open without a sign-in, but not where a container or a foreign web page could ask for them"

# --- what a chat shows
python3 - "$T/chat" "$CHAT" <<'PY' || fail "the chat page"
import re, sys
page, url = open(sys.argv[1]).read(), sys.argv[2]
def want(x, why): assert x in page, f"{why}: {x}"
want("Import recipes from photos</h2>", "title")
want("Read recipes from photos of handwritten cards &amp; keep the units</div>", "the human's message without its envelope")
assert "&lt;wake" not in page
want("<b>typed</b>", "Markdown"); want("<code>importer.py</code>", "code in a line")
want("<b>Bash</b> <span class=td>Find the parsers</span>", "a tool call by its description")
want("rg -n &#x27;def parse&#x27; src", "the command"); want("src/units.py:4:def parse_unit(word):", "its output")
want("<span class=path>repo/src/importer.py</span>", "the file an Edit changed")
want("<span class=del>-def parse_card(text):</span>", "a removed line"); want("<span class=add>+def parse_card(source):</span>", "an added line")
want("<b class=plus>+4</b> <b class=minus>−2</b>", "how much changed")
want("<span class=path>repo/src/units.py</span>", "the file a command changed"); want("<span class=add>+    &quot;pinch&quot;: 0.3,</span>", "what a command changed")
assert re.search(r"ev-err'><details class=tool id='t-toolu_04'>.*?failed</span>", page), "a failed call is not marked"
want(f"href='{url}/agent/a1b2c3'", "the subagent"); want(f"href='{url}/changes'", "the changes")
want("href='https://claude.ai/code/session_01Fixture1'", "the way back to the Claude app")
at = [page.index(x) for x in ("keep the units", "Find the parsers", "importer.py</span>", "Run the tests", "One test fails", "/agent/a1b2c3'>Read")]
assert at == sorted(at), at
assert "very-secret" not in page and "OCR_API_KEY=••••••" in page, "a key in a tool's output is shown"
PY
get "$CHAT/agent/a1b2c3" > "$T/out" || fail "the subagent's chat does not open"
for want in 'The task it was given' 'list what it misreads' '+38 of 40 read right' 'whole file written' 'Two cards are misread' "href='$CHAT'"; do
  grep -qF -- "$want" "$T/out" || fail "the subagent's chat lacks: $want"
done
get "$CHAT/changes" > "$T/out" || fail "the changes do not open"
grep -q '2 files changed.*+7</b> <b class=minus>−2' "$T/out" || fail "the changes are not summed up"
[ "$(grep -o '<h3>[^<]*' "$T/out" | tr '\n' ' ')" = '<h3>repo/src/importer.py <h3>repo/src/units.py ' ] || fail "the changes are not listed by file"
get /chats/recipe-box | grep >/dev/null "href='$CHAT'>.*Import recipes from photos" || fail "the project's list of chats lacks it"
ok "a chat shows messages, tool calls with results, changes by Edit and by commands as diffs, and its subagents"

# --- a chat that is open and in which nothing was said: Claude Code has written no file yet
N=/chat/recipe-box/00000002-0000-4000-8000-000000000000; F="$T/lab/projects/recipe-box/chat-home/.claude/projects/-work/${N##*/}.jsonl"
[ ! -e "$F" ] || fail "the fixture's chat has a transcript"
for how in "no" "an empty"; do
  [ "$(code_of "$U$N")" = 200 ] && grep -q 'Nothing has been said in this chat yet' "$T/out" && ! grep -q 'No such chat' "$T/out" || fail "an open chat with $how transcript is not shown"
  : > "$F"
done
for path in "$N/changes" "$N/tool/toolu_01" "$N/agent/a1b2c3" "${N%2-*}7-0000-4000-8000-000000000000" /chat/recipe-box/00000077-0000-4000-8000-000000000000; do
  [ "$(code_of "$U$path")" = 404 ] || fail "$path is there"
done
[ "$(code_of -H 'Host: evil.example' "$U$N")" = 403 ] || fail "an open chat without messages is served to a foreign page"
printf '%s\n' '{"type":"user","origin":{"kind":"human"},"message":{"role":"user","content":"the first words"}}' > "$F"
get "$N" > "$T/out"; grep -q 'the first words' "$T/out" && ! grep -q 'Nothing has been said' "$T/out" || fail "the first message does not appear"
rm "$F"
ok "an open chat without messages says so, and shows the first one"

# --- long chats, long outputs, a chat that goes on
cat > "$T/more.py" <<'PY'
import sys, time
sys.path.insert(0, sys.argv[1])
from fixtures import Talk
from pathlib import Path
lab, what = Path(sys.argv[2]), sys.argv[3]
home, sid = lab / "projects" / "garden-bot" / "chat-home" / ".claude", "00000004-0000-4000-8000-000000000000"
t = Talk(home, sid, int(time.time()) - 4000)
if what == "long":
    for i in range(350):
        t.say(f"entry number {i}.")
    t.call("toolu_big", "Bash", command="make")
    t.result("toolu_big", "first line\n" + "middle\n" * 3000 + "PASSWORD=hunter22222\nlast line")
elif what == "on":
    t.say("a new entry")
    with t.file.open("a") as f:
        f.write('{"type":"assistant","message":{"content":[{"type":"text","text":"half a r')
elif what == "rest":
    with t.file.open("a") as f:
        f.write('ow"}]}}\n')
PY
more() { python3 "$T/more.py" "$SRC/tests" "$T/lab" "$1"; }
G=/chat/garden-bot/00000004-0000-4000-8000-000000000000
more long; get "$G" > "$T/out"
grep -q 'entry number 349\.' "$T/out" && ! grep -q 'entry number 199\.' "$T/out" || fail "a long chat does not start at its end"
grep -q "href='$G?from=100'>↑ earlier (200 entries)" "$T/out" || fail "no way to the earlier entries"
get "$G?from=100" > "$T/old"; grep -q 'entry number 100\.' "$T/old" && grep -q 'entry number 199\.' "$T/old" && ! grep -q 'entry number 200\.' "$T/old" || fail "the earlier entries are not those before"
grep -q 'first line' "$T/out" && grep -q 'last line' "$T/out" && grep -q "characters left out · <a class=lk href='$G/tool/toolu_big'" "$T/out" || fail "a long output is not cut to its two ends"
get "$G/tool/toolu_big" > "$T/whole"; [ "$(grep -c '^middle' "$T/whole")" -gt 2990 ] || fail "the whole output is not on its own page"
! grep -q hunter "$T/out" "$T/whole" || fail "a password at the end of a long output is shown"
# The same page again costs nothing; it changes when the chat goes on, and a row being written waits.
mark="$(curl -s -D - -o /dev/null "$U$G" | tr -d '\r' | sed -n 's/^X-Main: //p')"
[ "$(code_of -H "X-Seen: $mark" "$U$G")" = 204 ] || fail "an unchanged page is sent again"
more on
[ "$(code_of -H "X-Seen: $mark" "$U$G")" = 200 ] && grep -q 'a new entry' "$T/out" && ! grep -q 'half a r' "$T/out" || fail "a chat that goes on is not followed"
more rest; get "$G" | grep >/dev/null 'half a row' || fail "a row that was half written is lost"
curl -s -H 'Accept-Encoding: gzip' "$U$G" | gzip -dc | grep >/dev/null 'half a row' || fail "the compressed page"
ok "long chats open at their end with a way back, long outputs are cut, and a chat that goes on is followed"

# --- this machine's own sessions, and hiding secrets
python3 - "$SRC/tests" "$CLAUDE_CONFIG_DIR" "$T/secrets.txt" "$T/lab" <<'PY'
import sys, time
sys.path.insert(0, sys.argv[1])
from fixtures import Talk, process, session
key = "-----BEGIN OPENSSH " + "PRIVATE KEY-----\n" + "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ\n" * 3 + "-----END OPENSSH " + "PRIVATE KEY-----"
hide = {"sk-" + "ant-oat01-abcdefghijklmnop": "{}", "ghp_" + "a1B2c3D4e5F6g7H8i9J0k1": "remote {} set", "plainword-from-the-lab": "it was {}, he said",
        "s3cretpw": "postgres://app:{}@db/x", "Tr0ub4dor": 'password: "{}"', "correcthorse": "DB_PASSWORD={}", "abc123def456ghi": "Authorization: Bearer {}",
        "zz99zz99zz": '{{"client_secret": "{}"}}', "Pa55word!": "sqlcmd -S db -U sa -P {} -Q x", key: "{}", "b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ": key.replace("{", "")}
keep = ["max_tokens: 4096", "TOKEN = rnd.token_urlsafe(32)", "password=$DB_PASSWORD", "secrets/worker.env", "the token is read by the lab", "https://example.org/a:b@c"]
open(sys.argv[3], "w").write("\n".join(x for x in hide if "\n" not in x))
t = Talk(sys.argv[2], "00000009-0000-4000-8000-000000000000", int(time.time()) - 50, folder="-srv-lab")
process(sys.argv[4], 77, 555)
session(sys.argv[2], 77, 555, "00000009-0000-4000-8000-000000000000", "busy", 5)
session(sys.argv[2], 41, 1001, "00000008-0000-4000-8000-000000000000", "busy", 5)   # that process is one of a container
t.you("Control room question")
t.say("\n".join(keep))
for n, (x, how) in enumerate(hide.items()):
    t.say(how.format(x) if "{" in how else how)
    t.call(f"c{n}", "Bash", command=how.format(x) if "{" in how else how)
    t.result(f"c{n}", how.format(x) if "{" in how else how)
t.call("e", "Write", file_path="/x/key", content=key)
t.result("e", "ok", told={"type": "create", "filePath": "/x/key", "content": key, "structuredPatch": []})
PY
S=/chat/_server/00000009-0000-4000-8000-000000000000
get /chats/_server | grep >/dev/null 'Control room question' || fail "the server's own chats are not listed"
sleep 2.1   # the list of processes is read every two seconds
get / > "$T/out"
[ "$(grep -o "<b>[^<]*</b><span class='pill p-live'><i>●</i>working" "$T/out" | grep -c 'Control room question')" = 1 ] && grep -q '>lab server</a>' "$T/out" \
  && ! grep -q '00000008-' "$T/out" || fail "the server's own open chat is not on the overview"
for path in "$S" "$S/changes" "$S/tool/c1" "$S/tool/e"; do
  get "$path" > "$T/out"; ! grep -nFf "$T/secrets.txt" "$T/out" || fail "$path shows a secret"
done
get "$S" > "$T/out"
for x in 'max_tokens: 4096' 'TOKEN = rnd.token_urlsafe(32)' 'password=$DB_PASSWORD' 'secrets/worker.env' 'https://example.org/a:b@c'; do
  grep -qF "$x" "$T/out" || fail "hidden without a reason: $x"
done
ok "what looks like a key, a token or a password is hidden everywhere, and so are the lab's own; code stays readable"

# --- the agent writes these files: nothing in them, and no link, is trusted
H="$T/lab/projects/house-docs/chat-home/.claude/projects"; mkdir -p "$H/-work" "$T/outside"
id() { echo "0000000$1-0000-4000-8000-00000000000a"; }
echo '{"type":"user","message":{"content":"from outside the home"}}' | tee "$T/outside/$(id 1).jsonl" > "$T/outside/$(id 2).jsonl"
ln -s "$T/outside/$(id 1).jsonl" "$H/-work/$(id 1).jsonl"; ln -s "$T/outside" "$H/-linked"; mkfifo "$H/-work/$(id 3).jsonl"
for n in 1 2 3; do [ "$(code_of -m 5 "$U/chat/house-docs/$(id $n)")" = 404 ] || fail "a link or a pipe in the agent's home is followed ($n)"; done
python3 - "$H/-work/$(id 4).jsonl" <<'PY'
import json, sys
evil = "<script>alert(1)</script><img src=x onerror=alert(2)>\"'&"
rows = [[], 7, {"type": "user"}, {"type": "user", "message": 3}, {"type": "assistant", "message": {"content": [None, {"type": "tool_use"}, {"type": "text", "text": 5}]}},
        {"type": "custom-title", "customTitle": evil}, {"type": "bridge-session", "bridgeSessionId": "session_x'onclick=alert(3)"},
        {"type": "user", "uuid": evil, "timestamp": "soon", "message": {"content": evil}}, {"type": "assistant", "uuid": evil, "message": {"content": [
            {"type": "thinking", "thinking": evil}, {"type": "text", "text": "[x](https://a.example/'onclick=alert(4)) `" + evil + "` \ud800"},
            {"type": "tool_use", "id": evil, "name": evil, "input": {evil: evil, "file_path": evil, "command": [evil]}},
            {"type": "tool_use", "id": "w", "name": "Edit", "input": {"file_path": evil, "old_string": evil, "new_string": evil + "\n" + evil}}]}},
        {"type": "user", "toolUseResult": {"bashEditDiff": {"files": [{"filePath": evil, "hunks": [{"lines": ["+" + evil]}, 3]}, 4], "moreFiles": evil}},
         "message": {"content": [{"type": "tool_result", "tool_use_id": evil, "content": [{"type": "text", "text": evil}, {"type": evil}]}]}},
        {"type": "user", "toolUseResult": {"structuredPatch": 5, "filePath": evil, "agentId": "../../x"}, "message": {"content": [{"type": "tool_result", "tool_use_id": "w", "content": evil}]}},
        {"type": "assistant", "message": {"content": [{"type": "text", "text": "still here"}]}}]
open(sys.argv[1], "w").write("not json\n" + "[" * 100000 + "\n" + "".join(json.dumps(r) + "\n" for r in rows))
PY
for path in "/chat/house-docs/$(id 4)" "/chat/house-docs/$(id 4)/changes" "/chat/house-docs/$(id 4)/tool/w" /chats/house-docs; do
  get "$path" > "$T/out" || fail "$path fails on odd rows"
  python3 - "$T/out" <<'PY' || fail "$path: text of a chat reached the page as HTML"
import sys
from html.parser import HTMLParser
class P(HTMLParser):
    def handle_starttag(self, tag, attrs):
        assert tag != "img" and (tag != "script" or attrs == [("src", "/app.js")]), (tag, attrs)
        assert not any(k.startswith("on") for k, _ in attrs), (tag, attrs)
P().feed(open(sys.argv[1]).read())
PY
done
get "/chat/house-docs/$(id 4)" | grep >/dev/null 'still here' || fail "odd rows hide those after them"
[ "$(code_of --path-as-is "$U$CHAT/agent/..")" = 404 ] && [ "$(code_of --path-as-is "$U/chat/recipe-box/../../x")" = 404 ] || fail "an odd address is not refused"
ok "links, pipes, malformed rows and HTML in a transcript do no harm"

echo "PASS $passed"
