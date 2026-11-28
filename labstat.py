#!/usr/bin/env python3
"""labstat: read-only status and logs for Agent Lab. The web dashboard's pages are in labdash.py.

Standard library only. Called by ./lab (status, logs, wait, dashboard), or directly:
  python3 labstat.py status [project] [--json]
  python3 labstat.py logs <project> [agent] [-n 40]
  python3 labstat.py wait <project> [--timeout-min 110]
  python3 labstat.py serve [--bind 127.0.0.1] [--port 8787]
"""
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

LAB_ROOT = Path(os.environ.get("LAB_ROOT") or Path(__file__).resolve().parent)
PROJECTS = LAB_ROOT / "projects"
DOCKER = os.environ.get("LAB_DOCKER", "docker")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
REF = "refs/heads/main"  # the shared repo's HEAD is parked on an unused branch (see ./lab)
STALE_SECONDS = 20 * 60  # running, but no log output for this long


# ---------------------------------------------------------------- helpers

def run(cmd, timeout=10):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout
    except (OSError, subprocess.TimeoutExpired):
        return 1, ""


def git(pdir, *args):
    rc, out = run(["git", "--git-dir", str(pdir / "upstream.git"), *args])
    return out if rc == 0 else ""


def read_kv(path):
    data = {}
    try:
        for line in path.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                data[k.strip()] = v.strip().strip("\"'")
    except OSError:
        pass
    return data


def short(text, n=140):
    text = " ".join(str(text).split())
    return text if len(text) <= n else text[: n - 1] + "…"


def ago(ts, now=None):
    if not ts:
        return "never"
    s = max(0, int((now or time.time()) - ts))
    if s < 60:
        return f"{s}s"
    if s < 3600:
        return f"{s // 60}m"
    if s < 86400:
        return f"{s // 3600}h{(s % 3600) // 60:02d}m"
    return f"{s // 86400}d{(s % 86400) // 3600}h"


def project_dirs():
    if not PROJECTS.is_dir():
        return []
    return sorted(p for p in PROJECTS.iterdir()
                  if NAME_RE.match(p.name) and (p / "upstream.git").is_dir())


def project_dir(name):
    if not NAME_RE.match(name or ""):
        return None
    p = PROJECTS / name
    return p if (p / "upstream.git").is_dir() else None


# ---------------------------------------------------------------- log events

def tail_lines(path, max_bytes=256 * 1024):
    if Path(path).is_symlink():  # agents control their log folder; never follow links out of it
        return []
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - max_bytes))
            data = f.read()
    except OSError:
        return []
    lines = data.decode("utf-8", "replace").splitlines()
    return lines[1:] if size > max_bytes else lines  # first line may be partial


def events(lines):
    for line in lines:
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if isinstance(ev, dict):
            yield ev


def tool_summary(name, inp):
    if isinstance(inp, dict):
        for key in ("command", "file_path", "path", "pattern", "url", "description", "prompt"):
            if inp.get(key):
                return f"{name}: {short(inp[key], 120)}"
    return name


def describe(ev):
    """Turn one stream-json event into a list of (kind, text) lines."""
    out = []
    kind = ev.get("type")
    if kind == "assistant":
        for b in (ev.get("message") or {}).get("content") or []:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "text" and str(b.get("text", "")).strip():
                out.append(("say", short(b["text"], 220)))
            elif b.get("type") == "tool_use":
                out.append(("tool", tool_summary(b.get("name", "?"), b.get("input"))))
    elif kind == "user":
        content = (ev.get("message") or {}).get("content")
        if isinstance(content, list):
            for b in content:
                if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("is_error"):
                    c = b.get("content")
                    if isinstance(c, list):
                        c = " ".join(x.get("text", "") for x in c if isinstance(x, dict))
                    out.append(("error", short(c or "tool error", 160)))
    elif kind == "result":
        bits = [f"{ev.get('num_turns', '?')} turns"]
        cost = ev.get("total_cost_usd")
        if isinstance(cost, (int, float)):
            bits.append(f"est. ${cost:.2f}")
        if ev.get("is_error"):
            out.append(("error", f"session failed ({', '.join(bits)}): {short(ev.get('result', ''), 140)}"))
        else:
            out.append(("end", f"session finished ({', '.join(bits)})"))
    elif kind == "system" and ev.get("subtype") == "api_retry":
        out.append(("retry", f"API retry {ev.get('attempt')}/{ev.get('max_retries')}: {ev.get('error', '')}"))
    return out


