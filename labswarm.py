#!/usr/bin/env python3
"""Swarms that a project's own agent asks for: requests, limits, start and end ("lab swarm").

The agent writes a request into its log folder, projects/<name>/logs/chat/swarms/<key>.json,
and reads the answer in projects/<name>/control/swarms/<key>/, which it cannot write. A timer
runs "lab swarm tick" every minute; between two runs everything is in files, so a crash or a
reboot loses nothing. What the agent wrote is data: opened without following links, limited in
size, checked field by field, and never part of a command. Who asked is the folder it lies in.

  projects/.swarm/config.json        the limits, and what is on for which project
  projects/.swarm/records/<id>.json  one per request, kept: they are the record of the spending
"""
import fcntl
import hashlib
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(os.environ.get("LAB_ROOT") or Path(__file__).resolve().parent)
PROJECTS = ROOT / "projects"
HOME = PROJECTS / ".swarm"
RECORDS = HOME / "records"
CONFIG = HOME / "config.json"
LAB = str(ROOT / "lab")
CLIENT = [ROOT / "templates/swarm/lab-swarm", ROOT / "templates/swarm/SKILL.md"]

DEFAULTS = {"swarm_usd": 20, "month_usd": 100, "agents": 7, "hours": 4, "memory": "2g"}
REPORT_PART = 0.15        # of the budget, kept for the report
MIN_SHARE = 2.0           # dollars per agent: less does not pay for one useful session
REPORT_MINUTES = 45
WAIT_HOURS = 24           # a request that could not start by then is given up
MAX_WAITING = 5           # requests of one project in line
MAX_REQUEST = 100_000     # bytes
MAX_TASK = 30_000         # characters
DISK_FREE = 5 * 1024**3
MAX_BUNDLE = 500 * 1024**2
KEY = re.compile(r"[0-9]{8}-[0-9]{6}-[0-9a-f]{4}")
NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,39}")
OPEN = ("waiting", "starting", "working", "reporting")
NOFOLLOW = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


def die(text):
    sys.exit(f"lab: {text}")


def say(text):
    print(f"lab: {text}")


def usd(n):
    return f"${n:.2f}"


def write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def load_config():
    try:
        c = json.loads(CONFIG.read_text())
    except FileNotFoundError:
        c = {}
    except (OSError, ValueError):
        die(f"{CONFIG} cannot be read: no swarm runs until it is repaired")
    return {"limits": {**DEFAULTS, **c.get("limits", {})}, "projects": c.get("projects", {})}


def save_config(c):
    write(CONFIG, json.dumps(c, indent=1) + "\n")


def records():
    out = []
    for f in sorted(RECORDS.glob("*.json")):
        try:
            out.append(json.loads(f.read_text()))
        except ValueError:
            die(f"{f} cannot be read: it counts towards the month's spending, so nothing starts until it is repaired")
    return out


def save(r):
    write(RECORDS / f"{r['id']}.json", json.dumps(r, indent=1) + "\n")
    publish(r)


def answer_dir(r):
    return PROJECTS / r["project"] / "control" / "swarms" / r["key"]


def publish(r):
    """What the project's agent sees of its request."""
    if not (PROJECTS / r["project"]).is_dir():
        return
    d = answer_dir(r)
    shown = {k: r.get(k) for k in ("key", "id", "state", "reason", "agents", "budget_usd", "spent_usd", "data",
                                   "requested", "started", "ended", "code", "base")}
    write(d / "status.json", json.dumps(shown, indent=1) + "\n")


def month(t):
    return time.strftime("%Y-%m", time.localtime(t))


def month_total(recs, now):
    """Spent by swarms started this month; one still open counts with its whole budget."""
    return sum(r["budget_usd"] if r["state"] in OPEN else r.get("spent_usd", 0)
               for r in recs if r.get("started") and month(r["started"]) == month(now))


