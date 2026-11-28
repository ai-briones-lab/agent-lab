#!/usr/bin/env python3
"""Builds a fake lab (projects, git history, agent logs, a stub docker) to try the dashboard on.

  python3 tests/fixtures.py DIR [--evil]
  LAB_ROOT=DIR LAB_DOCKER=DIR/docker python3 labstat.py serve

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
    # Both worker credentials are stored (fake ones), and the plan is the one in use.
    (root / "secrets").mkdir()
    (root / "secrets" / "worker.env").write_text("CLAUDE_CODE_OAUTH_TOKEN=fake-plan-token\nANTHROPIC_API_KEY=fake-api-key\n")
    (root / "secrets" / "worker.mode").write_text("plan\n")
    project(root, "markdown-lsp", age_h=0.2, roles=["builder", "builder", "tester"], tasks=[], done=0,
            last_commit_min=12, seed=9)
    if evil:
        project(root, "evil", age_h=5, roles=["builder", "tester"], tasks=GAME[:8], done=4, doing=1, seed=2, evil=True,
                messages=[(5, EVIL)])
    stub = root / "docker"
    stub.write_text('#!/bin/sh\n# stub "docker ps": prints the agents of the project named in --filter\n'
                    'for a in "$@"; do case "$a" in label=lab.project=*) cat "$(dirname "$0")/docker.d/${a#label=lab.project=}" 2>/dev/null;; esac; done\n')
    stub.chmod(0o755)


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    build(sys.argv[1], "--evil" in sys.argv)