def log_lines(adir, limit):
    """Recent described events for one agent, oldest first, spanning the last two sessions."""
    files = sorted(f for f in adir.glob("*.jsonl") if not f.is_symlink())[-2:]
    lines = []
    for f in files:
        lines.append(("file", f.name))
        for ev in events(tail_lines(f)):
            lines.extend(describe(ev))
    return lines[-limit:]


# ---------------------------------------------------------------- project state

def docker_agents(name):
    rc, out = run([DOCKER, "ps", "-a", "--filter", f"label=lab.project={name}",
                   "--format", '{{.Label "lab.agent"}}\t{{.Names}}\t{{.State}}\t{{.Status}}'])
    if rc != 0:
        return None  # docker unavailable: don't guess
    agents = {}
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 4 and parts[0].isdigit():
            agents[int(parts[0])] = {"container": parts[1], "state": parts[2], "status": parts[3]}
    return agents


def session_stats(adir, now):
    stats = {"sessions": 0, "errors": 0, "cost": 0.0, "cost_24h": 0.0, "last_end": 0, "recent_fail": 0,
             "recent_sessions": []}
    try:
        if (adir / "sessions.tsv").is_symlink():
            return stats
        rows = (adir / "sessions.tsv").read_text().splitlines()
    except OSError:
        return stats
    results = []
    for row in rows:
        p = row.split("\t")
        if len(p) < 8:
            continue
        try:
            start, end, rc, cost = int(p[0]), int(p[1]), int(p[2]), float(p[3] or 0)
        except ValueError:
            continue
        failed = rc not in (0, 124) or p[5] == "true"  # 124 = hit the time limit
        stats["sessions"] += 1
        stats["errors"] += failed
        stats["cost"] += cost
        if now - end < 86400:
            stats["cost_24h"] += cost
            stats["recent_sessions"].append({"start": start, "end": end, "failed": failed, "cost": cost,
                                             "turns": p[4], "kind": p[6], "timeout": rc == 124})
        stats["last_end"] = max(stats["last_end"], end)
        results.append(failed)
    for failed in reversed(results):  # consecutive failures at the end
        if not failed:
            break
        stats["recent_fail"] += 1
    stats["recent_sessions"] = stats["recent_sessions"][-200:]
    return stats


def agent_info(pdir, n, roles, dock, now):
    adir = pdir / "logs" / f"agent-{n}"
    try:
        st = {} if (adir / "state.json").is_symlink() else json.loads((adir / "state.json").read_text())
    except (OSError, ValueError):
        st = {}
    logs = sorted(f for f in adir.glob("*.jsonl") if not f.is_symlink())
    latest = logs[-1] if logs else None
    actions = []
    if latest:
        for ev in events(tail_lines(latest, 128 * 1024)):
            actions.extend(describe(ev))
    info = {
        "id": n,
        "role": st.get("role") or (roles[n - 1] if n - 1 < len(roles) and roles[n - 1] else "builder"),
        "state": st.get("state", "starting"),
        "detail": st.get("detail", ""),
        "since": st.get("since"),
        "last_actions": actions[-5:],
        "last_activity": latest.stat().st_mtime if latest else None,
        "stale": False,
        **session_stats(adir, now),
    }
    if dock is not None:
        d = dock.get(n)
        info["container"] = d
        if not d:
            info["state"] = "missing"
        elif d["state"] != "running":
            info["state"] = "stopped" if d["state"] in ("exited", "created", "dead") else d["state"]
    if info["state"] == "running" and info["last_activity"] and now - info["last_activity"] > STALE_SECONDS:
        info["stale"] = True
    return info


def pending_messages(notes):
    m = re.search(r"^## Messages from the human\s*$(.*?)(?=^## |\Z)", notes, re.M | re.S)
    if not m:
        return 0
    body = m.group(1)
    handled = len(re.findall(r"handled by agent\s*\d+", body, re.I))
    return max(0, len(re.findall(r"^### ", body, re.M)) - handled)


