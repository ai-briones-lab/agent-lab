#!/usr/bin/env bash
# Tests "./lab status" and the web dashboard against a fake lab (tests/fixtures.py):
# no Docker and no agents needed. Run: tests/dashboard.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
export CLAUDE_CONFIG_DIR="$T/no-claude"   # this machine's own login, and its end date, are not under test
PORT="${PORT:-8799}"
trap 'kill "${SERVER:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }
# In a pipe, plain grep and not "grep -q": -q stops reading at the first match, and the
# command before it then fails on the closed pipe every now and then.

python3 "$SRC/tests/fixtures.py" "$T/lab" --evil
export LAB_ROOT="$T/lab" LAB_DOCKER="$T/lab/docker" LAB_PROC="$T/lab/proc"
stat() { python3 "$SRC/labstat.py" "$@"; }

# --- status reads the main branch (the shared repo's HEAD is parked elsewhere)
out="$(stat status)"
grep -q '■ pixel-quest \[running\] tasks 23/41' <<<"$out" || fail "status: pixel-quest progress missing"
grep -q '■ invoice-parser \[stuck\]' <<<"$out" || fail "status: invoice-parser should be stuck"
grep -q '■ tiny-db \[done\] tasks 30/30' <<<"$out" || fail "status: tiny-db should be done"
grep -q '■ markdown-lsp \[running\] bootstrapping' <<<"$out" || fail "status: markdown-lsp should be bootstrapping"
grep -q '1 message from you not handled yet' <<<"$out" || fail "status: pending message missing"
ok "status shows progress, states and pending messages"

grep -q '■ house-docs \[chat\] chat only, no worker team' <<<"$out" || fail "status: a project with only a chat agent is not 'stopped'"
grep -q 'chat agent running · 1 session open in the Claude app · last active 2m ago' <<<"$out" || fail "status: open chat sessions missing"
ok "status lists the chat agent and its open sessions"

# A project named like the lab's folder (the one the lab is developed in): say which sessions are whose.
! grep -q 'control room' <<<"$out" || fail "status: a note about the control room where no name clashes"
ln -s "$T/lab" "$T/house-docs"
same="$(LAB_ROOT="$T/house-docs" stat status house-docs)"
grep -A1 'chat agent running' <<<"$same" | grep >/dev/null 'this agent.s sessions are titled "house-docs\.\.\." (environment house-docs:repo); the control room.s are titled "Control room"' \
  || fail "status: nothing tells the control room from the chat agent of a project named like the lab's folder: $same"
ok "status tells the control room's sessions from those of a project named like the lab's folder"

head -n 1 <<<"$out" | grep >/dev/null 'workers use your Claude plan.*not a bill.*plan token stored · API key stored' || fail "status: billing mode missing"
grep -q '■ tiny-db .*all plan usage at API prices, not a bill' <<<"$out" || fail "status: plan usage should not read as a bill"
grep -q '■ invoice-parser .*est. \$[0-9.]* (24h \$[0-9.]*)$' <<<"$out" || fail "status: API spend should stay a plain estimate"
! grep -q 'fake-plan-token\|fake-api-key' <<<"$out" || fail "status printed a credential"
grep -q 'agent 1 builder  done .* last: 37 turns, context 19k→63k' <<<"$out" || fail "status: context of the last session missing"
grep -q 'agent 1 builder  running .* context [0-9]*k now' <<<"$out" || fail "status: context of the running session missing"
ok "status shows who pays, and how large each agent's context is"

stat status --json | python3 -c '
import json, sys
p = {x["name"]: x for x in json.load(sys.stdin)}
assert "history" not in p["pixel-quest"], "status --json should stay cheap"
assert sum(t["status"] == "doing" for t in p["pixel-quest"]["tasks"]["items"]) == 3
assert p["tiny-db"]["tasks"]["total"] == 30, "tasks kept as one file each in tasks/ are not counted"
last = p["tiny-db"]["agents"][0]["last_session"]
assert (last["turns"], last["context_start"], last["context_peak"], last["auth"]) == ("37", 19000, 63400, "plan"), last
assert p["pixel-quest"]["agents"][0]["context"] > 19000 and p["pixel-quest"]["agents"][0]["last_session"]["context_peak"] == 0
assert p["tiny-db"]["cost_plan"] == p["tiny-db"]["cost"] > 0 and p["invoice-parser"]["cost_plan"] == 0
chat = p["house-docs"]["chat"]
assert p["house-docs"]["state"] == "chat" and chat["sessions"] == 1 and chat["last_activity"], chat
assert p["pixel-quest"]["chat"] is None and p["pixel-quest"]["auth"]["mode"] == "plan"
' || fail "status --json"
ok "status --json lists tasks, context sizes, billing and the chat agent, without the dashboard-only extras"

