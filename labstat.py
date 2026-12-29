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
REPO_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$")   # a folder of /work/repos, named as its GitHub repository
REF = "refs/heads/main"  # the shared repo's HEAD is parked on an unused branch (see ./lab)
STALE_SECONDS = 20 * 60  # running, but no log output for this long
BIG_CONTEXT = 120_000    # tokens: a session this large pays several times more per step than a fresh one
# Status files: what a place where agents work says about itself, for the lab to show (README,
# "Status files"). A chat agent's container writes logs/chat/status.json; projects that live
# outside the lab are shown from status/<name>.json, which whoever runs them puts there.
CHAT_RE = re.compile(r"session_[A-Za-z0-9]{8,80}")   # a chat's id in the Claude app
STATUS_DIR = LAB_ROOT / "status"
try:
    STATUS_STALE = max(60, int(os.environ.get("LAB_STATUS_STALE") or 300))  # seconds: older is shown as stale
except ValueError:
    STATUS_STALE = 300


# ---------------------------------------------------------------- helpers

def run(cmd, timeout=10, stdin=None):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, input=stdin, errors="replace")
        return p.returncode, p.stdout
    except (OSError, subprocess.TimeoutExpired):
        return 1, ""


def git(pdir, *args, stdin=None):
    """Git in the project's code repository."""
    rc, out = run(["git", "--git-dir", str(pdir / "upstream.git"), *args], stdin=stdin)
    return out if rc == 0 else ""


def state_repo(pdir):
    """The repository that holds a worker team's bookkeeping (board, locks, notes): the
    project's workspace, or, in a project from before workspaces, the code itself."""
    ws = pdir / "workspace.git"
    return ws if ws.is_dir() else pdir / "upstream.git"


def sgit(pdir, *args):
    rc, out = run(["git", "--git-dir", str(state_repo(pdir)), *args])
    return out if rc == 0 else ""


def code_ref(env):
    """The branch a worker team's code goes to: main, or the one "lab team" was given."""
    b = env.get("BRANCH", "")
    return f"refs/heads/{b}" if re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,39}", b) else REF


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


def auth_info():
    """Which credential new worker agents get, and which ones are stored. Never the values.
    The same rule as auth_mode in ./lab: the chosen mode, else the only credential there is."""
    stored = read_kv(LAB_ROOT / "secrets" / "worker.env")
    have = {"plan": bool(stored.get("CLAUDE_CODE_OAUTH_TOKEN")), "api": bool(stored.get("ANTHROPIC_API_KEY"))}
    try:
        mode = (LAB_ROOT / "secrets" / "worker.mode").read_text().split()[0]
    except (OSError, IndexError):
        mode = ""
    if mode not in have:
        mode = "api" if have["api"] and not have["plan"] else "plan"
    return {"mode": mode, **have}


def tokens(n):
    return f"{n / 1000:.0f}k" if n >= 1000 else str(n)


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


def is_project(p):
    """A project is its folder with project.env. The shared repositories (upstream.git,
    workspace.git) exist only where a worker team works, or worked: a chat agent alone
    has its folder, and tells about it in its status file."""
    try:
        return (p / "project.env").is_file() or (p / "upstream.git").is_dir()
    except OSError:
        return False


def project_dirs():
    if not PROJECTS.is_dir():
        return []
    return sorted(p for p in PROJECTS.iterdir() if NAME_RE.match(p.name) and is_project(p))


def project_dir(name):
    if not NAME_RE.match(name or ""):
        return None
    p = PROJECTS / name
    return p if is_project(p) else None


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


def context_size(ev):
    """Tokens of context sent with one assistant turn of the main conversation, or None."""
    if ev.get("type") != "assistant" or ev.get("parent_tool_use_id"):
        return None
    u = (ev.get("message") or {}).get("usage")
    if not isinstance(u, dict):
        return None
    n = sum(u.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")
            if isinstance(u.get(k), int))
    return n or None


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
                   "--format", '{{.Label "lab.agent"}}\t{{.Names}}\t{{.State}}\t{{.Status}}\t{{.Label "lab.auth"}}\t{{.Label "lab.version"}}'])
    if rc != 0:
        return None  # docker unavailable: don't guess
    agents = {}  # worker agents by number, and the chat agent under "chat"
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) >= 4 and (parts[0].isdigit() or parts[0] == "chat"):
            agents[int(parts[0]) if parts[0].isdigit() else "chat"] = {
                "container": parts[1], "state": parts[2], "status": parts[3], "auth": parts[4] if len(parts) > 4 else "",
                "version": parts[5] if len(parts) > 5 else ""}
    return agents


def idle_containers():
    """Worker containers that are not running (left by finished or stopped projects): list of
    (name, project, state, status). A chat agent's container is never idle: it holds its work."""
    rc, out = run([DOCKER, "ps", "-a", "--filter", "label=lab.project", "--format",
                   '{{.Names}}\t{{.Label "lab.project"}}\t{{.Label "lab.agent"}}\t{{.State}}\t{{.Status}}'])
    if rc != 0:
        return []
    found = []
    for line in out.splitlines():
        p = line.split("\t")
        if len(p) >= 5 and p[2].isdigit() and p[3] != "running":
            found.append((p[0], p[1], p[3], p[4]))
    return found


_lab_version = None


def lab_version():
    """The installed lab's commit, as ./lab marks it on the containers it creates ("" when the
    lab is not a git checkout)."""
    global _lab_version
    if _lab_version is None:
        rc, out = run(["git", "-C", str(LAB_ROOT), "rev-parse", "--short=12", "HEAD"])
        _lab_version = out.strip() if rc == 0 else ""
    return _lab_version


def before_upgrade(container):
    """True when this running container was created by another version of the lab than the one
    installed now: it has the worker image, tools and instructions of back then."""
    c = container or {}
    return bool(c.get("state") == "running" and lab_version() and c.get("version", "") != lab_version())