def human_messages(notes):
    """The human's messages in NOTES.md, oldest first: [{"when", "text", "handled"}]."""
    m = re.search(r"^## Messages from the human\s*$(.*?)(?=^## |\Z)", notes, re.M | re.S)
    out = []
    for block in re.split(r"^### ", m.group(1) if m else "", flags=re.M)[1:]:
        head, _, text = block.partition("\n")
        out.append({"when": short(head.split("·")[0], 40), "text": short(text, 600),
                    "handled": bool(re.search(r"handled by agent\s*\d+", block, re.I))})
    return out[-20:]


DONE_WORDS = ("done", "passing", "passes")


def task_items(raw):
    """The task dicts in a tasks.json text. Raises ValueError when it isn't JSON."""
    data = json.loads(raw)
    if isinstance(data, dict):
        data = data.get("tasks", [])
    return [t for t in data if isinstance(t, dict)] if isinstance(data, list) else []


def is_done(task):
    return str(task.get("status", "")).lower() in DONE_WORDS


_HISTORY = {}  # (project dir, commit sha) -> (done, total): a commit never changes


def task_history(pdir, limit=120):
    """Tasks done and total after each commit that touched tasks.json, oldest first."""
    out = []
    for line in git(pdir, "log", "-n", str(limit), "--format=%H%x09%ct", REF, "--", "tasks.json").splitlines():
        sha, _, ct = line.partition("\t")
        if not ct.isdigit():
            continue
        key = (str(pdir), sha)
        if key not in _HISTORY:
            try:
                items = task_items(git(pdir, "show", f"{sha}:tasks.json") or "null")
                _HISTORY[key] = (sum(map(is_done, items)), len(items))
            except ValueError:
                _HISTORY[key] = None
        if _HISTORY[key]:
            out.append({"time": int(ct), "done": _HISTORY[key][0], "total": _HISTORY[key][1]})
    out.sort(key=lambda h: h["time"])
    return out


def pace(history, now, window=6 * 3600):
    """Tasks finished per hour over the last few hours, and seconds left at that pace (or None)."""
    if len(history) < 2:
        return None, None
    last = history[-1]
    base = next((h for h in history if h["time"] >= now - window), None)
    if base is None or base is last:
        base = history[-2]
    hours = (now - base["time"]) / 3600
    gained = last["done"] - base["done"]
    if hours <= 0 or gained <= 0:
        return None, None
    rate = gained / hours
    return rate, int((last["total"] - last["done"]) / rate * 3600)


