#!/usr/bin/env python3
"""Builds a fake lab (projects, git history, agent logs, a stub docker) to try the dashboard on.

  python3 tests/fixtures.py DIR [--evil]
  LAB_ROOT=DIR LAB_DOCKER=DIR/docker LAB_PROC=DIR/proc python3 labstat.py serve

Everything is dated relative to now, so the pages look alive. --evil adds a project whose
every agent-controlled string tries to inject HTML.
"""
import json
import os
import random
import subprocess
import sys
import time
from pathlib import Path

NOW = int(time.time())
EVIL = "<script>alert(1)</script><img src=x onerror=alert(2)>\"'&"

NOTES = """# Notes

Shared memory for all agents. Keep entries short; newest at the bottom of each section.

## Messages from the human
Unhandled messages are top priority. Mark each one "(handled by agent N: ...)" when done.
{messages}
## Decisions
- {decision}

## Failed approaches
- {failed}

## Log
{log}
"""

GAME = """tilemap-loader|Load Tiled JSON maps into the tile grid
sprite-atlas|Pack sprites into one atlas at build time
player-movement|Player walks and collides with solid tiles
camera-follow|Camera follows the player with a dead zone
input-rebinding|Keys can be rebound and are saved
enemy-patrol|Slime enemy patrols between waypoints
combat-hitboxes|Sword swing hitboxes and knockback
health-hud|Hearts HUD reflects player health
inventory-grid|Inventory grid with drag and drop
item-pickups|Coins and potions can be picked up
dialogue-box|Dialogue box with typewriter text
npc-shopkeeper|Shopkeeper sells potions for coins
save-slots|Three save slots stored in localStorage
audio-mixer|Music and SFX buses with volume sliders
pause-menu|Pause menu with resume, options, quit
level-transitions|Doors fade between maps
particle-dust|Dust particles when landing and dashing
dash-ability|Dash with cooldown and i-frames
boss-arena|Boss room locks until the boss is defeated
boss-ai|Boss has three attack phases
title-screen|Title screen with animated logo
settings-persist|Settings survive a reload
gamepad-support|Gamepad works with rumble
quest-log|Quest log tracks three sample quests
minimap|Minimap reveals explored rooms
lighting-torches|Torches light dark rooms
water-tiles|Water slows movement and splashes
chest-loot|Chests drop loot from a table
crafting-bench|Craft potions from two herbs
day-night|Day and night cycle tints the world
weather-rain|Rain weather with sound
achievements|Ten achievements with toasts
speedrun-timer|Optional speedrun timer
localisation|Strings load from en and fr files
accessibility-contrast|High-contrast mode
perf-60fps|Holds 60 fps with 500 sprites
mobile-touch|Touch controls on phones
e2e-playthrough|Scripted playthrough of level one passes
credits-roll|Credits roll after the boss
bundle-size|Production bundle under 2 MB
release-build|One-command release build""".splitlines()

INVOICE = """pdf-text-layer|Extract the text layer from PDF invoices
ocr-fallback|Fall back to OCR for scanned invoices
vendor-detect|Detect the vendor from the header
totals-parse|Parse subtotal, VAT and total
line-items|Extract line items into rows
currency-detect|Detect CHF, EUR and USD amounts
date-formats|Parse Swiss and ISO date formats
iban-extract|Extract and validate IBANs
qr-bill|Decode Swiss QR-bill payloads
multi-page|Handle invoices spanning several pages
confidence-scores|Give each field a confidence score
json-schema|Output validates against the schema
cli-batch|CLI parses a folder in one run
csv-export|Export parsed invoices to CSV
duplicate-detect|Flag duplicate invoices
golden-set|All 40 golden invoices parse correctly
error-report|Readable report for failed files
docs-usage|Usage guide with examples""".splitlines()

TINYDB = [f"{x}|{x.replace('-', ' ').capitalize()}" for x in (
    "page-format pager-cache btree-insert btree-split btree-delete btree-scan wal-append wal-replay "
    "checkpoint tx-begin-commit tx-rollback lock-manager sql-tokenizer sql-parser select-where "
    "insert-values update-set delete-where order-by limit-offset create-table drop-table "
    "secondary-index query-planner repl-shell crash-recovery fuzz-parser bench-inserts "
    "docs-file-format docs-sql").split()]