# --- the dashboard
python3 "$SRC/labstat.py" serve --port "$PORT" 2>/dev/null &
SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "localhost:$PORT/app.js" && break; sleep 0.1; done
get() { curl -sf "localhost:$PORT$1"; }

for path in / /p/pixel-quest /p/invoice-parser /p/tiny-db /p/markdown-lsp /p/house-docs /p/evil /log/pixel-quest/1 /log/evil/1 \
            /log/pixel-quest/99 /app.js /api/status; do
  get "$path" > /dev/null || fail "GET $path"
done
ok "every page answers 200"

[ "$(curl -s -o /dev/null -w '%{http_code}' "localhost:$PORT/p/nope")" = 404 ] || fail "unknown project should be 404"
[ "$(curl -s -o /dev/null -w '%{http_code}' "localhost:$PORT/p/..%2f..")" = 404 ] || fail "odd path should be 404"
ok "unknown paths answer 404"

hdr="$(curl -s -D - -o /dev/null "localhost:$PORT/" | tr -d '\r')"
grep -q "^Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'self'; connect-src 'self'" <<<"$hdr" \
  || fail "missing or weaker Content-Security-Policy"
grep -q '^X-Frame-Options: DENY' <<<"$hdr" || fail "missing X-Frame-Options"
ok "security headers are set"

# Agent-controlled text (tasks, commits, notes, state, logs) must never reach the page as markup.
for path in / /p/evil /p/evil-chat /log/evil/1; do
  get "$path" > "$T/page"
  ! grep -q '<script>alert\|<img src=x' "$T/page" || fail "$path: unescaped agent text"
  [ "$(grep -o '<script' "$T/page" | wc -l)" = 1 ] || fail "$path: expected exactly one script tag (app.js)"
done
get /p/evil | grep >/dev/null '&lt;script&gt;alert(1)' || fail "/p/evil: the escaped text should be visible"
ok "agent-controlled text is escaped"

get / > "$T/page"
grep -q 'invoice-parser</a></b> · Stuck' "$T/page" || fail "overview: stuck project not flagged"
grep -q 'Agent 4 is running but has written nothing' "$T/page" || fail "overview: silent agent not flagged"
grep -q '<title>(' "$T/page" || fail "overview: title should count what needs attention"
grep -q 'tokens of context' "$T/page" || fail "overview: a very long session is not flagged"
ok "overview flags what needs attention"

# Chats come first: each open one with its state, its link into the Claude app and its subagents under it.
python3 - "$T/page" <<'PY' || fail "overview: chats and their subagents"
import re, sys
page = open(sys.argv[1]).read()
at = [page.index(x) for x in ("<h2>Chats</h2>", "<h2>Quiet projects</h2>", "<h2>Worker teams</h2>", "worker team not running")]
assert at == sorted(at), at
chats, quiet, teams = page[at[0]:at[1]], page[at[1]:at[2]], page[at[2]:]
box = chats[chats.index("/p/recipe-box"):]
box = box[:box.index("</section>")]
tags, photos = box.index("<b>Tag names</b>"), box.index("<b>Import recipes from photos</b>")
assert tags < photos, "a chat that waits for the human comes before one at work"
assert "your turn" in box[tags:photos] and "3 subagents finished in the last hour" in box[tags:photos]
rest = box[photos:]
assert "working</span>" in rest and "href='https://claude.ai/code/session_01Fixture1'" in box
for want in ("reads</span><div class=when>general-purpose · working for 9m", "photo upload</span><div class=when>reviewer · nothing written for 14m",
             "parser suite</span><div class=when>tester · finished 21m ago", "Chat opened ", "idle</span>"):
    assert want in rest, want