def lab(*args, timeout=1500):
    return subprocess.run([LAB, *map(str, args)], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True, timeout=timeout)


def last_line(text):
    lines = [x for x in text.strip().splitlines() if x.strip()]
    return (lines[-1] if lines else "no output")[:400]


# ---- reading what an agent wrote

def open_dir(*parts):
    """The folder, where no part of the path below the project's logs may be a link."""
    fd = os.open(parts[0], NOFOLLOW | os.O_DIRECTORY)
    for p in parts[1:]:
        try:
            nxt = os.open(p, NOFOLLOW | os.O_DIRECTORY, dir_fd=fd)
        finally:
            os.close(fd)
        fd = nxt
    return fd


def read_at(fd, name, limit):
    """A regular file's bytes, or None when it is anything else, or longer than the limit."""
    import stat
    try:
        f = os.open(name, NOFOLLOW, dir_fd=fd)
    except OSError:
        return None
    with os.fdopen(f, "rb") as h:
        if not stat.S_ISREG(os.fstat(h.fileno()).st_mode):
            return None
        data = h.read(limit + 1)
    return data if len(data) <= limit else None


def check(raw, limits):
    """(task, agents, budget, "") or (…, reason for the refusal)."""
    no = lambda why: ("", 0, 0.0, why)
    if raw is None:
        return no(f"the request is not a plain file of at most {MAX_REQUEST} bytes")
    try:
        d = json.loads(raw.decode("utf-8"))
    except (ValueError, RecursionError):
        return no("the request is not valid JSON")
    if not isinstance(d, dict):
        return no("the request is not a JSON object")
    task, agents, budget = d.get("task"), d.get("agents"), d.get("budget_usd")
    if not isinstance(task, str):
        return no("the task is missing")
    task = "".join(c for c in task if c in "\n\t" or (c >= " " and c != "\x7f" and not 0xD800 <= ord(c) < 0xE000)).strip()
    if not 20 <= len(task) <= MAX_TASK:
        return no(f"the task must have 20 to {MAX_TASK} characters")
    if type(agents) is not int or agents < 1:
        return no("agents must be a whole number from 1")
    if type(budget) not in (int, float) or not math.isfinite(budget) or budget <= 0:
        return no("budget_usd must be an amount in dollars")
    if agents > limits["agents"]:
        return no(f"{agents} agents is over the limit of {limits['agents']}")
    if budget > limits["swarm_usd"]:
        return no(f"{usd(budget)} is over the limit of {usd(limits['swarm_usd'])} for one swarm")
    budget = math.floor(budget * 100) / 100
    if budget * (1 - REPORT_PART) / agents < MIN_SHARE:
        most = int(budget * (1 - REPORT_PART) / MIN_SHARE)
        return no(f"{usd(budget)} is too little for {agents} agents: each needs {usd(MIN_SHARE)} after what is kept for the report"
                  + (f". It is enough for {most}" if most else f". One agent needs {usd(math.ceil(MIN_SHARE / (1 - REPORT_PART) * 100) / 100)}"))
    return task, agents, budget, ""


def new_id(project, recs):
    n = 1 + max([int(r["id"].rsplit("-", 1)[1]) for r in recs], default=0)
    while (PROJECTS / f"{project[:28]}-swarm-{n}").exists():
        n += 1
    return f"{project[:28]}-swarm-{n}"