SAYS = ["The failing test points at the collision resolver; checking how tiles are indexed.",
        "Tests pass locally. Updating tasks.json and NOTES.md before pushing.",
        "The lock is mine. Starting with a failing test for the new behaviour.",
        "Rebased onto main: two other agents pushed meanwhile, no conflicts.",
        "Found it: an off-by-one at the right edge of the map. Fixing and adding a regression test."]
TOOLS = [("Bash", {"command": "./test.sh --fast"}), ("Read", {"file_path": "src/engine/collision.ts"}),
         ("Edit", {"file_path": "src/engine/collision.ts"}), ("Bash", {"command": "git pull --rebase && git push"}),
         ("Grep", {"pattern": "resolveCollision"}), ("Bash", {"command": "npm run build 2>&1 | tail -5"}),
         ("Write", {"file_path": "tests/collision.test.ts"})]


def fast_import(repo, commits):
    """commits: [(time, author, message, {path: text or None})], applied to refs/heads/main."""
    out = []
    for i, (when, author, msg, files) in enumerate(commits):
        who = f"{author} <{author}@lab.local> {int(when)} +0000"
        m = msg.encode()
        out.append(f"commit refs/heads/main\nmark :{i + 1}\nauthor {who}\ncommitter {who}\ndata {len(m)}\n".encode() + m + b"\n")
        if i:
            out.append(f"from :{i}\n".encode())
        for path, text in files.items():
            if text is None:
                out.append(f"D {path}\n".encode())
            else:
                b = text.encode()
                out.append(f"M 100644 inline {path}\ndata {len(b)}\n".encode() + b + b"\n")
        out.append(b"\n")
    subprocess.run(["git", "--git-dir", str(repo), "fast-import", "--quiet"], input=b"".join(out), check=True)


def event_log(rng, n, ending=None):
    lines = []
    for i in range(n):
        if rng.random() < 0.3:
            block = {"type": "text", "text": rng.choice(SAYS)}
        else:
            name, inp = rng.choice(TOOLS)
            block = {"type": "tool_use", "name": name, "input": inp}
        # the context grows with every step, and nearly all of it is read from the cache
        usage = {"input_tokens": 3, "cache_read_input_tokens": 19000 + i * 1200, "cache_creation_input_tokens": 1200,
                 "output_tokens": 200}
        lines.append({"type": "assistant", "message": {"content": [block], "usage": usage}})
        if rng.random() < 0.06:
            lines.append({"type": "user", "message": {"content": [
                {"type": "tool_result", "is_error": True, "content": "Exit code 1\nFAIL 38/41\nERROR dash-ability: cooldown not reset"}]}})
    if ending:
        lines.append(ending)
    return "\n".join(json.dumps(x) for x in lines) + "\n"