assert "2 commits not pushed" in box
assert "1 chat open" in chats[chats.index("/p/house-docs"):], "a container that does not list its chats"
assert "/p/tax-helper" in quiet and "/p/old-blog" in quiet and "stopped" in quiet
assert "Left behind" not in page, "a stopped container's subagents are shown"
assert "/p/pixel-quest" in teams and "/p/recipe-box" not in teams
tile = lambda k: re.search(k + r"</div><div class=v>(\d+)", page).group(1)
assert (tile("Chats working"), tile("Your turn"), tile("Subagents")) == ("3", "7", "4"), "with evil-chat, and trail-map, whose container lists no chats"
assert "onclick=alert(3)" not in page
PY
# A container from before the list of chats: read from the agent's home and the machine's processes.
python3 - "$T/page" <<'PY' || fail "overview: the chats of an older container"
import re, sys
page = open(sys.argv[1]).read()
box = page[page.index("/p/trail-map'>"):]
box = box[:box.index("</section>")]
at = [box.index(x) for x in ("Draw contour lines</b><span class='pill p-warn'><i>▲</i>needs you", "Why is the north arrow &lt;wrong&gt;?</b><span class='pill p-turn'><i>◆</i>your turn",
                             "Make the map work offline</b><span class='pill p-live'><i>●</i>working", "Compare tile formats</span><div class=when>Explore · working for", "3 paused threads</summary>", "Give the peaks their heights</b><span class='pill p-idle'>", "Colour the lakes</b><span class='pill p-idle'>",
                             "Print a map on paper</b><span class='pill p-idle'>")]
assert at == sorted(at), at
for no in ("Fix the legend", "An old thread", "Can the map work", "Trail-map", "a b.png", "not known", "interrupted", "Check the trails and the huts", "Untitled"):
    assert no not in box, no
for title, state in (("Chat opened [^<]*", "empty"), ("Render all the tiles", "background work"), ("Only the trails.", "idle"), ("Only the huts.", "your turn"),
                     ("The scale bar is next.", "your turn"), ("The bridge data is ready, [^<]*", "your turn")):
    assert re.search(f"<b>{title}</b><span class='pill p-\\w+'><i>.</i>{state}</span>", box), (title, state)
assert "paused, last active 1h" in box and box.index("The bridge data") < box.index("3 paused threads"), "a paused thread that asked something is folded away"
assert box.count("working</span>") == 1, "a chat without a process is shown at work"
line = page[page.index("Not in these totals"):]
line = line[:line.index("</p>")]
assert "/p/house-docs" in line and line.count("<a ") == 1, line
PY
python3 - "$SRC" <<'PY' || fail "what counts as asking the human"
import sys
sys.path.insert(0, sys.argv[1])
from labchat import Transcript, asks
for x in ("The fix is ready, but it restarts the server, so it needs your yes", "It still waits for your yes to restart the queue.", "You decide.", "This waits for you.",
          "Shall I have it set up?", "**What I'd do on your yes**\n- move the data", "Your decision: A or B", "Please approve the next prompt.", "If you agree, tell me.", "It waits for your answer.", "I start on your OK.", "Nothing is deleted without your approval.",
          "You don't need to do anything for the backup. It runs. The restart needs your yes.", "Il me faut ton accord."):
    assert asks(x), x
for x in ("The fix is on main.", "See https://a.example/?q=1 or `what?`", "It waits for the build.", 'Requests such as "it needs your yes" and “which one?” now count.',
          "The switch itself is your decision. You don't need to do anything now.", "After two matching evenings, you'll be asked for your yes.",
          "If a chat drops out of auto again, tell me.", "Fixed and live, please reopen the page once.", "Nothing waits for you.",
          "If the coordinator passes your answer on to a thread, the question is settled.", "It was urgent, so I didn't wait for your answer.", "Your choice stays: the dark theme.",
          "The dashboard was missing some threads that wait for your answer.", "The command installs it, and asks for your approval if the control room runs it.", "Thanks for your answer."):
    assert not asks(x), x