def take_requests(conf, recs, now):
    seen = {(r["project"], r["key"]): r for r in recs}
    for project, p in sorted(conf["projects"].items()):
        if not p.get("on") or not NAME.fullmatch(project):
            continue
        try:
            fd = open_dir(PROJECTS / project / "logs" / "chat", "swarms")
        except OSError:
            continue
        try:
            for name in sorted(os.listdir(fd)):
                key, dot, kind = name.partition(".")
                if not KEY.fullmatch(key) or kind not in ("json", "stop"):
                    continue
                known = seen.get((project, key))
                if kind == "stop":
                    if known and known["state"] in OPEN:
                        known["stop"] = known.get("stop") or "report"
                    continue
                if known or sum(r["project"] == project and r["state"] == "waiting" for r in recs) >= MAX_WAITING:
                    continue
                task, agents, budget, why = check(read_at(fd, name, MAX_REQUEST), conf["limits"])
                r = {"id": new_id(project, recs), "key": key, "project": project, "task": task, "agents": agents,
                     "budget_usd": budget, "requested": int(now), "state": "refused" if why else "waiting", "reason": why}
                if why:
                    r["ended"] = int(now)
                recs.append(r)
                seen[(project, key)] = r
                save(r)
                say(f"{r['id']}: {r['state']}" + (f" ({why})" if why else ""))
        finally:
            os.close(fd)


# ---- what a swarm spent and where it stands (its loops tell, worker/loop.sh)

def agent_files(r):
    logs = PROJECTS / r["id"] / "logs"
    for i in range(1, r["agents"] + 1):
        try:
            fd = open_dir(logs, f"agent-{i}")
        except OSError:
            continue
        try:
            yield i, fd
        finally:
            os.close(fd)


def amount(text):
    try:
        n = float(text)
    except ValueError:
        return 0.0
    return n if math.isfinite(n) and n > 0 else 0.0


def spent(r, stopped=False):
    """The sessions that ended. Once the containers are gone, one still open counts whole."""
    total = 0.0
    for _, fd in agent_files(r):
        for row in (read_at(fd, "sessions.tsv", 5_000_000) or b"").decode("utf-8", "replace").splitlines():
            p = row.split("\t")
            total += amount(p[3]) if len(p) > 3 else 0
        if stopped:
            p = (read_at(fd, "session.open", 200) or b"").decode("utf-8", "replace").split()
            total += amount(p[1]) if len(p) > 1 else 0
    return round(total, 2)


def states(r):
    out = {}
    for i, fd in agent_files(r):
        try:
            out[i] = str(json.loads(read_at(fd, "state.json", 10_000) or b"{}").get("state", ""))
        except (ValueError, AttributeError):
            out[i] = ""
    return out


# ---- one swarm's way: waiting, starting, working, reporting, done

def finish(r, state, reason, now):
    r.update(state=state, reason=reason, ended=int(now))
    save(r)
    say(f"{r['id']}: {state}" + (f" ({reason})" if reason else ""))


def meminfo_free():
    try:
        for line in Path(os.environ.get("LAB_MEMINFO", "/proc/meminfo")).read_text().splitlines():
            if line.startswith("MemAvailable:"):
                return int(line.split()[1]) * 1024
    except (OSError, ValueError):
        pass
    return 0


def size(text):
    return int(text[:-1]) * (1024**3 if text.endswith("g") else 1024**2)


def hold_back(r, conf, recs, now):
    """(final, reason): why this request can't start now; final when waiting does not help."""
    lim = conf["limits"]
    if not conf["projects"].get(r["project"], {}).get("on"):
        return True, "swarms were turned off for this project"
    if r["agents"] > lim["agents"] or r["budget_usd"] > lim["swarm_usd"]:
        return True, "the limits were lowered below this request while it waited"
    used = month_total(recs, now)
    if used + r["budget_usd"] > lim["month_usd"] + 0.001:
        return True, f"{usd(r['budget_usd'])} is more than what is left this month ({usd(max(0, lim['month_usd'] - used))} of {usd(lim['month_usd'])})"
    if now - r["requested"] > WAIT_HOURS * 3600:
        return True, f"it could not start within {WAIT_HOURS} hours: {r.get('reason') or 'no reason noted'}"
    need = r["agents"] * size(lim["memory"]) + 1024**3
    free = meminfo_free()
    if free < need:
        return False, f"waits for memory: {r['agents']} agents need {need / 1024**3:.0f} GB free, the server has {free / 1024**3:.1f} GB"
    if shutil.disk_usage(PROJECTS).free < DISK_FREE:
        return False, "waits for disk space: the server has less than 5 GB free"
    return False, ""


