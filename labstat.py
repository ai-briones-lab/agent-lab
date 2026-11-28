#!/usr/bin/env python3
"""labstat: read-only status, logs and web dashboard for Agent Lab.

Standard library only. Called by ./lab (status, logs, wait, dashboard), or directly:
  python3 labstat.py status [project] [--json]
  python3 labstat.py logs <project> [agent] [-n 40]
  python3 labstat.py wait <project> [--timeout-min 110]
  python3 labstat.py serve [--bind 127.0.0.1] [--port 8787]
"""
import argparse
import html
import json
import os
import re
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

LAB_ROOT = Path(os.environ.get("LAB_ROOT") or Path(__file__).resolve().parent)
PROJECTS = LAB_ROOT / "projects"
DOCKER = os.environ.get("LAB_DOCKER", "docker")
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,39}$")
STALE_SECONDS = 20 * 60  # running, but no log output for this long


# ---------------------------------------------------------------- helpers

def run(cmd, timeout=10):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.returncode, p.stdout
    except (OSError, subprocess.TimeoutExpired):
        return 1, ""


# Reads go through "main" by name: the shared repo's HEAD is parked on an unused branch.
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
    stats = {"sessions": 0, "errors": 0, "cost": 0.0, "cost_24h": 0.0, "last_end": 0, "recent_fail": 0}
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
            end, rc, cost = int(p[1]), int(p[2]), float(p[3] or 0)
        except ValueError:
            continue
        failed = rc not in (0, 124) or p[5] == "true"  # 124 = hit the time limit
        stats["sessions"] += 1
        stats["errors"] += failed
        stats["cost"] += cost
        if now - end < 86400:
            stats["cost_24h"] += cost
        stats["last_end"] = max(stats["last_end"], end)
        results.append(failed)
    for failed in reversed(results):  # consecutive failures at the end
        if not failed:
            break
        stats["recent_fail"] += 1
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


def project_info(pdir, now=None):
    now = now or time.time()
    name = pdir.name
    env = read_kv(pdir / "project.env")
    roles = [r.strip() for r in env.get("ROLES", "").split(",")]

    commits = []
    for line in git(pdir, "log", "main", "-n", "10", "--format=%h%x09%ct%x09%an%x09%s").splitlines():
        p = line.split("\t", 3)
        if len(p) == 4 and p[1].isdigit():
            commits.append({"sha": p[0], "time": int(p[1]), "author": p[2], "subject": p[3]})
    count = git(pdir, "rev-list", "--count", "main").strip()

    def exists(path):
        return bool(git(pdir, "ls-tree", "--name-only", "main", path).strip())

    locks = []
    for path in git(pdir, "ls-tree", "--name-only", "main", "current_tasks/").splitlines():
        if path.endswith(".gitkeep"):
            continue
        first = git(pdir, "show", f"main:{path}").strip().splitlines()
        locks.append({"task": Path(path).stem, "info": short(first[0] if first else "", 100)})

    tasks = None
    raw = git(pdir, "show", "main:tasks.json")
    if raw:
        try:
            data = json.loads(raw)
            if isinstance(data, dict):
                data = data.get("tasks", [])
            items = [t for t in data if isinstance(t, dict)] if isinstance(data, list) else []
            done = sum(1 for t in items if str(t.get("status", "")).lower() in ("done", "passing", "passes"))
            tasks = {"done": done, "total": len(items)}
        except ValueError:
            tasks = {"error": "tasks.json is not valid JSON"}

    notes = git(pdir, "show", "main:NOTES.md")
    dock = docker_agents(name)
    try:
        n_agents = int(env.get("AGENTS", "0") or 0)
    except ValueError:
        n_agents = 0
    ids = set(range(1, n_agents + 1)) | set(dock or {})
    agents = [agent_info(pdir, n, roles, dock, now) for n in sorted(ids)]

    is_done = exists("DONE.md")
    paused = (pdir / "control" / "PAUSE").exists()
    running = [a for a in agents if a["state"] not in ("stopped", "missing")]
    if is_done:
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
        "done": is_done,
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


# ---------------------------------------------------------------- HTML dashboard