def project_info(pdir, now=None, rich=False):
    """Everything known about one project. rich=True adds what only the dashboard draws
    (task history and the last day's commits), which costs extra git calls."""
    now = now or time.time()
    name = pdir.name
    env = read_kv(pdir / "project.env")
    roles = [r.strip() for r in env.get("ROLES", "").split(",")]

    commits = []
    for line in git(pdir, "log", "-n", "10", "--format=%h%x09%ct%x09%an%x09%s", REF).splitlines():
        p = line.split("\t", 3)
        if len(p) == 4 and p[1].isdigit():
            commits.append({"sha": p[0], "time": int(p[1]), "author": p[2], "subject": p[3]})
    count = git(pdir, "rev-list", "--count", REF).strip()

    def exists(path):
        return bool(git(pdir, "ls-tree", "--name-only", REF, path).strip())

    locks = []
    for path in git(pdir, "ls-tree", "--name-only", REF, "current_tasks/").splitlines():
        if path.endswith(".gitkeep"):
            continue
        first = git(pdir, "show", f"{REF}:{path}").strip().splitlines()
        locks.append({"task": Path(path).stem, "info": short(first[0] if first else "", 100)})

    tasks = None
    raw = git(pdir, "show", f"{REF}:tasks.json")
    if raw:
        try:
            items = task_items(raw)
            held = {l["task"]: l["info"] for l in locks}
            tasks = {"done": sum(map(is_done, items)), "total": len(items), "items": [
                {"id": short(t.get("id", "?"), 60), "title": short(t.get("title", ""), 160),
                 "priority": t.get("priority") if isinstance(t.get("priority"), int) else None,
                 "status": "done" if is_done(t) else "doing" if str(t.get("id")) in held else "todo",
                 "lock": held.get(str(t.get("id")), ""), "notes": short(t.get("notes", ""), 300)}
                for t in items[:500]]}
        except ValueError:
            tasks = {"error": "tasks.json is not valid JSON"}

    notes = git(pdir, "show", f"{REF}:NOTES.md")
    dock = docker_agents(name)
    try:
        n_agents = int(env.get("AGENTS", "0") or 0)
    except ValueError:
        n_agents = 0
    ids = set(range(1, n_agents + 1)) | set(dock or {})
    agents = [agent_info(pdir, n, roles, dock, now) for n in sorted(ids)]

    extra = {}
    if rich:
        history = task_history(pdir)
        rate, eta = pace(history, now) if tasks and tasks.get("total") else (None, None)
        activity = []
        for line in git(pdir, "log", "-n", "2000", f"--since={int(now - 86400)}", "--format=%ct%x09%an", REF).splitlines():
            ct, _, author = line.partition("\t")
            if ct.isdigit():
                activity.append({"time": int(ct), "author": author})
        extra = {"history": history, "tasks_per_hour": rate, "eta_seconds": eta, "activity": activity,
                 "messages": human_messages(notes)}

    finished = exists("DONE.md")
    paused = (pdir / "control" / "PAUSE").exists()
    running = [a for a in agents if a["state"] not in ("stopped", "missing")]
    if finished:
        state = "done"
    elif paused:
        state = "paused"
    elif not running:
        state = "stopped"
    elif (all(a["state"] in ("backoff", "error", "waiting") for a in running)
          and any(a["state"] in ("backoff", "error") for a in running)):
        state = "stuck"  # failing, or waiting on an agent that's failing
    else:
        state = "running"

    return {
        "name": name,
        "state": state,
        "done": finished,
        "paused": paused,
        "bootstrapped": exists(".lab/bootstrapped"),
        "tasks": tasks,
        "commits": commits,
        "commit_count": int(count) if count.isdigit() else 0,
        "locks": locks,
        "pending_messages": pending_messages(notes),
        "notes_tail": "\n".join(notes.strip().splitlines()[-15:]) if notes else "",
        "agents": agents,
        "docker_ok": dock is not None,
        "cost": sum(a["cost"] for a in agents),
        "cost_24h": sum(a["cost_24h"] for a in agents),
        "model": env.get("MODEL", ""),
        "created": int(env["CREATED"]) if env.get("CREATED", "").isdigit() else None,
        **extra,
    }


def progress_text(p):
    t = p["tasks"]
    if t and "total" in t:
        return f"tasks {t['done']}/{t['total']}"
    if t and "error" in t:
        return t["error"]
    return "bootstrapping" if not p["bootstrapped"] else "no tasks.json yet"


def plural(n, word):
    return f"{n} {word}" + ("" if n == 1 else "s")


def agent_state_text(a, now):
    s = a["state"]
    if s == "running" and a["since"]:
        s += f" {ago(a['since'], now)}"
    elif a["detail"] and s not in ("running", "stopped"):
        s += f" ({a['detail']})"
    return s


# ---------------------------------------------------------------- text output

def render_text(projects, now):
    if not projects:
        return "No projects yet. Create one with: ./lab new <name> --spec FILE"
    out = []
    for p in projects:
        last = f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits"
        out.append(f"■ {p['name']} [{p['state']}] {progress_text(p)} · {p['commit_count']} commits · {last}"
                   f" · est. ${p['cost']:.2f} (24h ${p['cost_24h']:.2f})")
        if not p["docker_ok"]:
            out.append("  (docker not reachable: agent states may be out of date)")
        if p["pending_messages"]:
            out.append(f"  {plural(p['pending_messages'], 'message')} from you not handled yet")
        for a in p["agents"]:
            line = f"  agent {a['id']} {a['role']:<8} {agent_state_text(a, now)} · {plural(a['sessions'], 'session')}"
            if a["errors"]:
                line += f", {a['errors']} failed"
            if a["stale"]:
                line += f" · no output for {ago(a['last_activity'], now)}"
            out.append(line)
            if a["state"] == "running" and a["last_actions"]:
                out.append(f"      now: {a['last_actions'][-1][1]}")
        if p["locks"]:
            out.append("  working on: " + ", ".join(l["task"] for l in p["locks"]))
        for c in p["commits"][:3]:
            out.append(f"  {c['sha']} {ago(c['time'], now):>6} {c['author']}: {short(c['subject'], 70)}")
        out.append("")
    return "\n".join(out).rstrip()


# ---------------------------------------------------------------- commands