def start(r, conf, now):
    p = conf["projects"][r["project"]]
    data = bool(p.get("data"))
    if data and not (PROJECTS / r["project"] / "work").is_dir():
        return finish(r, "failed", "the project has no permanent folder to read its data from", now)
    r.update(state="starting", started=int(now), data=data, reason="")
    save(r)
    share = math.floor(r["budget_usd"] * (1 - REPORT_PART) / r["agents"] * 100) / 100
    spec = HOME / f"{r['id']}.spec.md"
    write(spec, f"# What the agent of {r['project']} asked for\n\n{r['task']}\n")
    try:
        out = lab("_swarm-up", r["project"], r["id"], r["agents"], share, int(data), conf["limits"]["memory"], spec)
    finally:
        spec.unlink(missing_ok=True)
    m = re.search(r"^base ([0-9a-f]{40,64})$", out.stdout, re.M)
    if out.returncode or not m:
        abandon(r, "it could not be started: " + last_line(out.stdout), now)
        return
    r.update(state="working", base=m.group(1), hours=conf["limits"]["hours"])
    save(r)
    say(f"{r['id']}: started, {r['agents']} agents, {usd(r['budget_usd'])}")


def abandon(r, why, now):
    """Ends a swarm that did not get going. What its sessions cost stays on the record."""
    if (PROJECTS / r["id"] / "project.env").exists():
        stop = lab("stop", r["id"])
        r["spent_usd"] = spent(r, stopped=True)
        if stop.returncode == 0:
            lab("rm", r["id"], "--yes")
    finish(r, "failed", why, now)


def progress(r, now):
    r["spent_usd"] = max(spent(r), r.get("spent_usd", 0))
    save(r)
    now_in = states(r)
    if r.get("stop") == "now":
        return collect(r, "stopped", "stopped without a report", now)
    if r["state"] == "working":
        why = ""
        if r.get("stop"):
            why = "stopped early"
        elif "done" in now_in.values():
            why = "every task is done"
        elif now_in and len(now_in) == r["agents"] and all(s == "spent" for s in now_in.values()):
            why = "the money for the work is used up"
        elif now - r["started"] > r["hours"] * 3600:
            why = f"the time for the work ({r['hours']} hours) is over"
        if why:
            # Noted first: cut off in between, it still ends when the report's time is over.
            r.update(state="reporting", reason=why, report_since=int(now))
            save(r)
            out = lab("_swarm-report", r["id"], math.floor(r["budget_usd"] * REPORT_PART * 100) / 100)
            if out.returncode:
                r["report_since"] = 0   # no report: the next run collects what there is
            r["spent_usd"] = max(spent(r), r["spent_usd"])
            save(r)
            say(f"{r['id']}: {why}; " + ("agent 1 writes the report" if not out.returncode else "the report could not be started: " + last_line(out.stdout)))
        return
    if now_in.get(1) in ("reported", "spent") or now - r["report_since"] > REPORT_MINUTES * 60:
        collect(r, "done", r["reason"], now)


def copy_plain(src, dst, limit):
    """Copies a regular file of the lab's own clone of the swarm's workspace."""
    try:
        if not src.is_file() or src.is_symlink() or src.stat().st_size > limit:
            return False
        write(dst, src.read_text("utf-8", "replace"))
        return True
    except OSError:
        return False