def after(*steps):
    """(asked, owed) after these steps of a thread, a minute apart from 13:00."""
    tr = Transcript()
    for n, (what, text) in enumerate((("you", "Start"), *steps)):
        row = {"type": "user", "timestamp": f"2026-12-29T13:{n:02d}:00.000Z", "message": {"content": text}}
        if what == "you":
            row["origin"] = {"kind": "human"}
        elif what != "relay":
            use = {"type": "tool_use", "id": str(n), "name": "mcp__hearthbot__" + what, "input": text if isinstance(text, dict) else {"text": text}}
            row = {**row, "type": "assistant", "message": {"content": [use]}}
        tr.take(row, (n, 1))
    return bool(tr.asked), tr.owed
relay = lambda at, who="user": ("relay", f'<project_claude_message><relay from="coordinator"><cited id="c" author="{who}" at="2026-12-29T{at}Z" where="timeline">Yes</cited></relay></project_claude_message>')
ask, quiet = ("post_message", "Shall I?"), ("no_reply_needed", {})
assert after() == (False, True) and after(quiet) == (False, False) and after(("update_progress_checklist", "x")) == (False, True)
assert after(ask, quiet) == (True, False) and after(ask, ("you", "Yes")) == (False, True)
assert after(ask, ("post_message", "Done.")) == (False, False), "the last post decides"
assert after(ask, ("update_progress_checklist", "x"), quiet) == (True, False), "progress is no post"
assert after(ask, relay("13:01:30")) == (False, False), "an answer given in another chat"
assert after(ask, relay("12:59:00")) == (True, False) and after(ask, relay("13:01:30", "coordinator")) == (True, False), "older words, or not the human's"
assert after(("request_decision", {}), ("post_message", "The report is attached.")) == (True, False), "a card stays open"
assert after(("post_widget", {"widget": "chart_display_v0", "text": "Sales by month."})) == (False, False)
PY
# Where a container could ask, a chat's own words are no title: neither under a foreign name nor in the status.
curl -s -H 'Host: evil.example' "localhost:$PORT/" > "$T/closed"; get /api/status >> "$T/closed"
! grep -q 'north arrow\|map work offline\|contour\|on paper' "$T/closed" || fail "a chat's words are shown where the chats are closed"
grep -q 'Chat opened' "$T/closed" || fail "a chat without a title that may be shown has none"
for n in "b:The scale bar is next." "9:Only the trails." "a:Only the huts."; do
  get "/chat/trail-map/0000001${n%%:*}-0000-4000-8000-000000000000" | grep >/dev/null "<h2 class=plain>${n#*:}</h2>" || fail "a chat's own page has another title than the overview: $n"
done
grep -q 'chat agent running · 8 sessions open' <<<"$(stat status trail-map)" && grep -q 'chat agent running · 1 session open' <<<"$(stat status house-docs)" \
  || fail "status counts other chats than the dashboard"
ok "chats of a container of any age are shown with their state, subagents and titles; paused ones are apart, unknown ones are named"

get /p/recipe-box > "$T/page"
for no in 'class=ring' 'Spend (est.)' 'Plan usage' 'Last 24 hours' "class=bar"; do
  ! grep -q "$no" "$T/page" || fail "project page: a project without a team shows a team's $no"
done
grep -q 'Import recipes from photos' "$T/page" || fail "project page: chats missing"
get /p/house-docs | grep >/dev/null '1 chat open.*is not known.*One of the two is missing here' || fail "project page: chats that cannot be told are not explained"
# The logins have a line of their own, not a place among the themes.
python3 - "$T/page" <<'PY' || fail "the logins are not on a line of their own"
import re, sys
page = open(sys.argv[1]).read()
assert "/login" not in re.search("<nav class=themes.*?</nav>", page).group(0) and "<a class=logins href='/login'>" in page
PY
get /p/tiny-db > "$T/page"
grep -q 'Plan usage</div>' "$T/page" || fail "project page: plan usage is shown as spend"
grep -q 'last session: [0-9]* turns, context 19k→' "$T/page" || fail "project page: context of the last session missing"
grep -q 'Done · 30' "$T/page" || fail "project page: tasks from tasks/ missing"
get /p/invoice-parser | grep >/dev/null 'Spend (est.)' || fail "project page: API spend label"
ok "pages show chats first with their subagents, plan usage and context sizes"