def session_stats(adir, now):
    stats = {"sessions": 0, "errors": 0, "cost": 0.0, "cost_24h": 0.0, "cost_plan": 0.0, "cost_plan_24h": 0.0,
             "last_end": 0, "recent_fail": 0, "recent_sessions": [], "last_session": None}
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
        # Newer loops also record who paid and how large the context was at the start and at its peak.
        auth = p[8] if len(p) > 8 and p[8] in ("plan", "api") else ""
        ctx = [int(x) if x.isdigit() else 0 for x in p[9:11]] + [0, 0]
        session = {"start": start, "end": end, "failed": failed, "cost": cost, "turns": p[4], "kind": p[6],
                   "timeout": rc == 124, "auth": auth, "context_start": ctx[0], "context_peak": ctx[1]}
        stats["sessions"] += 1
        stats["errors"] += failed
        stats["cost"] += cost
        stats["cost_plan"] += cost if auth == "plan" else 0
        stats["last_session"] = session
        if now - end < 86400:
            stats["cost_24h"] += cost
            stats["cost_plan_24h"] += cost if auth == "plan" else 0
            stats["recent_sessions"].append(session)
        stats["last_end"] = max(stats["last_end"], end)
        results.append(failed)
    for failed in reversed(results):  # consecutive failures at the end
        if not failed:
            break
        stats["recent_fail"] += 1
    stats["recent_sessions"] = stats["recent_sessions"][-200:]
    return stats


def read_state(adir):
    """An agent's state.json as {"state", "detail", "since", "role"}. The agent writes that file,
    so anything can be in it: other shapes and types are dropped."""
    try:
        st = None if (adir / "state.json").is_symlink() else json.loads((adir / "state.json").read_text())
    except (OSError, ValueError):
        st = None
    st = st if isinstance(st, dict) else {}
    since = st.get("since")
    kills = st.get("oom_kills")
    return {"oom_kills": kills if isinstance(kills, int) and not isinstance(kills, bool) and 0 < kills < 10 ** 9 else 0,
            "state": short(st.get("state") or "starting", 30), "detail": short(st.get("detail") or "", 200),
            "since": since if isinstance(since, (int, float)) and not isinstance(since, bool) else None,
            "role": short(st["role"], 30) if isinstance(st.get("role"), str) and st["role"] else ""}


def agent_info(pdir, n, roles, dock, now):
    adir = pdir / "logs" / f"agent-{n}"
    st = read_state(adir)
    logs = sorted(f for f in adir.glob("*.jsonl") if not f.is_symlink())
    latest = logs[-1] if logs else None
    actions, context = [], None
    if latest:
        for ev in events(tail_lines(latest, 128 * 1024)):
            actions.extend(describe(ev))
            context = context_size(ev) or context
    info = {
        "id": n,
        "role": st["role"] or (roles[n - 1] if n - 1 < len(roles) and roles[n - 1] else "builder"),
        "state": st["state"],
        "detail": st["detail"],
        "since": st["since"],
        "oom_kills": st["oom_kills"],   # processes the kernel ended for lack of memory, as of the agent's last change of state
        "last_actions": actions[-5:],
        "last_activity": latest.stat().st_mtime if latest else None,
        "stale": False,
        "context": None,  # tokens of context in the session that is running now
        "auth": "",       # "plan" or "api": the credential this agent's container was started with
        **session_stats(adir, now),
    }
    if dock is not None:
        d = dock.get(n)
        info["container"] = d
        info["auth"] = (d or {}).get("auth", "")
        if not d:
            info["state"] = "missing"
        elif d["state"] != "running":
            info["state"] = "stopped" if d["state"] in ("exited", "created", "dead") else d["state"]
    if info["state"] == "running":
        info["context"] = context
        if info["last_activity"] and now - info["last_activity"] > STALE_SECONDS:
            info["stale"] = True
    return info


def project_tools(pdir):
    """The packages the project's containers get on top of the worker image (./lab tools)."""
    try:
        f = pdir / "tools"
        if f.is_symlink():
            return []
        lines = f.read_text(errors="replace").splitlines()
    except OSError:
        return []
    return sorted({l for l in lines if re.fullmatch(r"[a-z0-9][a-z0-9+.-]{0,63}", l)})


SERVICES = {"sqlserver": 1433}   # the presets of "lab service", and the port each answers on


def project_services(pdir, docker_ok=True):
    """The services the lab runs beside the project's chat agent (./lab service): one
    container each, asked for only in a project that has any."""
    d = pdir / "services"
    try:
        if d.is_symlink():
            return []
        names = sorted(x.name for x in d.iterdir() if x.name in SERVICES and not x.is_symlink() and (x / "enabled").is_file())
    except OSError:
        return []
    found = []
    for s in names:
        info = {"name": s, "address": f"{s}:{SERVICES[s]}", "state": "unknown", "oom": False, "restarts": 0, "memory": 0}
        if docker_ok:
            rc, out = run([DOCKER, "inspect", "-f", "{{.State.Status}}\t{{.State.OOMKilled}}\t{{.RestartCount}}\t{{.HostConfig.Memory}}",
                           f"lab-{pdir.name}-svc-{s}"])
            parts = out.strip().split("\t") if rc == 0 else []
            if len(parts) == 4 and re.fullmatch(r"[a-z]{1,20}", parts[0]):
                info.update(state=parts[0], oom=parts[1] == "true", restarts=int(parts[2]) if parts[2].isdigit() else 0,
                            memory=int(parts[3]) if parts[3].isdigit() else 0)
            else:
                info["state"] = "missing"
        found.append(info)
    return found


def service_text(s, project):
    """One service in a line of ./lab status: its state, and what went wrong with it."""
    if s["state"] == "missing":
        return f"service {s['name']} has no container: ./lab service {project} restart {s['name']} creates it again"
    bits = [f"service {s['name']} {'stopped (' + s['state'] + ')' if s['state'] in ('exited', 'created', 'dead') else s['state']}"]
    if s["oom"]:
        bits.append("killed for using more than its memory")
    if s["restarts"]:
        bits.append(f"started again {s['restarts']} time{'' if s['restarts'] == 1 else 's'} after it ended by itself")
    if s["state"] != "running" and s["state"] != "unknown":
        bits.append(f"./lab service {project} restart {s['name']}")
    else:
        bits.append(s["address"] + (f", up to {s['memory'] / 2 ** 30:.0f} GB" if s["memory"] else ""))
    return " · ".join(bits)