def collect(r, state, reason, now):
    """Hands the result to the project, then removes the swarm. Nothing is removed that could not be handed over."""
    if not (PROJECTS / r["project"]).is_dir():
        return abandon(r, "the project that asked for it was deleted", now)
    out_dir = answer_dir(r)
    out_dir.mkdir(parents=True, exist_ok=True)
    bundle = out_dir / "code.bundle"
    out = lab("_swarm-collect", r["id"], r["base"], bundle)
    r["spent_usd"] = max(spent(r, stopped=True), r.get("spent_usd", 0))
    if out.returncode:
        r["tries"] = r.get("tries", 0) + 1
        if r["tries"] < 5:
            say(f"{r['id']}: could not collect the result, tries again: {last_line(out.stdout)}")
            return save(r)
        lab("stop", r["id"])
        return finish(r, "failed", f"its result could not be collected and is still in projects/{r['id']} on the server: {last_line(out.stdout)}", now)
    ws = PROJECTS / r["id"] / "workspace"
    found = sorted((ws / "findings").glob("*.md"))[:200]
    for f in found:
        copy_plain(f, out_dir / "findings" / re.sub(r"[^A-Za-z0-9._-]", "_", f.name), 500_000)
    if not copy_plain(ws / "REPORT.md", out_dir / "REPORT.md", 1_000_000):
        write(out_dir / "REPORT.md", f"# No report was written\n\nThe swarm ended without its last session writing one ({reason}). "
              f"What its agents noted is in findings/ ({len(found)} files).\n")
    r["code"] = bundle.exists()
    keep = r["code"] and bundle.stat().st_size > MAX_BUNDLE
    if keep:
        bundle.unlink()
        r["code"] = False
        reason += f"; its code is too large to hand over and stays in projects/{r['id']} on the server"
    finish(r, state, reason, now)
    if not keep:
        gone = lab("rm", r["id"], "--yes")
        if gone.returncode:
            say(f"{r['id']}: its copy could not be removed: {last_line(gone.stdout)}")


def client_mark():
    return hashlib.sha256(b"".join(f.read_bytes() for f in CLIENT)).hexdigest()[:12]