CSS = """
:root{--bg:#f6f6f4;--card:#fff;--ink:#1d1d1b;--mute:#6b6b66;--line:#e4e4df;--accent:#2f6f4f;
--ok:#2f7d4f;--warn:#b7791f;--bad:#c0392b;--idle:#8a8a84;--info:#2b6cb0}
@media (prefers-color-scheme:dark){:root{--bg:#141413;--card:#1e1e1c;--ink:#ecece8;--mute:#9a9a94;
--line:#2e2e2b;--accent:#6fbf8f}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);
font:15px/1.45 -apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}
main{max-width:860px;margin:0 auto;padding:16px}
header{display:flex;justify-content:space-between;align-items:baseline;margin:4px 0 14px}
h1{font-size:20px;margin:0}h2{font-size:17px;margin:0}a{color:var(--accent);text-decoration:none}
.mute{color:var(--mute);font-size:13px}.card{background:var(--card);border:1px solid var(--line);
border-radius:12px;padding:14px;margin-bottom:14px}
.row{display:flex;justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap}
.pill{font-size:12px;font-weight:600;padding:2px 9px;border-radius:99px;color:#fff;background:var(--idle);
white-space:nowrap}.s-running{background:var(--ok)}.s-backoff,.s-waiting,.s-stuck,.s-stopping{background:var(--warn)}
.s-error,.s-missing{background:var(--bad)}.s-done{background:var(--info)}
.bar{height:6px;background:var(--line);border-radius:99px;margin:10px 0 6px;overflow:hidden}
.bar>div{height:100%;background:var(--accent)}
.agent{border-top:1px solid var(--line);padding:8px 0;display:grid;grid-template-columns:auto 1fr auto;gap:2px 10px;align-items:center}
.agent .now{grid-column:1/4;font:12px/1.4 ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--mute);
overflow-wrap:anywhere}
ul{margin:6px 0 0;padding-left:18px}li{margin:2px 0}code,pre{font:12px/1.45 ui-monospace,SFMono-Regular,Menlo,monospace}
pre{white-space:pre-wrap;overflow-wrap:anywhere;background:var(--bg);padding:10px;border-radius:8px;margin:8px 0 0}
.k-tool{color:var(--info)}.k-error,.k-retry{color:var(--bad)}.k-end{color:var(--ok)}.k-file{color:var(--mute)}
.warn{color:var(--warn);font-size:13px;margin-top:6px}
"""


def e(x):
    return html.escape(str(x), quote=True)


def page(title, body, refresh):
    return (f"<!doctype html><html lang=en><head><meta charset=utf-8>"
            f"<meta name=viewport content='width=device-width,initial-scale=1'>"
            f"<meta http-equiv=refresh content={int(refresh)}><title>{e(title)}</title>"
            f"<style>{CSS}</style></head><body><main>{body}</main></body></html>")


def project_card(p, now, detailed=False):
    t = p["tasks"]
    pct = int(100 * t["done"] / t["total"]) if t and t.get("total") else 0
    last = f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits yet"
    h = [f"<section class=card><div class=row><h2><a href='/p/{e(p['name'])}'>{e(p['name'])}</a></h2>"
         f"<span class='pill s-{e(p['state'])}'>{e(p['state'])}</span></div>",
         f"<div class=bar><div style='width:{pct}%'></div></div>",
         f"<div class=mute>{e(progress_text(p))} · {p['commit_count']} commits · {e(last)} · "
         f"est. ${p['cost']:.2f} (24h ${p['cost_24h']:.2f})</div>"]
    if not p["docker_ok"]:
        h.append("<div class=warn>Docker isn't reachable from the dashboard, so agent states may be stale.</div>")
    if p["pending_messages"]:
        h.append(f"<div class=warn>{plural(p['pending_messages'], 'message')} from you not handled yet</div>")
    for a in p["agents"]:
        st = a["state"]
        extra = f", {a['errors']} failed" if a["errors"] else ""
        stale = f" · <span class=warn>no output for {e(ago(a['last_activity'], now))}</span>" if a["stale"] else ""
        badge = st + (f" {ago(a['since'], now)}" if st == "running" and a["since"] else "")
        h.append(f"<div class=agent><b>#{a['id']}</b><span>{e(a['role'])} · "
                 f"<span class=mute>{plural(a['sessions'], 'session')}{extra}</span>{stale}</span>"
                 f"<span class='pill s-{e(st)}'>{e(badge)}</span>")
        lines = [] if st == "running" or not a["detail"] else [a["detail"]]
        lines += [x[1] for x in a["last_actions"][-(3 if detailed else 1):]]
        if lines:
            h.append("<div class=now>" + "<br>".join(e(x) for x in lines) +
                     f" · <a href='/log/{e(p['name'])}/{a['id']}'>log</a></div>")
        h.append("</div>")
    if p["locks"]:
        h.append("<div class=mute style='margin-top:8px'>Working on: " +
                 ", ".join(f"<code>{e(l['task'])}</code>" for l in p["locks"]) + "</div>")
    n = 10 if detailed else 3
    if p["commits"]:
        h.append("<ul>" + "".join(
            f"<li><code>{e(c['sha'])}</code> <span class=mute>{e(ago(c['time'], now))} · {e(c['author'])}</span> "
            f"{e(short(c['subject'], 90))}</li>" for c in p["commits"][:n]) + "</ul>")
    if detailed and p["notes_tail"]:
        h.append(f"<h2 style='margin-top:14px'>NOTES.md (end)</h2><pre>{e(p['notes_tail'])}</pre>")
    h.append("</section>")
    return "".join(h)