def own_chats(pdir):
    """How many chats at once the project was given (./lab limits --chats), or ""."""
    try:
        return (pdir / "control" / "CHATS").read_text()[:9].strip()
    except (OSError, ValueError):
        return ""


def project_limits(env, chats=""):
    """The project's own limits per agent container (./lab limits), as text, or ""."""
    cpus, mem = env.get("CPUS", ""), env.get("MEMORY", "")
    bits = []
    if cpus == "all":
        bits.append("all cores")
    elif re.fullmatch(r"[0-9]+(\.[0-9]+)?", cpus):
        bits.append(f"up to {cpus} cores")
    if re.fullmatch(r"[1-9][0-9]*[mg]", mem):
        bits.append(f"{mem[:-1]} {'GB' if mem.endswith('g') else 'MB'} of memory")
    swap = env.get("SWAP", "")
    if swap == "none":
        bits.append("no swap")
    elif swap == "auto":
        bits.append("the machine's swap")
    elif re.fullmatch(r"[1-9][0-9]*[mg]", swap):
        bits.append(f"{swap[:-1]} {'GB' if swap.endswith('g') else 'MB'} of swap")
    if re.fullmatch(r"[1-9][0-9]?", chats):
        bits.append(f"{chats} chat{'' if chats == '1' else 's'} at once")
    return ", ".join(bits)


def project_files(pdir):
    """Names of the documents in the project's /files folder (./lab files), at most 50."""
    d = pdir / "files"
    try:
        if d.is_symlink():
            return []
        return sorted(f.name for f in d.iterdir() if not f.name.startswith(".") and not f.is_symlink())[:50]
    except OSError:
        return []


def chat_info(pdir, env, dock, now):
    """The project's chat agent (./lab chat), or None when it has none."""
    d = (dock or {}).get("chat")
    if not d and not env.get("CHAT_MODEL"):
        return None
    cdir = pdir / "logs" / "chat"
    st = read_state(cdir)
    info = {"state": st["state"], "detail": st["detail"], "since": st["since"],
            "model": env.get("CHAT_MODEL", ""), "sessions": None, "last_activity": None}
    if dock is not None:
        # "stopped" is two different things: a container that "./lab chat" starts again as it
        # is, or none at all, where "./lab chat" creates one. The agent's own detail is stale then.
        info["container"] = d
        if not d:
            info["state"], info["detail"] = "stopped", "no container: ./lab chat creates one"
        elif d["state"] != "running":
            info["state"] = "stopped" if d["state"] in ("exited", "created", "dead") else d["state"]
            if info["state"] == "stopped":
                info["detail"] = f"container stopped, {d['status'] or d['state']}: ./lab chat starts it again"
    if info["state"] == "needs-login":
        # One command signs in and brings every chat agent back; a container from before it
        # still names the sign-in of its own project.
        info["detail"] = "the claude.ai login ended: ./lab chat-login --all brings every chat agent back"
    if info["state"] == "running":
        # Remote Control keeps redrawing "Capacity: 1/4": the sessions open in the Claude app.
        found = re.findall(r"Capacity: (\d+)/\d+", "\n".join(tail_lines(cdir / "remote-control.log", 16 * 1024)))
        info["sessions"] = int(found[-1]) if found else None
    info["open_sessions"] = []
    sdir = cdir / "sessions"
    try:
        if not sdir.is_symlink():
            for f in sorted(sdir.glob("*.title")):
                if f.is_symlink():
                    continue
                sid = f.name[:-6]
                url = ""
                u = sdir / (sid + ".url")
                if u.is_file() and not u.is_symlink():
                    url = u.read_text(errors="replace").strip()[:200]
                info["open_sessions"].append({"id": sid, "title": f.read_text(errors="replace").strip()[:100], "url": url})
    except OSError:
        pass
    # Every session writes its transcript in the agent's home as it goes.
    tdir = pdir / "chat-home" / ".claude" / "projects"
    try:
        if not any(x.is_symlink() for x in (tdir, tdir.parent, tdir.parent.parent)):
            times = [f.lstat().st_mtime for f in tdir.glob("*/*.jsonl") if not f.is_symlink() and not f.parent.is_symlink()]
            info["last_activity"] = max(times) if times else None
    except OSError:
        pass
    return info