def tick():
    HOME.mkdir(parents=True, exist_ok=True)
    with open(HOME / "tick.lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return   # the last one is still at work
        now = time.time()
        conf, recs = load_config(), records()
        for r in recs:   # what "lab swarm stop" left
            f = HOME / f"stop-{r['id']}"
            if f.exists():
                if r["state"] in OPEN:
                    r["stop"] = "now" if f.read_text().strip() == "now" else "report"
                f.unlink()
        take_requests(conf, recs, now)
        for r in recs:
            if r["state"] == "waiting" and r.get("stop"):
                finish(r, "stopped", "withdrawn before it started", now)
            elif r["state"] == "starting":   # the run that started it was cut off
                abandon(r, "the server was interrupted while it started", now)
            elif r["state"] in ("working", "reporting"):
                if (PROJECTS / r["id"] / "project.env").exists():
                    progress(r, now)
                else:
                    finish(r, "failed", "its project was removed", now)
        if not any(r["state"] in ("starting", "working", "reporting") for r in recs):
            for r in sorted((r for r in recs if r["state"] == "waiting"), key=lambda r: (r["requested"], r["key"])):
                final, why = hold_back(r, conf, recs, now)
                if final:
                    finish(r, "refused", why, now)
                    continue
                if why:
                    if why != r["reason"]:
                        r["reason"] = why
                        save(r)
                    break   # first come, first served: a smaller one does not overtake
                start(r, conf, now)
                break
        # The command in the project's container, after an upgrade of the lab changed it.
        for name, p in conf["projects"].items():
            if p.get("on") and p.get("client") != client_mark() and lab("_swarm-client", name, "install").returncode == 0:
                with locked_config() as c:
                    if name in c["projects"]:
                        c["projects"][name]["client"] = client_mark()


class locked_config:
    """The configuration, held while it is changed: the timer and the human may meet."""
    def __enter__(self):
        HOME.mkdir(parents=True, exist_ok=True)
        self.lock = open(HOME / "config.lock", "w")
        fcntl.flock(self.lock, fcntl.LOCK_EX)
        self.c = load_config()
        return self.c

    def __exit__(self, kind, *_):
        if kind is None:
            save_config(self.c)
        self.lock.close()


# ---- the human's commands

def hidden(project):
    """Internal: what to cover in the project's folder, "file|dir <tab> path" a line. Fails when it can't tell."""
    p = load_config()["projects"].get(project, {})
    work = PROJECTS / project / "work"
    out = {}
    end = time.time() + 60
    todo = [("", 0)]
    while todo:
        rel, depth = todo.pop()
        if time.time() > end:
            die("looking for .env files took too long")
        try:
            entries = list(os.scandir(work / rel))
        except OSError:
            continue
        for e in entries:
            path = f"{rel}/{e.name}" if rel else e.name
            if e.is_symlink():
                continue
            if e.name.startswith(".env") and not e.name.endswith((".example", ".sample", ".template")):
                if e.is_file():
                    out[path] = "file"
                elif e.is_dir():
                    out[path] = "dir"
            elif e.is_dir() and depth < 4 and e.name not in (".git", "node_modules"):
                todo.append((path, depth + 1))
    for path in p.get("hide", []):
        full = work / path
        if any(part.is_symlink() for part in [full, *full.parents] if work in part.parents):
            die(f"{path}, which is to be hidden, is or lies behind a link")
        if full.is_dir():
            out[path] = "dir"
        elif full.exists():
            out[path] = "file"
    dirs = [d for d, k in out.items() if k == "dir"]
    for path, kind in sorted(out.items()):
        if any(path.startswith(d + "/") for d in dirs):
            continue
        if re.search(r"[:,\t\r\n]", path):
            die("the name of a file to hide has a character docker's options can't carry")
        print(f"{kind}\t{path}")


def number(text, what, low, high, whole=False):
    try:
        n = int(text) if whole else float(text)
    except ValueError:
        die(f"{what} takes a number, not '{text}'")
    if not (math.isfinite(n) and low <= n <= high):
        die(f"{what} goes from {low} to {high}")
    return n


def show_limits(c):
    n = c["limits"]
    say(f"limits: {usd(n['swarm_usd'])} per swarm, {usd(n['month_usd'])} per calendar month, {n['agents']} agents, "
        f"{n['hours']:g} hours of work, {n['memory']} of memory per agent; one swarm at a time")


def set_limits(args):
    names = {"--swarm": "swarm_usd", "--month": "month_usd", "--agents": "agents", "--hours": "hours", "--memory": "memory"}
    if len(args) % 2 or any(a not in names for a in args[::2]):
        die("usage: lab swarm limits [--swarm USD] [--month USD] [--agents N] [--hours H] [--memory SIZE]")
    new = {}
    for a, v in zip(args[::2], args[1::2]):
        if a == "--memory":
            if not re.fullmatch(r"[1-9][0-9]{0,5}[mg]", v) or size(v) < 512 * 1024**2:
                die("--memory takes a size from 512m, such as 2g")
            new["memory"] = v
        elif a == "--agents":
            new["agents"] = number(v, a, 1, 32, whole=True)
        else:
            new[names[a]] = number(v, a, 0.5 if a == "--hours" else 0, {"--hours": 72}.get(a, 10_000))
    with locked_config() as c:
        c["limits"].update(new)
    show_limits(c)


def overview():
    c, recs, now = load_config(), records(), time.time()
    show_limits(c)
    say(f"this month: {usd(month_total(recs, now))} of {usd(c['limits']['month_usd'])} (a running swarm counts with its whole budget; teams started by hand don't count)")
    on = [n for n, p in sorted(c["projects"].items()) if p.get("on")]
    if not on:
        say("no project may ask for a swarm: ./lab swarm <name> on")
    for n in on:
        p = c["projects"][n]
        say(f"{n} may ask for swarms; " + ("they read its whole folder, read-only" + (f" (hidden besides .env files: {', '.join(p['hide'])})" if p.get("hide") else "")
                                            if p.get("data") else "they see its committed code only"))
    for r in sorted(recs, key=lambda r: r["requested"])[-10:]:
        task = r["task"].splitlines()[0][:70] if r["task"] else ""
        print(f"  {r['id']}  {r['state']}  {r['agents']} agents, {usd(r.get('spent_usd', 0))} of {usd(r['budget_usd'])}  {time.strftime('%d %b %H:%M', time.localtime(r['requested']))}"
              + (f"  {task}" if task else "") + (f"\n      {r['reason']}" if r.get("reason") else ""))


def switch(name, args):
    if not NAME.fullmatch(name) or not (PROJECTS / name / "project.env").is_file():
        die(f"no such project: {name} (see ./lab list)")
    if args == ["on"]:
        out = lab("_swarm-client", name, "install")
        if not out.returncode:
            out = lab("_swarm-timer")
        if out.returncode:
            die(last_line(out.stdout).removeprefix("lab: "))
        with locked_config() as c:
            c["projects"].setdefault(name, {}).update(on=True, client=client_mark())
        say(f"the chat agent of {name} may now ask for swarms, with the command ~/.local/bin/lab-swarm; its new sessions know it from the skill lab-swarm")
        show_limits(c)
        if not c["projects"][name].get("data"):
            say(f"its swarms see its committed code only. To let them read its whole folder: ./lab swarm {name} data on, after a check for stored keys (lab-swarm check-secrets, in its container)")
    elif args == ["off"]:
        with locked_config() as c:
            c["projects"].setdefault(name, {})["on"] = False
        lab("_swarm-client", name, "remove")
        say(f"{name} can no longer ask for swarms. One that runs goes on: ./lab swarm stop <id> ends it")
    elif args[:2] == ["data", "on"] and (len(args) == 2 or (args[2] == "--hide" and len(args) > 3)):
        hide = [a.removeprefix("/work/").strip("/") for a in args[3:]]
        for h in hide:
            if not re.fullmatch(r"[A-Za-z0-9._ @+=/-]+", h) or any(x in ("", ".", "..") for x in h.split("/")):
                die(f"--hide takes paths inside the project's /work: '{h}'")
        with locked_config() as c:
            p = c["projects"].setdefault(name, {})
            p["data"] = True
            if len(args) > 2:
                p["hide"] = sorted(set(hide))
        say(f"swarms of {name} started from now on read its whole folder, read-only; hidden: files named .env*" + "".join(f", {h}" for h in p.get("hide", [])))
    elif args == ["data", "off"]:
        with locked_config() as c:
            c["projects"].setdefault(name, {})["data"] = False
        say(f"swarms of {name} started from now on see its committed code only")
    else:
        die("usage: lab swarm <name> on | off | data on [--hide PATH...] | data off")


def stop(args):
    if len(args) not in (1, 2) or args[1:] not in ([], ["--now"]):
        die("usage: lab swarm stop <id> [--now]")
    r = next((r for r in records() if r["id"] == args[0]), None)
    if not r:
        die(f"no such swarm: {args[0]} (see ./lab swarm)")
    if r["state"] not in OPEN:
        die(f"{r['id']} is over already ({r['state']})")
    write(HOME / f"stop-{r['id']}", "now" if args[1:] else "report")
    say(f"{r['id']} is stopped within a minute or two, " + ("without a report; what it has goes back to the project" if args[1:] else "and agent 1 then writes the report"))


def main():
    a = sys.argv[1:]
    if not a:
        overview()
    elif a == ["tick"]:
        tick()
    elif a[0] == "limits":
        set_limits(a[1:])
    elif a[0] == "stop":
        stop(a[1:])
    elif a[0] == "_hidden" and len(a) == 2:
        hidden(a[1])
    else:
        switch(a[0], a[1:])


if __name__ == "__main__":
    main()