def cmd_status(args):
    now = time.time()
    if args.project:
        pdir = project_dir(args.project)
        if not pdir:
            sys.exit(f"no such project: {args.project}")
        projects = [project_info(pdir, now)]
    else:
        projects = [project_info(d, now) for d in project_dirs()]
    print(json.dumps(projects, indent=1) if args.json else render_text(projects, now))


def cmd_logs(args):
    pdir = project_dir(args.project)
    if not pdir:
        sys.exit(f"no such project: {args.project}")
    if args.agent:
        agents = [args.agent]
    else:
        agents = sorted(int(d.name.split("-")[1]) for d in (pdir / "logs").glob("agent-*")
                        if d.name.split("-")[1].isdigit())
    for n in agents:
        print(f"── agent {n}")
        lines = log_lines(pdir / "logs" / f"agent-{n}", args.n)
        for kind, text in lines:
            print(f"  [{kind}] {text}")
        if not lines:
            print("  no sessions yet")


def cmd_wait(args):
    """Block until something worth telling the human happens. Exit code says what."""
    pdir = project_dir(args.project)
    if not pdir:
        sys.exit(f"no such project: {args.project}")
    deadline = time.time() + args.timeout_min * 60
    stuck_since = None
    while True:
        now = time.time()
        p = project_info(pdir, now)
        reason, code = None, None
        if p["done"]:
            reason, code = "DONE: the agents marked the project finished (DONE.md).", 0
        elif p["state"] == "stopped":
            reason, code = "STOPPED: no agents are running.", 3
        elif p["state"] == "paused" and all(a["state"] in ("paused", "stopped") for a in p["agents"]):
            reason, code = "PAUSED: all agents are paused.", 6
        elif p["state"] == "stuck":
            stuck_since = stuck_since or now
            if now - stuck_since > args.stuck_min * 60:
                reason, code = f"STUCK: agents have been failing (or waiting on a failing agent) for {args.stuck_min}+ min.", 2
        else:
            stuck_since = None
        if not reason and p["bootstrapped"] and p["commits"] and now - p["commits"][0]["time"] > args.stall_hours * 3600:
            reason, code = f"STALLED: no commits for {args.stall_hours}+ hours.", 4
        if not reason and now > deadline:
            reason, code = f"STILL RUNNING: nothing notable in {args.timeout_min} min.", 5
        if reason:
            print(reason)
            print(render_text([p], now))
            sys.exit(code)
        time.sleep(args.every)


def cmd_serve(args):
    import labdash  # the web pages live next to this file
    labdash.serve(args.bind, args.port)


def cmd_insert_message(args):
    """Internal: add a human message under '## Messages from the human' in NOTES.md."""
    path = Path(args.notes)
    text = path.read_text() if path.exists() else "# Notes\n"
    stamp = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime())
    entry = f"\n### {stamp} · from the human\n{args.message.strip()}\n"
    heading = "## Messages from the human"
    if heading in text:
        i = text.index(heading)
        j = text.find("\n## ", i + len(heading))
        text = text.rstrip("\n") + "\n" + entry if j == -1 else text[:j].rstrip("\n") + "\n" + entry + text[j:]
    else:
        text = text.rstrip("\n") + f"\n\n{heading}\n" + entry
    path.write_text(text)


def main():
    ap = argparse.ArgumentParser(prog="labstat", description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("status")
    s.add_argument("project", nargs="?")
    s.add_argument("--json", action="store_true")
    s.set_defaults(fn=cmd_status)
    s = sub.add_parser("logs")
    s.add_argument("project")
    s.add_argument("agent", nargs="?", type=int)
    s.add_argument("-n", type=int, default=40)
    s.set_defaults(fn=cmd_logs)
    s = sub.add_parser("wait")
    s.add_argument("project")
    s.add_argument("--timeout-min", type=int, default=110)
    s.add_argument("--every", type=int, default=60, help="seconds between checks")
    s.add_argument("--stuck-min", type=int, default=20)
    s.add_argument("--stall-hours", type=float, default=3)
    s.set_defaults(fn=cmd_wait)
    s = sub.add_parser("serve")
    s.add_argument("--bind", default="127.0.0.1")
    s.add_argument("--port", type=int, default=8787)
    s.set_defaults(fn=cmd_serve)
    s = sub.add_parser("_insert-message")
    s.add_argument("notes")
    s.add_argument("message")
    s.set_defaults(fn=cmd_insert_message)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