def read_status(path, now):
    """A status file, checked field by field: whoever wrote it is not trusted with more than
    text to show. None when there is no usable file. Never an error: an old file is "stale"."""
    path = Path(path)
    try:
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 256 * 1024:
            return None
        mtime = path.stat().st_mtime
        raw = json.loads(path.read_text(errors="replace"))
    except (OSError, ValueError):
        return None
    if not isinstance(raw, dict) or raw.get("format") != 1:
        return None

    def num(v, top=10 ** 12):
        return v if isinstance(v, int) and not isinstance(v, bool) and 0 <= v <= top else None

    def text(v, n):
        return short(v, n) if isinstance(v, str) else ""

    def commit_list(v):
        out = []
        for c in v if isinstance(v, list) else []:
            if isinstance(c, dict) and num(c.get("time")) is not None and re.fullmatch(r"[0-9a-f]{4,40}", str(c.get("sha"))):
                out.append({"sha": c["sha"][:12], "time": c["time"], "author": text(c.get("author"), 60),
                            "subject": text(c.get("subject"), 200)})
        return sorted(out, key=lambda c: -c["time"])[:10]

    written = num(raw.get("written")) or int(mtime)
    commits = commit_list(raw.get("commits"))
    # The project's further repositories ("lab repo"): each told like the code's, by its folder's name.
    repos = []
    for r in (raw.get("repos") if isinstance(raw.get("repos"), list) else [])[:20]:
        if isinstance(r, dict) and isinstance(r.get("name"), str) and REPO_RE.match(r["name"]):
            repos.append({"name": r["name"], "branch": text(r.get("branch"), 60), "commit_count": num(r.get("commit_count")),
                          "unpushed": num(r.get("unpushed")), "dirty": num(r.get("dirty")), "commits": commit_list(r.get("commits"))})
    agents = [{"role": text(a.get("role"), 40) or "agent", "task": text(a.get("task"), 100)}
              for a in (raw.get("agents") if isinstance(raw.get("agents"), list) else [])[:30] if isinstance(a, dict)]
    # The chats open there, each with the subagents it started. None: not told, which is not "none open".
    chats = None
    if isinstance(raw.get("chats"), list):
        chats = []
        for c in raw["chats"][:20]:
            if not isinstance(c, dict):
                continue
            subs = [{"role": text(a.get("role"), 40) or "agent", "task": text(a.get("task"), 100), "finished": a.get("finished") is True,
                     "started": num(a.get("started")), "moved": num(a.get("moved"))}
                    for a in (c.get("agents") if isinstance(c.get("agents"), list) else [])[:30] if isinstance(a, dict)]
            link = c.get("link") if isinstance(c.get("link"), str) and CHAT_RE.fullmatch(c["link"]) else ""
            chats.append({"id": re.sub(r"[^0-9a-zA-Z-]", "", text(c.get("id"), 40)), "title": text(c.get("title"), 100),
                          "state": c["state"] if c.get("state") in ("busy", "idle", "waiting") else "",
                          "started": num(c.get("started")), "since": num(c.get("since")), "active": num(c.get("active")),
                          "url": "https://claude.ai/code/" + link if link else "", "agents": subs})
    name = raw.get("name") if isinstance(raw.get("name"), str) and NAME_RE.match(raw["name"]) else ""
    # The project's start script, as the container's last start ran it: one of four words, two numbers.
    hook = raw.get("on_start")
    if isinstance(hook, dict) and hook.get("state") in ("running", "ok", "failed", "timeout") and num(hook.get("at")) is not None:
        hook = {"state": hook["state"], "at": hook["at"], "code": num(hook.get("code"), 255), "seconds": num(hook.get("seconds"), 10 ** 6)}
    else:
        hook = None
    age = max(0, int(now - written))
    return {"name": name, "written": written, "age": age, "stale": age > STATUS_STALE,
            "headline": text(raw.get("headline"), 200), "sessions": num(raw.get("sessions"), 1000),
            "commits": commits, "commit_count": num(raw.get("commit_count")), "branch": text(raw.get("branch"), 60),
            "unpushed": num(raw.get("unpushed")), "dirty": num(raw.get("dirty")), "agents": agents, "chats": chats, "repos": repos,
            "oom_kills": num(raw.get("oom_kills")), "oom_at": num(raw.get("oom_at")), "on_start": hook,
            "steering_bytes": num(raw.get("steering_bytes"), 10 ** 8), "state_lines": num(raw.get("state_lines"), 10 ** 6)}


# Past these, a project's steering files hold more than what is open and true in every
# session: every session of the agent reads them, and old lines in them mislead it.
STEERING_MAX = 12000   # bytes of the workspace's CLAUDE.md, rules without paths and memory index
STATE_MAX = 40         # lines of .planning/STATE.md (the workspace's template says under 20)


def steering_text(st):
    """What to say when a chat agent's steering files have grown, or ''."""
    bits = []
    if (st.get("steering_bytes") or 0) > STEERING_MAX:
        bits.append(f"reads {st['steering_bytes'] // 1000} KB of its own instructions at each start")
    if (st.get("state_lines") or 0) > STATE_MAX:
        bits.append(f"state file of {st['state_lines']} lines")
    return ", ".join(bits)


def repo_text(r, now):
    """One repository of a status file in a line: where it stands, and what is not safe yet."""
    bits = [r["branch"] or "no branch"]
    if r["commit_count"] is not None:
        bits.append(plural(r["commit_count"], "commit"))
    if r["commits"]:
        bits.append(f"last {ago(r['commits'][0]['time'], now)} ago")
    if r["unpushed"]:
        bits.append(f"{r['unpushed']} not pushed")
    if r["dirty"]:
        bits.append(f"{plural(r['dirty'], 'file')} not committed")
    return " · ".join(bits)


def code_repo(st):
    """The code's repository of a status file, in the shape of one of its further repositories."""
    return {"name": "repo", "branch": st["branch"], "commit_count": st["commit_count"], "commits": st["commits"],
            "unpushed": st["unpushed"], "dirty": st["dirty"]}


def repo_lines(st, now):
    """The lines ./lab status gives a project with more than one repository."""
    if not st or not st["repos"]:
        return []
    width = max(len("repos/" + r["name"]) for r in st["repos"])
    out = [f"  {'repo':<{width}}  {repo_text(code_repo(st), now)}"]
    for r in st["repos"]:
        out.append(f"  {'repos/' + r['name']:<{width}}  {repo_text(r, now)}")
        if r["commits"]:
            out.append(f"  {'':<{width}}  {r['commits'][0]['sha']} {short(r['commits'][0]['subject'], 70)}")
    return out


def memory_warning(who, kills, at, project, now):
    """The line of ./lab status for processes the kernel ended because memory ran out: in
    the container (its limit) or on the whole machine. Their work is lost, so it stands out."""
    when = f", the last one {ago(at, now)} ago" if at and at <= now else ""
    return (f"  WARNING memory: {kills} process{' of ' + who + ' was' if kills == 1 else 'es of ' + who + ' were'} killed for lack of"
            f" memory since its container started{when}. What they were doing is lost. ./lab limits {project} shows its memory"
            f" and swap, ./lab swap the machine's")


ON_START = "/work/.claude/scripts/on-start"   # the project's start script, in its chat container
ON_START_SLOW = 900                           # a script still "running" after this long never ended