def project(root, name, *, age_h, roles, tasks, done, doing=0, state="running", last_commit_min=4,
            messages=(), model="", stale_agent=None, seed=1, evil=False, layout="json", auth=""):
    """layout "dir" is one file per task in tasks/ (new projects), "json" the older tasks.json.
    auth "plan" or "api" makes the sessions carry who paid and their context size, as newer loops record."""
    rng = random.Random(seed)
    p = root / "projects" / name
    (p / "logs").mkdir(parents=True)
    (p / "control").mkdir()
    subprocess.run(["git", "init", "-q", "--bare", str(p / "upstream.git")], check=True)
    (p / "upstream.git" / "HEAD").write_text("ref: refs/heads/lab-unused\n")  # as ./lab parks it
    n = len(roles)
    t0 = NOW - int(age_h * 3600)
    boot = t0 + 22 * 60
    end = NOW - last_commit_min * 60
    tasks = [dict(zip(("id", "title"), t.split("|")), priority=1 + i * 5 // max(1, len(tasks)), status="todo",
                  verify=["./test.sh"], notes="") for i, t in enumerate(tasks)]
    if evil:
        for t in tasks:
            t["title"] += EVIL
            t["notes"] = EVIL

    def task_files(changed=None):
        if layout == "dir":
            return {f"tasks/{t['id']}.json": json.dumps(t, indent=1) for t in ([changed] if changed else tasks)}
        return {"tasks.json": json.dumps(tasks, indent=1)}

    def notes(log):
        msgs = "".join(f"\n### {time.strftime('%Y-%m-%d %H:%M UTC', time.gmtime(NOW - m * 60))} · from the human\n{text}\n"
                       for m, text in messages)
        return NOTES.format(messages=msgs, decision="TypeScript + Vitest: installed, fast, boring." + (EVIL if evil else ""),
                            failed="Snapshot tests of rendered frames were flaky; compare game state instead.",
                            log="\n".join(log[-12:]))

    commits = [(t0, "human", f"new project {name}", {"SPEC.md": f"# {name}\n", "NOTES.md": notes([]),
                                                     "current_tasks/.gitkeep": ""})]
    log = []
    if tasks or state != "running":
        commits.append((boot, "agent-1", "bootstrap", {**task_files(), ".lab/bootstrapped": "", "test.sh": "#!/bin/sh\n"}))
        # finished tasks: front-loaded, with quiet spells, like real agents
        times = sorted(boot + (end - boot) * (rng.random() ** 0.8) for _ in range(done))
        for i, when in enumerate(times):
            agent = 1 + rng.randrange(n)
            t = tasks[i]
            claim = when - rng.randint(15, 70) * 60
            if claim > boot:
                commits.append((claim, f"agent-{agent}", f"claim {t['id']} (agent {agent})",
                                {f"current_tasks/{t['id']}.txt": f"agent {agent}\n"}))
            t["status"] = "done"
            log.append(f"- agent {agent}: {t['title']} done, tests green.")
            subject = t["title"] + (EVIL if evil else "")
            commits.append((when, f"agent-{agent}", subject, {
                **task_files(t), "NOTES.md": notes(log),
                f"current_tasks/{t['id']}.txt": None} if claim > boot else task_files(t)))
        for k in range(doing):
            t = tasks[done + k]
            agent = 1 + k % n
            stamp = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(end - (k + 1) * 600))
            commits.append((end - (doing - k) * 400, f"agent-{agent}", f"claim {t['id']} (agent {agent})",
                            {f"current_tasks/{t['id']}.txt": f"agent {agent} · {stamp} · failing test first, then the fix\n"}))
        if state == "done":
            commits.append((end, "agent-2", "DONE: every task verified", {"DONE.md": "# Done\n"}))
    commits.sort(key=lambda c: c[0])
    fast_import(p / "upstream.git", commits)

    (p / "project.env").write_text(f"AGENTS={n}\nROLES={','.join(roles)}\nMODEL={model}\nCREATED={t0}\n")
    docker = []
    for a in range(1, n + 1):
        adir = p / "logs" / f"agent-{a}"
        adir.mkdir()
        rows, t = [], (boot if a > 1 else t0 + 60)
        since = NOW - rng.randint(3, 70) * 60   # when the live session started
        last_session_end = since - 10 if state == "running" else end + 300
        while t < last_session_end - 600:
            dur = rng.randint(18, 95) * 60
            stop = min(t + dur, last_session_end)
            bad = state == "stuck" and stop > NOW - 2.2 * 3600 or rng.random() < 0.07
            if bad and state == "stuck":
                stop = t + rng.randint(20, 90)
            cost = 0.02 if bad else round((stop - t) / 3600 * rng.uniform(1.6, 3.4), 2)
            fname = time.strftime("%Y%m%d-%H%M%S", time.gmtime(t)) + "_deadbeef.jsonl"
            turns = rng.randint(20, 140)
            rows.append(f"{int(t)}\t{int(stop)}\t{1 if bad else 0}\t{cost}\t{turns}\t"
                        f"{'true' if bad else 'false'}\t{'init' if not rows and a == 1 else 'work'}\t{fname}"
                        + (f"\t{auth}\t19000\t{19000 + turns * 1200}" if auth else ""))
            last = (fname, stop, bad, cost)
            t = stop + (rng.choice([60, 120, 240, 480, 960]) if bad else 5)
        (adir / "sessions.tsv").write_text("\n".join(rows) + ("\n" if rows else ""))
        if rows:
            fname, stop, bad, cost = last
            ending = {"type": "result", "num_turns": 3 if bad else 87, "total_cost_usd": cost, "is_error": bad,
                      "result": "Claude usage limit reached. Your limit resets at 6pm." if bad else "done"}
            (adir / fname).write_text(event_log(rng, 4 if bad else 60, ending))
            os.utime(adir / fname, (stop, stop))
        st, detail = state, ""
        if state == "running":
            since = since if rows else t0 + 60
            waiting = not tasks and a > 1
            st, detail = ("waiting", "agent 1 is bootstrapping the project") if waiting else \
                ("running", f"{'work' if tasks else 'init'} session from 4f9c2a1e")
            if not waiting:
                live = adir / (time.strftime("%Y%m%d-%H%M%S", time.gmtime(since)) + "_4f9c2a1e.jsonl")
                live.write_text(event_log(rng, 40))
                quiet = NOW - 34 * 60 if a == stale_agent else NOW - rng.randint(2, 40)
                os.utime(live, (quiet, quiet))
        elif state == "stuck":
            st, detail, since = "backoff", "session failed fast (exit 1), retrying in 960s", NOW - rng.randint(60, 800)
        elif state == "done":
            detail, since = "DONE.md present", end + 400
        if evil:
            detail = EVIL
        (adir / "state.json").write_text(json.dumps({"state": st, "detail": detail, "since": since, "agent": a,
                                                     "role": roles[a - 1]}))
        docker.append(f"{a}\tlab-{name}-{a}\trunning\tUp 3 hours\t{auth or 'plan'}")   # the plan is the mode in use
    (root / "docker.d").mkdir(exist_ok=True)
    (root / "docker.d" / name).write_text("\n".join(docker) + "\n")