get /p/pixel-quest > "$T/page"
for want in 'Tasks done over time' 'Last 24 hours' 'In progress · 3' 'Up next · 15' 'Done · 23' 'Your messages' \
            "class='seg live'" 'class=cm' 'class=hit'; do
  grep -q "$want" "$T/page" || fail "project page: missing $want"
done
ok "project page has the chart, timeline, tasks and messages"

# --- themes: the look is the viewer's choice, kept in a cookie
get / > "$T/page"
grep -q '<html lang=en data-theme=mono class=t-mono>' "$T/page" || fail "themes: mono should be the default look"
for t in mono paper tokyo ember sand phosphor; do
  grep -q "href='?theme=$t'" "$T/page" || fail "themes: no link to choose $t"
  grep -q ":root\[data-theme=$t\]{" "$T/page" || fail "themes: no palette for $t"
done
hdr="$(curl -s -D - -o /dev/null "localhost:$PORT/p/pixel-quest?theme=tokyo" | tr -d '\r')"
grep -q '^HTTP/1.[01] 303' <<<"$hdr" && grep -q '^Location: /p/pixel-quest$' <<<"$hdr" \
  || fail "themes: choosing one should lead back to the same page"
grep -q '^Set-Cookie: theme=tokyo; Path=/; ' <<<"$hdr" || fail "themes: the choice is not kept in a cookie"
curl -sf -H 'Cookie: other=1; theme=sand' "localhost:$PORT/p/pixel-quest" > "$T/page"
grep -q '<html lang=en data-theme=sand class=t-ember>' "$T/page" || fail "themes: the cookie's theme is not used"
grep -q "href='?theme=sand' class=on" "$T/page" || fail "themes: the theme in use is not marked"
# A name the dashboard does not know changes nothing, in the address or in the cookie.
[ "$(curl -s -o /dev/null -w '%{http_code}' "localhost:$PORT/?theme=nope")" = 200 ] || fail "themes: an unknown name should be ignored"
curl -s -D - -o /dev/null "localhost:$PORT/?theme=%3Cscript%3E" | grep -qi '^Set-Cookie' && fail "themes: a cookie for an unknown name"
curl -sf -H 'Cookie: theme=nope' "localhost:$PORT/" | grep >/dev/null 'data-theme=mono class=t-mono' \
  || fail "themes: an unknown cookie should give the default look"
ok "themes: mono by default, a cookie keeps the viewer's choice, unknown names are ignored"

get /p/markdown-lsp | grep >/dev/null 'bootstrapping' || fail "bootstrapping project page"
get /api/status | python3 -c '
import json, sys
p = {x["name"]: x for x in json.load(sys.stdin)}
q = p["pixel-quest"]
assert q["history"][-1]["done"] == 23 and q["history"][-1]["total"] == 41, q["history"][-1]
t = p["tiny-db"]["history"]
assert t[-1]["done"] == 30 and t[-1]["total"] == 30 and t[0]["done"] == 0, (t[0], t[-1])
assert q["eta_seconds"] and q["activity"] and len(q["messages"]) == 2
assert p["tiny-db"]["done"] and p["markdown-lsp"]["tasks"] is None
' || fail "/api/status"
ok "/api/status carries history, pace and messages"

# An agent writes its own state.json: whatever is in it, status and the pages keep working.
echo '[]' > "$T/lab/projects/house-docs/logs/chat/state.json"
echo '{"state": ["x"], "detail": {"a": 1}, "since": "soon"}' > "$T/lab/projects/pixel-quest/logs/agent-1/state.json"
stat status > /dev/null || fail "status fails on an odd state.json"
sleep 2.5   # the pages share one reading of a project for two seconds
get / > /dev/null && get /p/house-docs > /dev/null && get /p/pixel-quest > /dev/null || fail "pages fail on an odd state.json"
ok "an odd state.json written by an agent does not break status or the pages"

echo "PASS $passed"