def on_start_text(st, now):
    """The project's start script in a few words, for the chat agent's line. Empty when it
    has none, or when the warning below says it."""
    h = (st or {}).get("on_start")
    if not h or on_start_warning(st, "", now):
        return ""
    when = f" {ago(h['at'], now)} ago" if h["at"] <= now else ""
    return "start script running" if h["state"] == "running" else f"start script ran{when}"


def on_start_warning(st, project, now):
    """The line of ./lab status for a start script that failed, was ended for taking too
    long, or never came back. Empty otherwise."""
    h = (st or {}).get("on_start")
    if not h:
        return ""
    when = f" {ago(h['at'], now)} ago" if h["at"] <= now else ""
    if h["state"] == "failed":
        what = "failed" + (f" (exit {h['code']})" if h["code"] is not None else "")
    elif h["state"] == "timeout":
        what = "took too long and was ended"
    elif h["state"] == "running" and now - h["at"] > ON_START_SLOW:
        what = "did not finish"
    else:
        return ""
    return (f"  WARNING start script: {ON_START} of {project} {what} when its container started{when}. What it should have"
            f" started may not be running. Its output is /logs/on-start.log in the container: ./lab ask {project} to look and to run it again")


def status_text(st, now, kills=True):
    """What a status file adds to a line of ./lab status. kills=False where the caller gives
    processes killed for memory a line of their own."""
    bits = []
    if st["agents"]:
        roles = {}
        for a in st["agents"]:
            roles[a["role"]] = roles.get(a["role"], 0) + 1
        bits.append(f"{plural(len(st['agents']), 'subagent')} at work ("
                    + ", ".join(r if n == 1 else f"{n} {r}" for r, n in sorted(roles.items())) + ")")
    if st["unpushed"]:
        bits.append(f"{plural(st['unpushed'], 'commit')} not pushed")
    behind = [r["name"] for r in st["repos"] if r["unpushed"]]
    if behind:
        bits.append("not pushed in " + ", ".join(behind))
    if kills and st.get("oom_kills"):
        bits.append(f"{plural(st['oom_kills'], 'process')} killed for memory since its container started".replace("processs", "processes"))
    heavy = steering_text(st)
    if heavy:
        bits.append(heavy)
    if st["stale"]:
        bits.append(f"as of {ago(st['written'], now)} ago (stale)")
    return " · ".join(bits)


def outside_dirs():
    """Names of the projects outside the lab that have a status file here, sorted."""
    try:
        if STATUS_DIR.is_symlink() or not STATUS_DIR.is_dir():
            return []
        return sorted(f.stem for f in STATUS_DIR.glob("*.json")
                      if NAME_RE.match(f.stem) and not is_project(PROJECTS / f.stem))
    except OSError:
        return []


def outside_info(name, now=None):
    """A project that lives outside the lab, as far as its status file tells: read-only.
    It has the keys of project_info, so that whatever lists projects can list it."""
    now = now or time.time()
    if name not in outside_dirs():
        return None
    st = read_status(STATUS_DIR / f"{name}.json", now)
    if not st:
        return None
    return {
        "name": name, "state": "outside", "outside": st, "headline": st["headline"],
        "done": False, "paused": False, "bootstrapped": False, "tasks": None,
        "commits": st["commits"], "commit_count": st["commit_count"] if st["commit_count"] is not None else len(st["commits"]),
        "locks": [], "pending_messages": 0, "notes_tail": "", "agents": [], "workers": 0, "chat": None,
        "tools": [], "files": [], "services": [], "limits": "", "docker_ok": True, "cost": 0, "cost_24h": 0, "cost_plan": 0, "cost_plan_24h": 0,
        "auth": auth_info(), "model": "", "branch": st["branch"] or "main", "workspace": False, "created": None,
        "history": [], "tasks_per_hour": None, "eta_seconds": None, "messages": [],
        "activity": [{"time": c["time"], "author": c["author"]} for c in st["commits"] if now - c["time"] < 86400],
    }


def outside_infos(now=None):
    return [p for p in (outside_info(n, now) for n in outside_dirs()) if p]


def outside_text(p, now):
    st = p["outside"]
    last = f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits told"
    head = f"□ {p['name']} [outside the lab] "
    head += f"{plural(st['sessions'], 'session')} open · " if st["sessions"] is not None else ""
    head += f"{last} · " + (f"as of {ago(st['written'], now)} ago (stale)" if st["stale"] else f"told {ago(st['written'], now)} ago")
    out = [head]
    if st["headline"]:
        out.append(f"  {st['headline']}")
    extra = status_text({**st, "stale": False}, now)
    if extra:
        out.append(f"  {extra}")
    out += repo_lines(st, now)
    for c in p["commits"][:3]:
        out.append(f"  {c['sha']} {ago(c['time'], now):>6} {c['author']}: {short(c['subject'], 70)}")
    return out


def pending_messages(notes):
    m = re.search(r"^## Messages from the human\s*$(.*?)(?=^## |\Z)", notes, re.M | re.S)
    if not m:
        return 0
    body = m.group(1)
    handled = len(re.findall(r"handled by agent\s*\d+", body, re.I))
    return max(0, len(re.findall(r"^### ", body, re.M)) - handled)


def notes_line_times(pdir):
    """{line number: commit time} of NOTES.md on REF, from git blame: the time git recorded,
    not text an agent wrote."""
    out = sgit(pdir, "blame", "--line-porcelain", REF, "--", "NOTES.md")
    times, n, cur = {}, 0, None
    for line in out.splitlines():
        if line.startswith("\t"):
            n += 1
            times[n] = cur
        elif line.startswith("committer-time "):
            try:
                cur = int(line.split()[1])
            except ValueError:
                cur = None
    return times