def chat_project(root, name, *, age_h, sessions=1, model="claude-fable-5-2"):
    """A project with no worker team: only a chat agent the human talks to from the Claude app."""
    p = root / "projects" / name
    (p / "logs" / "chat").mkdir(parents=True)
    (p / "control").mkdir()
    subprocess.run(["git", "init", "-q", "--bare", str(p / "upstream.git")], check=True)
    (p / "upstream.git" / "HEAD").write_text("ref: refs/heads/lab-unused\n")
    t0 = NOW - int(age_h * 3600)
    fast_import(p / "upstream.git", [(t0, "human", "first version", {"README.md": f"# {name}\n"}),
                                     (NOW - 900, "agent-0", "Explain the setup", {"README.md": f"# {name}\nSetup.\n"})])
    (p / "project.env").write_text(f"AGENTS=0\nROLES=\nMODEL=\nCREATED={t0}\nCHAT_MODEL={model}\n")
    (p / "logs" / "chat" / "state.json").write_text(json.dumps({
        "state": "running", "detail": f"Remote Control: open {name} in the Claude app ({model})", "since": t0 + 30,
        "agent": 0, "role": "chat"}))
    screen = "\x1b[8A\x1b[J·✔︎· Connected · repo · main\n    Capacity: {}/4 · New sessions will be created in the current directory\n"
    (p / "logs" / "chat" / "remote-control.log").write_text(screen.format(0) + screen.format(sessions))
    transcripts = p / "chat-home" / ".claude" / "projects" / "-work-repo"
    transcripts.mkdir(parents=True)
    (transcripts / "0f0f0f0f.jsonl").write_text("{}\n")
    os.utime(transcripts / "0f0f0f0f.jsonl", (NOW - 120, NOW - 120))
    (root / "docker.d").mkdir(exist_ok=True)
    (root / "docker.d" / name).write_text(f"chat\tlab-{name}-chat\trunning\tUp 2 hours\t\n")


def sub(role, task, started_min, moved_s, finished=False):
    return {"role": role, "task": task, "finished": finished, "started": NOW - started_min * 60, "moved": NOW - moved_s}


def told(root, name, headline, chats, unpushed=0, written=NOW - 25, where=None):
    """The status file a chat container writes about itself (worker/loop.sh, write_status)."""
    f = where or root / "projects" / name / "logs" / "chat" / "status.json"
    f.parent.mkdir(exist_ok=True)
    f.write_text(json.dumps({
        "format": 1, "name": name, "written": written, "headline": headline, "sessions": len(chats), "branch": "main",
        "commit_count": 87, "unpushed": unpushed, "dirty": 1, "repos": [], "chats": chats,
        "commits": [{"sha": "4e9e667", "time": NOW - 1500, "author": f"{name}/agent-0", "subject": "Scale ingredients by servings"}],
        "agents": [{"role": a["role"], "task": a["task"]} for c in chats for a in c["agents"] if not a["finished"]]}))