def html_overview(now):
    projects = [project_info(d, now) for d in project_dirs()]
    body = [f"<header><h1>Agent Lab</h1><span class=mute>updated {time.strftime('%H:%M:%S')}</span></header>"]
    if not projects:
        body.append("<section class=card>No projects yet. Ask the control room to start one.</section>")
    body.extend(project_card(p, now) for p in projects)
    return page("Agent Lab", "".join(body), 20)


def html_project(pdir, now):
    p = project_info(pdir, now)
    body = (f"<header><h1><a href='/'>Agent Lab</a> / {e(p['name'])}</h1>"
            f"<span class=mute>updated {time.strftime('%H:%M:%S')}</span></header>" + project_card(p, now, True))
    return page(f"{p['name']} · Agent Lab", body, 20)


def html_log(pdir, agent):
    adir = pdir / "logs" / f"agent-{agent}"
    lines = log_lines(adir, 200)
    rows = "\n".join(f"<span class=k-{e(k)}>[{e(k)}]</span> {e(t)}" for k, t in lines) or "No sessions yet."
    body = (f"<header><h1><a href='/'>Agent Lab</a> / <a href='/p/{e(pdir.name)}'>{e(pdir.name)}</a> / agent {agent}</h1>"
            f"<span class=mute>last two sessions</span></header><section class=card><pre>{rows}</pre></section>")
    return page(f"agent {agent} · {pdir.name}", body, 10)


class Handler(BaseHTTPRequestHandler):
    server_version = "agent-lab"

    def send(self, code, body, ctype="text/html; charset=utf-8"):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path = urlparse(self.path).path.rstrip("/") or "/"
        now = time.time()
        try:
            if path == "/":
                return self.send(200, html_overview(now))
            if path == "/api/status":
                data = [project_info(d, now) for d in project_dirs()]
                return self.send(200, json.dumps(data, indent=1), "application/json")
            m = re.fullmatch(r"/p/([a-z0-9-]+)", path)
            if m and project_dir(m.group(1)):
                return self.send(200, html_project(project_dir(m.group(1)), now))
            m = re.fullmatch(r"/log/([a-z0-9-]+)/(\d{1,3})", path)
            if m and project_dir(m.group(1)):
                return self.send(200, html_log(project_dir(m.group(1)), int(m.group(2))))
            return self.send(404, page("Not found", "<p>Not found. <a href='/'>Back</a></p>", 600))
        except Exception as exc:  # keep serving; show the error rather than a blank page
            return self.send(500, page("Error", f"<pre>{e(exc)}</pre>", 30))

    def log_message(self, *args):
        pass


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
    if args.bind not in ("127.0.0.1", "localhost", "::1"):
        print(f"warning: dashboard listening on {args.bind}; make sure only your own devices can reach it "
              f"(Tailscale or your LAN), never the open internet.", file=sys.stderr)
    srv = ThreadingHTTPServer((args.bind, args.port), Handler)
    print(f"Agent Lab dashboard on http://{args.bind}:{args.port}/", file=sys.stderr)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass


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