def human_messages(notes, times=None):
    """The human's messages in NOTES.md, oldest first: [{"when", "text", "handled"}].
    "when" is the git commit time of the heading line when `times` (notes_line_times) is
    given; the heading's own text is never shown as a time."""
    m = re.search(r"^## Messages from the human\s*$(.*?)(?=^## |\Z)", notes, re.M | re.S)
    out = []
    pos = m.start(1) if m else 0
    for block in re.split(r"^(?=### )", m.group(1) if m else "", flags=re.M):
        start, pos = pos, pos + len(block)
        if not block.startswith("### "):
            continue
        head, _, text = block[4:].partition("\n")
        ts = (times or {}).get(notes.count("\n", 0, start) + 1)
        when = time.strftime("%Y-%m-%d %H:%M UTC", time.gmtime(ts)) if ts else ""
        out.append({"when": when, "text": short(text, 600),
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


def cat_blobs(pdir, shas):
    """The contents of blobs, in order, read with a single git process."""
    try:
        out = subprocess.run(["git", "--git-dir", str(state_repo(pdir)), "cat-file", "--batch"],
                             input=("\n".join(shas) + "\n").encode(), capture_output=True, timeout=20).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    texts, pos = [], 0
    for sha in shas:  # each answer is "<sha> blob <size>\n<content>\n"
        end = out.find(b"\n", pos)
        head = out[pos:end].split() if end != -1 else []
        if len(head) != 3 or head[0].decode() != sha or not head[2].isdigit():
            break
        size = int(head[2])
        texts.append(out[end + 1:end + 1 + size].decode("utf-8", "replace"))
        pos = end + 1 + size + 1
    return texts


_BLOBS = {}  # blob sha -> the task in that file, or None when it isn't one: a blob never changes
TASK_FILE_MAX = 64 * 1024


def tasks_at(pdir, rev):
    """The tasks at a revision: one file per task in tasks/, or the tasks.json of older projects.
    None when there is no task list. Raises ValueError when tasks.json isn't JSON."""
    files = {}
    for line in sgit(pdir, "ls-tree", "-l", rev, "tasks/").splitlines():
        meta, _, path = line.partition("\t")
        m = meta.split()
        if len(m) == 4 and m[1] == "blob" and path.endswith(".json") and m[3].isdigit() and int(m[3]) <= TASK_FILE_MAX:
            files[path] = m[2]
    if not files:
        raw = sgit(pdir, "show", f"{rev}:tasks.json")
        return task_items(raw) if raw else None
    files = dict(sorted(files.items())[:500])
    missing = sorted({sha for sha in files.values() if sha not in _BLOBS})
    if missing:
        if len(_BLOBS) > 50000:
            _BLOBS.clear()
        for sha, text in zip(missing, cat_blobs(pdir, missing)):
            try:
                t = json.loads(text)
                _BLOBS[sha] = t if isinstance(t, dict) else None
            except ValueError:
                _BLOBS[sha] = None
    items = []
    for path, sha in files.items():
        stem = Path(path).stem
        t = _BLOBS.get(sha)
        # The file name is the task's id: the lock in current_tasks/ carries the same name.
        items.append({**t, "id": stem} if t else {"id": stem, "title": "this task file is not valid JSON", "status": "todo"})
    return items


_HISTORY = {}  # (project dir, commit sha) -> (done, total): a commit never changes


def task_history(pdir, limit=120):
    """Tasks done and total after each commit that touched the task list, oldest first."""
    out = []
    for line in sgit(pdir, "log", "-n", str(limit), "--format=%H%x09%ct", REF, "--", "tasks.json", "tasks").splitlines():
        sha, _, ct = line.partition("\t")
        if not ct.isdigit():
            continue
        key = (str(pdir), sha)
        if key not in _HISTORY:
            try:
                items = tasks_at(pdir, sha) or []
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
    code = code_ref(env)
    for line in git(pdir, "log", "-n", "10", "--format=%h%x09%ct%x09%an%x09%s", code).splitlines():
        p = line.split("\t", 3)
        if len(p) == 4 and p[1].isdigit():
            commits.append({"sha": p[0], "time": int(p[1]), "author": p[2], "subject": p[3]})
    count = git(pdir, "rev-list", "--count", code).strip()

    def exists(path):
        return bool(sgit(pdir, "ls-tree", "--name-only", REF, path).strip())

    locks = []
    for path in sgit(pdir, "ls-tree", "--name-only", REF, "current_tasks/").splitlines():
        if path.endswith(".gitkeep"):
            continue
        first = sgit(pdir, "show", f"{REF}:{path}").strip().splitlines()
        locks.append({"task": Path(path).stem, "info": short(first[0] if first else "", 100)})

    tasks = None
    try:
        items = tasks_at(pdir, REF)
    except ValueError:
        items, tasks = None, {"error": "tasks.json is not valid JSON"}
    if items is not None:
        held = {l["task"]: l["info"] for l in locks}
        tasks = {"done": sum(map(is_done, items)), "total": len(items), "items": [
            {"id": short(t.get("id", "?"), 60), "title": short(t.get("title", ""), 160),
             "priority": t.get("priority") if isinstance(t.get("priority"), int) else None,
             "status": "done" if is_done(t) else "doing" if str(t.get("id")) in held else "todo",
             "lock": held.get(str(t.get("id")), ""), "notes": short(t.get("notes", ""), 300)}
            for t in items[:500]]}

    notes = sgit(pdir, "show", f"{REF}:NOTES.md")
    dock = docker_agents(name)
    try:
        n_agents = int(env.get("AGENTS", "0") or 0)
    except ValueError:
        n_agents = 0
    ids = set(range(1, n_agents + 1)) | {n for n in dock or {} if n != "chat"}
    agents = [agent_info(pdir, n, roles, dock, now) for n in sorted(ids)]
    chat = chat_info(pdir, env, dock, now)
    # A chat agent's code may live on GitHub and no longer pass through the repository here:
    # what its container tells about its own clone counts when it is the newer account.
    status = read_status(pdir / "logs" / "chat" / "status.json", now) if chat else None
    if chat:
        chat["status"] = status
        if status and status["chats"] is not None and not status["stale"] and chat["state"] == "running":
            chat["sessions"] = len(status["chats"])   # counted by process, not read off a screen
    told = bool(status and status["commits"] and (not commits or status["commits"][0]["time"] >= commits[0]["time"]))
    if told:
        commits = status["commits"]
        count = str(status["commit_count"] if status["commit_count"] is not None else len(commits))
        if status["branch"]:
            code = "refs/heads/" + status["branch"]

    extra = {}
    if rich:
        history = task_history(pdir)
        rate, eta = pace(history, now) if tasks and tasks.get("total") else (None, None)
        activity = []
        for line in ([] if told else git(pdir, "log", "-n", "2000", f"--since={int(now - 86400)}", "--format=%ct%x09%an", code).splitlines()):
            ct, _, author = line.partition("\t")
            if ct.isdigit():
                activity.append({"time": int(ct), "author": author})
        if told:
            activity = [{"time": c["time"], "author": c["author"]} for c in commits if now - c["time"] < 86400]
        extra = {"history": history, "tasks_per_hour": rate, "eta_seconds": eta, "activity": activity,
                 "messages": human_messages(notes, notes_line_times(pdir))}

    finished = exists("DONE.md")
    paused = (pdir / "control" / "PAUSE").exists()
    running = [a for a in agents if a["state"] not in ("stopped", "missing")]
    if finished:
        state = "done"
    elif paused:
        state = "paused"
    elif not running:
        # No worker team at work. The human may still be talking to the project's chat agent.
        state = "chat" if chat and chat["state"] not in ("stopped", "paused") else "stopped"
    elif (all(a["state"] in ("backoff", "error", "waiting") for a in running)
          and any(a["state"] in ("backoff", "error") for a in running)):
        state = "stuck"  # failing, or waiting on an agent that's failing
    else:
        state = "running"

    return {
        "name": name,
        "state": state,
        "outside": None,
        "headline": status["headline"] if status else "",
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
        "workers": n_agents,
        "chat": chat,
        "tools": project_tools(pdir),
        "services": project_services(pdir, dock is not None),
        "limits": project_limits(env, own_chats(pdir)),
        "files": project_files(pdir),
        "docker_ok": dock is not None,
        # Claude Code's estimates at API prices. The plan part is usage of the subscription, not a bill.
        "cost": sum(a["cost"] for a in agents),
        "cost_24h": sum(a["cost_24h"] for a in agents),
        "cost_plan": sum(a["cost_plan"] for a in agents),
        "cost_plan_24h": sum(a["cost_plan_24h"] for a in agents),
        "auth": auth_info(),
        "model": env.get("MODEL", ""),
        "branch": code[len("refs/heads/"):],
        "workspace": (pdir / "workspace.git").is_dir(),
        "created": int(env["CREATED"]) if env.get("CREATED", "").isdigit() else None,
        **extra,
    }


def progress_text(p):
    t = p["tasks"]
    if t and "total" in t:
        return f"tasks {t['done']}/{t['total']}"
    if t and "error" in t:
        return t["error"]
    if not p["bootstrapped"]:
        return "bootstrapping" if p["workers"] or not p["chat"] else "chat only, no worker team"
    return "no task list yet"


def cost_text(p):
    """The cost line of a project. Sessions run on the plan are usage of the subscription, not a bill."""
    text = f"est. ${p['cost']:.2f} (24h ${p['cost_24h']:.2f})"
    if p["cost_plan"] > 0 and p["cost_plan"] >= p["cost"] - 0.005:
        return text + ", all plan usage at API prices, not a bill"
    if p["cost_plan"] > 0:
        return text + f", ${p['cost_plan']:.2f} of it plan usage at API prices, not a bill"
    return text


def auth_text(auth):
    names = {"plan": "plan token", "api": "API key"}
    stored = " · ".join(f"{names[k]} {'stored' if auth[k] else 'missing'}" for k in names)
    if not auth[auth["mode"]]:
        return f"workers: no {names[auth['mode']]} stored, they cannot start (./lab auth status) · {stored}"
    what = {"plan": "your Claude plan (their costs are API-equivalent estimates, not a bill)",
            "api": "the API key (pay as you go)"}[auth["mode"]]
    return f"workers use {what} · {stored}"


def other_credential(a, p):
    """True when this agent's container was not started with the credential that is now the chosen one.
    A container from before billing modes carries no mark: it holds whatever was stored back then."""
    live = (a.get("container") or {}).get("state") == "running"
    return bool(live and a["auth"] != p["auth"]["mode"])


def session_text(s):
    """One finished session in a few words: turns and how far its context grew."""
    text = f"{s['turns']} turns"
    if s["context_peak"]:
        text += f", context {tokens(s['context_start'])}→{tokens(s['context_peak'])}"
    return text


def chat_text(c, now):
    bits = [c["state"] + (f" ({c['detail']})" if c["detail"] and c["state"] != "running" else "")]
    if c["sessions"] is not None:
        bits.append(f"{plural(c['sessions'], 'session')} open in the Claude app")
    if c["last_activity"]:
        bits.append(f"last active {ago(c['last_activity'], now)} ago")
    if c["model"]:
        bits.append(c["model"])
    if c.get("status") and status_text(c["status"], now, kills=False):
        bits.append(status_text(c["status"], now, kills=False))
    if c["state"] != "stopped" and on_start_text(c.get("status"), now):
        bits.append(on_start_text(c.get("status"), now))
    return " · ".join(bits)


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
    out = [auth_text(projects[0]["auth"]), ""]
    for p in projects:
        if p.get("outside"):
            out += outside_text(p, now) + [""]
            continue
        last = f"last commit {ago(p['commits'][0]['time'], now)} ago" if p["commits"] else "no commits"
        out.append(f"■ {p['name']} [{p['state']}] {progress_text(p)} · {p['commit_count']} commits{'' if p['branch'] == 'main' else ' on ' + p['branch']} · {last}"
                   f" · {cost_text(p)}")
        if not p["docker_ok"]:
            out.append("  (docker not reachable: agent states may be out of date)")
        if p.get("headline"):
            out.append(f"  {p['headline']}")
        if p["pending_messages"]:
            out.append(f"  {plural(p['pending_messages'], 'message')} from you not handled yet")
        old_workers = 0
        for a in p["agents"]:
            line = f"  agent {a['id']} {a['role']:<8} {agent_state_text(a, now)} · {plural(a['sessions'], 'session')}"
            if a["errors"]:
                line += f", {a['errors']} failed"
            if a["stale"]:
                line += f" · no output for {ago(a['last_activity'], now)}"
            if a["context"]:
                line += f" · context {tokens(a['context'])} now"
            elif a["last_session"]:
                line += f" · last: {session_text(a['last_session'])}"
            if other_credential(a, p):
                line += f" · still on {a['auth'] or 'its earlier credential'} until restarted"
            if before_upgrade(a.get("container")):
                old_workers += 1
            out.append(line)
            if a["state"] == "running" and a["last_actions"]:
                out.append(f"      now: {a['last_actions'][-1][1]}")
        for a in p["agents"]:
            if a.get("oom_kills") and a["state"] not in ("stopped", "missing"):
                out.append(memory_warning(f"agent {a['id']}", a["oom_kills"], None, p["name"], now))
        if old_workers:
            out.append(f"  {plural(old_workers, 'agent')} started before the last upgrade: on the current version after"
                       f" ./lab stop {p['name']} and ./lab start {p['name']}")
        if p["chat"]:
            out.append(f"  chat agent {chat_text(p['chat'], now)}")
            out += repo_lines(p["chat"].get("status"), now)
            cst = p["chat"].get("status") or {}
            if cst.get("oom_kills") and p["chat"]["state"] != "stopped":
                out.append(memory_warning("the chat agent", cst["oom_kills"], cst.get("oom_at"), p["name"], now))
            if p["chat"]["state"] != "stopped" and on_start_warning(cst, p["name"], now):
                out.append(on_start_warning(cst, p["name"], now))
            for s in p["chat"].get("open_sessions") or []:
                out.append(f"    session {s['id']} \"{s['title']}\" {s['url']}".rstrip()
                           + f"  (close: ./lab chat-close {p['name']} {s['id']})")
            if before_upgrade(p["chat"].get("container")):
                out.append(f"      started before the last upgrade: it gets the current image and instructions when"
                           f" recreated (./lab chat-stop {p['name']}, then ./lab chat {p['name']})")
            if p["name"] == LAB_ROOT.name:
                # The Claude app files the control room under its folder's name, which is this project's.
                out.append(f"      in the Claude app: this agent's sessions are titled \"{p['name']}...\" (environment"
                           f" {p['name']}:repo); the control room's are titled \"Control room\" or \"control-room-...\"")
        for s in p.get("services") or []:
            out.append("  " + service_text(s, p["name"]))
            if s["oom"]:
                out.append(f"  WARNING memory: the service {s['name']} was killed for using more than its memory"
                           + (f" ({s['memory'] / 2 ** 30:.0f} GB)" if s["memory"] else "") + ": what it had not written to disk is lost."
                           " A service has a fixed size and never swaps")
        if p.get("limits"):
            out.append(f"  limits of its own, per agent container: {p['limits']}")
        if p["tools"]:
            out.append("  tools: " + ", ".join(p["tools"]))
        if p["files"]:
            out.append("  files: " + short(", ".join(p["files"]), 100))
        if p["locks"]:
            out.append("  working on: " + ", ".join(l["task"] for l in p["locks"]))
        for c in p["commits"][:3]:
            out.append(f"  {c['sha']} {ago(c['time'], now):>6} {c['author']}: {short(c['subject'], 70)}")
        out.append("")
    return "\n".join(out).rstrip()


# ---------------------------------------------------------------- commands

def cmd_status(args):
    import labchat   # which imports this module
    now = time.time()
    if args.project:
        pdir = project_dir(args.project)
        outside = None if pdir else outside_info(args.project, now)
        if not pdir and not outside:
            sys.exit(f"no such project: {args.project}")
        projects = [outside or labchat.fill(project_info(pdir, now), now)]
    else:
        projects = [labchat.fill(project_info(d, now), now) for d in project_dirs()] + outside_infos(now)
    if args.json:
        print(json.dumps(projects, indent=1))
        return
    text = render_text(projects, now)
    if not args.project:
        import lablogin
        for l in lablogin.logins(now):
            if l["state"] in ("soon", "anyday", "ended"):
                text += f"\n\nWARNING login: {l['what']} {lablogin.text(l)}. Sign in again on the dashboard, under \"logins\""
    idle = idle_containers()
    if idle:
        text += f"\n\nidle containers ({len(idle)}; ./lab prune removes them):\n" + "\n".join(
            f"  {n} [{proj}] {status}" for n, proj, _state, status in idle)
    print(text)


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
        elif p["state"] in ("stopped", "chat"):
            reason, code = "STOPPED: no worker agents are running.", 3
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


def cmd_read_file(args):
    """Internal: print the start of a file that an agent may have written, for ./lab. Neither the
    folder nor the file may be a link, the file must be a regular one, and control characters go."""
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        dfd = os.open(args.dir, flags | os.O_DIRECTORY)
        try:
            fd = os.open(args.name, flags, dir_fd=dfd)
        finally:
            os.close(dfd)
        with os.fdopen(fd, "rb") as f:
            import stat
            if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
                sys.exit(1)
            data = f.read(args.max)
    except OSError:
        sys.exit(1)
    text = data.decode("utf-8", "replace")
    print("".join(c for c in text if c in "\n\t" or (c >= " " and c != "\x7f")).rstrip("\n"))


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
    s = sub.add_parser("_read-file")
    s.add_argument("dir")
    s.add_argument("name")
    s.add_argument("max", type=int)
    s.set_defaults(fn=cmd_read_file)
    s = sub.add_parser("_insert-message")
    s.add_argument("notes")
    s.add_argument("message")
    s.set_defaults(fn=cmd_insert_message)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