def chat(n, title, state, opened_min, active_s, agents=(), link=True):
    return {"id": f"0000000{n}-0000-4000-8000-000000000000", "title": title, "state": state, "started": NOW - opened_min * 60,
            "since": NOW - active_s - (700 if state == "busy" else 0), "active": NOW - active_s,
            "link": f"session_01Fixture{n}" if link else "", "agents": list(agents)}


class Talk:
    """Writes a chat's transcript the way Claude Code does (the fields the dashboard reads)."""

    def __init__(self, home, sid, start, folder="-work", agent=None):
        d = Path(home) / "projects" / folder
        self.file = d / sid / "subagents" / f"agent-{agent}.jsonl" if agent else d / f"{sid}.jsonl"
        self.file.parent.mkdir(parents=True, exist_ok=True)
        self.at, self.n = start, 0

    def row(self, **fields):
        self.at += 7
        self.n += 1
        stamp = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(self.at))
        with self.file.open("a") as f:
            f.write(json.dumps({"parentUuid": None, "uuid": f"00000000-{self.n:04d}", "timestamp": stamp, **fields}) + "\n")

    def you(self, text, **more):
        self.row(type="user", origin={"kind": "human"}, message={"role": "user", "content": text}, **more)

    def say(self, text):
        self.row(type="assistant", message={"role": "assistant", "content": [{"type": "text", "text": text}]})

    def call(self, call, name, **given):
        self.row(type="assistant", message={"role": "assistant", "content": [{"type": "tool_use", "id": call, "name": name, "input": given}]})

    def result(self, call, text, failed=False, told=None):
        block = {"type": "tool_result", "tool_use_id": call, "content": text, **({"is_error": True} if failed else {})}
        self.row(type="user", message={"role": "user", "content": [block]}, **({"toolUseResult": told} if told is not None else {}))

    def meta(self, **fields):
        self.file.with_suffix(".meta.json").write_text(json.dumps(fields))


def photo_chat(root):
    """What was said in the first chat of recipe-box, and by one of its subagents."""
    home, sid = root / "projects" / "recipe-box" / "chat-home" / ".claude", "00000001-0000-4000-8000-000000000000"
    t = Talk(home, sid, NOW - 95 * 60)
    t.row(type="ai-title", aiTitle="Import recipes from photos")
    t.you('<wake reason="mention"><project><message trigger="true" from="human" trust="principal" id="cmsg_1">'
          "Read recipes from photos of handwritten cards &amp; keep the units</message></project></wake>")
    t.say("I'll look at how the importer reads **typed** recipes first, then add photos to `importer.py`.")
    t.call("toolu_01", "Bash", command="rg -n 'def parse' src && cat .env", description="Find the parsers")
    t.result("toolu_01", "src/importer.py:12:def parse_card(text):\nsrc/units.py:4:def parse_unit(word):\nOCR_API_KEY=k9f2-very-secret-value\n")
    t.call("toolu_02", "Edit", file_path="/work/repo/src/importer.py", old_string="x", new_string="y")
    t.result("toolu_02", "The file has been updated.", told={"filePath": "/work/repo/src/importer.py", "structuredPatch": [
        {"oldStart": 10, "oldLines": 5, "newStart": 10, "newLines": 8, "lines": [
            " ", " ", "-def parse_card(text):", "-    lines = text.splitlines()", "+def parse_card(source):", '+    """A card as text, or as a photo that is read first."""',
            "+    text = read_photo(source) if is_photo(source) else source", "+    lines = text.splitlines()", "     return Card(title=lines[0], steps=lines[1:])"]}]})
    t.call("toolu_03", "Bash", command="python3 tools/add_units.py", description="Teach the converter the units on the cards")
    t.result("toolu_03", "3 units added", told={"stdout": "3 units added", "stderr": "", "bashEditDiff": {"files": [
        {"filePath": "/work/repo/src/units.py", "hunks": [{"oldStart": 21, "oldLines": 2, "newStart": 21, "newLines": 5, "lines": [
            '     "tbsp": 15,', '+    "pinch": 0.3,', '+    "knob": 15,', '+    "glass": 200,', " }"]}]}], "moreFiles": 0}})
    t.call("toolu_04", "Bash", command="pytest -q", description="Run the tests")
    t.result("toolu_04", "FAILED tests/test_units.py::test_knob - assert 15 == 20\n1 failed, 41 passed in 2.31s", failed=True)
    t.say("One test fails: a *knob* of butter is 20 g on your cards, and I had written 15. I'll correct it and let a subagent try the importer on all forty cards.")
    t.call("toolu_05", "Agent", description="Test the importer on forty handwritten cards", prompt="Run the importer on cards/*.jpg", subagent_type="general-purpose")
    a = Talk(home, sid, NOW - 9 * 60, agent="a1b2c3")
    a.meta(agentType="general-purpose", description="Test the importer on forty handwritten cards", toolUseId="toolu_05")
    a.row(type="user", isSidechain=True, message={"role": "user", "content": "Run the importer on cards/*.jpg and list what it misreads."})
    a.call("toolu_a1", "Write", file_path="/work/repo/reports/cards.md", content="# Cards\n\n38 of 40 read right\n")
    a.result("toolu_a1", "File created")
    a.say("Two cards are misread: the 1 in *1/2 cup* is taken for a 7.")


def process(root, pid, start, inside=None, parent=0, command="claude"):
    """One entry of a made-up /proc (LAB_PROC). inside: the process's number in its container."""
    d = Path(root) / "proc" / str(pid)
    d.mkdir(parents=True, exist_ok=True)
    (d / "status").write_text(f"Name:\tclaude\nPid:\t{pid}\nNSpid:\t{pid}" + (f"\t{inside}" if inside else "") + "\n")
    (d / "stat").write_text(f"{inside or pid} ({'claude (x) y' if command == 'claude' else 'bash'}) S {parent} " + " ".join(["0"] * 17) + f" {start} 0 0\n")
    (d / "cmdline").write_text(command.replace(" ", "\0"))


def session(home, pid, start, sid, status, opened_min, **more):
    """The file Claude Code keeps of a running session, and leaves behind when its process dies."""
    d = Path(home) / "sessions"
    d.mkdir(parents=True, exist_ok=True)
    (d / f"{pid}.json").write_text(json.dumps({
        "pid": pid, "sessionId": sid, "procStart": str(start), "kind": "interactive", "status": status, "startedAt": (NOW - opened_min * 60) * 1000,
        "statusUpdatedAt": (NOW - 300) * 1000, "bridgeSessionId": f"session_01Trail{pid}", **more}))


def thread(home, n, words, ago_s, cited=False, note="Look into it."):
    """A chat that is a thread of a Claude project: started by the coordinator, with the human's message."""
    t = Talk(home, f"0000001{n}-0000-4000-8000-000000000000", NOW - ago_s - 7 * 4)
    t.row(type="user", message={"role": "user", "content": '<relay from="coordinator" reason="spawn">\n<note>' + note + "</note>"
          + (f'\n<cited id="cmsg_1" author="user">{words}</cited>' if cited else "") + "</relay>"})
    if not cited:
        t.you(f'@"/home/chat/uploads/a b.png" <wake reason="mention"><project><message trigger="true" from="human" trust="principal" id="cmsg_1">'
              f'{words}\n<attachment kind="image" name="a b.png" id="file_1"></attachment></message></project></wake>')
    return t


def trail_map(root):
    """A project whose chat container is from before the list of chats: its status file has none, and
    what is open is read from the agent's home and the machine's processes."""
    chat_project(root, "trail-map", age_h=300, sessions=3)
    p = root / "projects" / "trail-map"
    (p / "logs" / "chat" / "status.json").write_text(json.dumps({
        "format": 1, "name": "trail-map", "written": NOW - 20, "headline": "Offline maps are next", "sessions": 3, "branch": "main",
        "commit_count": 12, "unpushed": 0, "dirty": 0, "commits": [], "agents": [{"role": "Explore", "task": "Compare tile formats"}]}))
    home, sid = p / "chat-home" / ".claude", "0000001{}-0000-4000-8000-000000000000".format
    touch = lambda t, ago_s: os.utime(t.file, (NOW - ago_s, NOW - ago_s))
    t = thread(home, 1, "Can the map work without a network?", 40)
    t.call("toolu_r", "mcp__hearthbot__rename_thread", title="Make the map work offline")
    touch(t, 40)
    a = Talk(home, sid(1), NOW - 6 * 60, agent="b1")
    a.meta(agentType="Explore", description="Compare tile formats", toolUseId="toolu_x")
    a.say("Reading")
    touch(a, 20)
    touch(thread(home, 2, "Why is the north arrow &lt;wrong&gt;?", 900), 900)
    (home / "projects" / "-work" / sid(2)).mkdir()
    (home / "projects" / "-work" / sid(2) / "custom-title.json").write_text('{"customTitle":"Trail-map","by":"remote"}')
    touch(thread(home, 3, "Draw contour lines", 500, cited=True), 500)
    touch(thread(home, 4, "Print a map on paper", 7200), 7200)              # its process ended: paused
    t = thread(home, 5, "Fix the legend", 7300)
    t.call("toolu_s", "mcp__hearthbot__set_thread_resolved", resolved=True)       # closed
    touch(t, 7300)
    touch(thread(home, 6, "An old thread", 90000), 90000)
    # Idle, and not the human's turn: nothing said yet (7), a command at work (8), nothing to tell (9). A
    # question stays theirs through both (a). 9 and a began with one message. b begins in the middle.
    post = lambda t, text: t.call("toolu_p", "mcp__hearthbot__post_message", text=text)
    mute = lambda t: t.call("toolu_n", "mcp__hearthbot__no_reply_needed", reason="nothing_to_add")
    t = thread(home, 8, "Render all the tiles", 600)
    post(t, "The render runs, see https://tiles.example/?z=1")
    touch(t, 600)
    t = thread(home, 9, "Check the trails and the huts", 700, note="Only the trails.")
    post(t, "The trails are right.")
    t.row(type="user", origin={"kind": "task-notification"}, message={"role": "user", "content": '<relay from="coordinator"><note>Thanks.</note></relay>'})
    mute(t)
    touch(t, 700)
    t = thread(home, "a", "Check the trails and the huts", 800, note="Only the huts.")
    post(t, "Two huts have moved. Shall I correct them?")
    mute(t)
    touch(t, 800)
    t = Talk(home, sid("b"), NOW - 860)
    t.say("The scale bar is next.")
    touch(t, 850)
    t = thread(home, "c", "x", 7100, note="Colour the lakes")
    t.file.write_text(t.file.read_text().splitlines()[0] + "\n")
    t.you("[Request interrupted by user]")
    touch(t, 7100)
    # Paused: d asked without a question mark, in a transcript that begins in the middle, and went on; e got a short yes.
    t = Talk(home, sid("d"), NOW - 5030)
    post(t, "The bridge data is ready, but it changes the live map, so it needs your yes.")
    t.say("Posted the result in the thread.")
    post(t, "The backup is finished.")
    mute(t)
    touch(t, 5000)
    touch(thread(home, "e", "Yes, make that this.", 6900, note="Give the peaks their heights"), 6900)
    process(root, 9148, 2001, 148, parent=9048, command="/bin/bash -c source /home/chat/.claude/shell-snapshots/snapshot-bash-x.sh")
    process(root, 9150, 2002, 150, parent=9050, command="/bin/bash -c source /home/chat/.claude/shell-snapshots/snapshot-bash-x.sh")
    process(root, 9149, 2003, 149, parent=9049, command="/bin/bash -c run-an-mcp-server")
    for pid, start, n, status in ((41, 1001, 1, "busy"), (42, 1002, 2, "idle"), (43, 1003, 3, "waiting"), (47, 1007, 7, "idle"),
                                  (48, 1008, 8, "idle"), (49, 1009, 9, "idle"), (50, 1010, "a", "idle"), (51, 1011, "b", "idle")):
        process(root, 9000 + pid, start, pid)
        session(home, pid, start, sid(n), status, 90)
    session(home, 44, 1004, sid(4), "busy", 200)                             # left behind by a dead process
    process(root, 9045, 7777, 45)
    session(home, 45, 1005, sid(5), "busy", 200)                             # its number was given to another one
    process(root, 9046, 1006, 46)
    session(home, 46, 1006, sid(6), "busy", 200, kind="headless")
    (home / "sessions" / "60.json").write_text('{"pid": [], "sessionId": 5}')


def build(root, evil=False):
    root = Path(root)
    (root / "projects").mkdir(parents=True)
    project(root, "pixel-quest", age_h=26, roles=["builder", "builder", "builder", "tester", "reviewer"], tasks=GAME,
            done=23, doing=3, stale_agent=4, seed=7, messages=[
                (310, "Use WASD and arrow keys both, please.\n(handled by agent 2: both bindings are defaults now)"),
                (12, "The dash feels too long. Halve the distance and add a short cooldown indicator.")])
    project(root, "invoice-parser", age_h=9, roles=["builder", "builder", "tester"], tasks=INVOICE, done=7, doing=2,
            state="stuck", last_commit_min=128, seed=3, auth="api")
    project(root, "tiny-db", age_h=70, roles=["builder", "builder", "tester", "docs"], tasks=TINYDB, done=30,
            state="done", last_commit_min=11 * 60, seed=5, model="claude-opus-5-5", layout="dir", auth="plan")
    chat_project(root, "house-docs", age_h=30)
    # Projects whose chat containers list their chats: at work, waiting, quiet, stopped.
    chat_project(root, "recipe-box", age_h=200)
    told(root, "recipe-box", "Import from photos works; waits for your word on the tag names", unpushed=2, chats=[
        chat(1, "Import recipes from photos", "busy", 95, 8, [
            sub("general-purpose", "Test the importer on forty handwritten cards and list what it misreads", 9, 5),
            sub("Explore", "Find every caller of the unit converter", 3, 11),
            sub("reviewer", "Review the photo upload", 31, 840),
            sub("tester", "Run the parser suite", 50, 1300, True)]),
        chat(2, "Tag names", "idle", 300, 2600, [
            sub("Explore", f"Look at how others name tags, part {i}", 70, 2700 + i, True) for i in (1, 2, 3)]),
        chat(3, "", "idle", 60 * 50, 86400 * 2, link=False)])
    photo_chat(root)
    trail_map(root)
    chat_project(root, "garden-bot", age_h=400)
    told(root, "garden-bot", "Watering plan is live", [chat(4, "Frost warning", "idle", 200, 700)])
    chat_project(root, "tax-helper", age_h=900)
    told(root, "tax-helper", "2026 forms are done", [])
    chat_project(root, "old-blog", age_h=2000)
    told(root, "old-blog", "Moved to the new host", [chat(5, "Left open", "busy", 900, 7200, [sub("builder", "Left behind", 130, 7200)])],
         written=NOW - 7200)
    (root / "docker.d" / "old-blog").write_text("chat\tlab-old-blog-chat\texited\tExited (0) 2 hours ago\t\n")
    # Both worker credentials are stored (fake ones), and the plan is the one in use.
    (root / "secrets").mkdir()
    (root / "secrets" / "worker.env").write_text("CLAUDE_CODE_OAUTH_TOKEN=fake-plan-token\nANTHROPIC_API_KEY=fake-api-key\n")
    (root / "secrets" / "worker.mode").write_text("plan\n")
    project(root, "markdown-lsp", age_h=0.2, roles=["builder", "builder", "tester"], tasks=[], done=0,
            last_commit_min=12, seed=9)
    if evil:
        project(root, "evil", age_h=5, roles=["builder", "tester"], tasks=GAME[:8], done=4, doing=1, seed=2, evil=True,
                messages=[(5, EVIL)])
        chat_project(root, "evil-chat", age_h=5)
        told(root, "evil-chat", EVIL, [{**chat(6, EVIL, "busy", 9, 9, [sub(EVIL, EVIL, 5, 5)]), "link": "session_x'onclick=alert(3)"}])
    stub = root / "docker"
    stub.write_text('#!/bin/sh\n# stub "docker ps": prints the agents of the project named in --filter\n'
                    'for a in "$@"; do case "$a" in label=lab.project=*) cat "$(dirname "$0")/docker.d/${a#label=lab.project=}" 2>/dev/null;; esac; done\n')
    stub.chmod(0o755)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    build(sys.argv[1], "--evil" in sys.argv)
