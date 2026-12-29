#!/usr/bin/env python3
"""labchat: the chats on the dashboard, to read: what was said, each tool call with its
result, code changes as diffs, and the subagents. labdash.py serves the pages.

  python3 labchat.py sign-in | devices | sign-out     (./lab dashboard sign-in ...)

Standard library only, and nothing here changes a chat. Claude Code writes every session as
it goes to <home>/.claude/projects/<folder>/<session>.jsonl, and its subagents to
<session>/subagents/agent-<id>.jsonl. A chat agent's home is projects/<name>/chat-home on
this machine, so no container has to help. The agent writes there too: files are opened
without following a link anywhere on the way, and every field may be missing or odd.

What was said in a chat can hold keys, so two things guard it: only a signed-in device gets
these pages (the second half of this file), and "mask" hides what looks like a secret in
every text that leaves here. The second is a guess and never a reason to drop the first.
"""
import calendar
import contextlib
import difflib
import hashlib
import hmac
import html
import json
import os
import re
import secrets as rnd
import stat
import sys
import threading
import time
from collections import OrderedDict
from pathlib import Path

import lablogin
import labstat
from labstat import LAB_ROOT, plural, short

SERVER = "_server"                 # the place of this machine's own sessions (the control room): no project can have this name
SLUG_RE = re.compile(r"[A-Za-z0-9._-]{1,255}")
SID_RE = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
AGENT_RE = re.compile(r"[A-Za-z0-9_-]{1,80}")
MAX_FILE = 512 << 20               # a larger transcript is not read
MAX_ROW = 32 << 20                 # nor a longer line in one
PAGE = 100                         # a page starts at a multiple of this many entries and shows up to twice as many
LISTED = 100                       # chats in a project's list
EVENT_CHARS, WHOLE_CHARS = 3000, 1_000_000     # of a tool's input or result: in the chat, and on its own page
DIFF_LINES, WHOLE_LINES = 300, 20_000
OPEN_LINES = 60                    # a diff up to this long is unfolded
ODD = (TypeError, AttributeError, KeyError, ValueError, IndexError, RecursionError)   # what a malformed row can raise


# ---------------------------------------------------------------- hiding what looks like a secret

HIDDEN = "••••••"
_TOKENS = re.compile(
    r"\b(?:sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{16,}|github_pat_\w{16,}|glpat-[\w-]{16,}|xox[a-z]-[\w-]{10,}"
    r"|(?:AKIA|ASIA)[0-9A-Z]{16}|AIza[\w-]{30,}|npm_[A-Za-z0-9]{20,}|hf_[A-Za-z0-9]{20,}|tskey-[\w-]{10,}|[sr]k_(?:live|test)_\w{10,}"
    r"|SG\.[\w-]{16,}\.[\w-]{16,}|eyJ[\w-]{8,}\.[\w-]{8,}\.[\w-]*)")
_PEM = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?=[\s\S]{0,120}?[A-Za-z0-9+/]{24})[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\Z)")
_AUTH = re.compile(r"(?i)\b(bearer|basic)(\s+)(?=[^\s\"']*[0-9])[A-Za-z0-9._~+/=-]{12,}")
_URL = re.compile(r"(\b[a-z][a-z0-9+.-]{1,20}://[^\s/:@\"'<>]{0,100}:)([^\s/@\"'<>]{3,200})(?=@)")
_FLAG = re.compile(r"(\bsqlcmd\b[^\n]{0,300}?\s-P\s*)([^\s\"']{4,}|\"[^\"\n]{4,}\"|'[^'\n]{4,}')")
# name = value, where the name says that the value is secret.
_NAMED = re.compile(
    r"(?i)((?:password|passwd|\bpwd|passphrase|secret|token|api[_-]?key|access[_-]?key|private[_-]?key|account[_-]?key|credential)[\w.-]{0,40}"
    r"(?:\\?[\"'])?)(\s{0,3}(?:=>|[:=])\s{0,3})(\\?\"[^\"\\\n]{4,}|\\?'[^'\\\n]{4,}|[^\s\"'\\,;&|)}\]]{4,})")


def _named(m):
    name, sep, value = m.groups()
    bare = value.lstrip("\\")
    quoted = bare[:1] in "\"'"
    v = bare[1:] if quoted else bare
    if v[:1] in "$<{(/~.[%*•" or "(" in v or v.isdigit() or v.lower() in ("true", "false", "null", "none", "string", "undefined"):
        return m.group(0)                          # a variable, a path, code, a count
    if quoted and " " in v and not re.search(r"\d", v):
        return m.group(0)                          # a sentence
    # "KEY=value" as in an env file hides anything; "key: value" and "key = value" are also
    # how code and prose read, so there an unquoted value has to look like one.
    if not quoted and sep != "=" and not (len(v) >= 8 and re.search(r"\d", v)):
        return m.group(0)
    return name + sep + value[:len(value) - len(v)] + HIDDEN


_known, _known_at, _known_lock = (), 0.0, threading.Lock()


def known_secrets():
    """The values of the lab's own secrets files, to hide them in whatever form they appear."""
    global _known, _known_at
    with _known_lock:
        if time.time() - _known_at > 60:
            found = set()
            base = LAB_ROOT / "secrets"
            for f in [base / "worker.env", base / "github.env", *base.glob("services/*/*.env")]:
                for k, v in labstat.read_kv(f).items():
                    if len(v) >= 8 and k not in ("HOST", "PORT", "USER"):
                        found.add(v)
            _known, _known_at = tuple(sorted(found, key=len, reverse=True)), time.time()
        return _known


def mask(text):
    text = str(text)
    for v in known_secrets():
        text = text.replace(v, HIDDEN)
    text = _PEM.sub(f"[private key {HIDDEN}]", text)
    text = _TOKENS.sub(HIDDEN, text)
    text = _AUTH.sub(lambda m: m.group(1) + m.group(2) + HIDDEN, text)
    text = _URL.sub(lambda m: m.group(0) if m.group(2)[:1] in "$<{" else m.group(1) + HIDDEN, text)
    text = _FLAG.sub(lambda m: m.group(1) + HIDDEN, text)
    return _NAMED.sub(_named, text)


def t(x):
    """Any text of a chat, on its way into a page: masked, then escaped. Cut it after this, never before."""
    return html.escape(mask(x), quote=True)


# ---------------------------------------------------------------- finding and opening transcripts

def base_dir(place):
    """(folder, parts below it) under which a place's sessions are kept, or None."""
    if place == SERVER:
        return lablogin.host_dir(), ("projects",)
    p = labstat.project_dir(place)
    return (p / "chat-home", (".claude", "projects")) if p else None


@contextlib.contextmanager
def opened(base, parts, folder=False):
    """A file descriptor for base/parts, where no part may be a link. Only regular files."""
    fd = os.open(base, os.O_RDONLY | os.O_DIRECTORY)
    try:
        for i, part in enumerate(parts):
            if not SLUG_RE.fullmatch(part) or part in (".", ".."):
                raise FileNotFoundError(part)
            last = i == len(parts) - 1 and not folder
            new = os.open(part, os.O_RDONLY | os.O_NOFOLLOW | (os.O_NONBLOCK if last else os.O_DIRECTORY), dir_fd=fd)
            os.close(fd)
            fd = new
        if not folder and not stat.S_ISREG(os.fstat(fd).st_mode):
            raise FileNotFoundError(parts[-1])
        yield fd
    finally:
        os.close(fd)


def listing(base, parts):
    """[(name, stat)] of what is in a folder, links left out; empty when it is not there."""
    out = []
    try:
        with opened(base, parts, True) as fd, os.scandir(fd) as entries:
            for x in entries:
                try:
                    if SLUG_RE.fullmatch(x.name) and not x.is_symlink():
                        out.append((x.name, x.stat(follow_symlinks=False)))
                except OSError:
                    continue
    except OSError:
        pass
    return out


def sessions(place):
    """Every session of a place, the one that wrote last first: [{sid, parts, mtime, size}]."""
    where = base_dir(place)
    if not where:
        return []
    base, parts = where
    found = {}
    for slug, st in listing(base, parts):
        if not stat.S_ISDIR(st.st_mode):
            continue
        for name, s in listing(base, (*parts, slug)):
            sid = name[:-6]
            if name.endswith(".jsonl") and SID_RE.fullmatch(sid) and stat.S_ISREG(s.st_mode) and s.st_size:
                if sid not in found or found[sid]["mtime"] < s.st_mtime:
                    found[sid] = {"sid": sid, "parts": (*parts, slug), "mtime": s.st_mtime, "size": s.st_size}
    return sorted(found.values(), key=lambda x: -x["mtime"])


def subagents(base, parts, sid):
    """The subagents of a session: [{id, parts, role, task, finished, tool, moved}], the latest first."""
    top = (*parts, sid, "subagents")
    folders = [top] + [(*top, "workflows", name) for name, st in listing(base, (*top, "workflows")) if stat.S_ISDIR(st.st_mode)]
    out = []
    for folder in folders:
        for name, st in listing(base, folder):
            m = re.fullmatch(r"agent-([A-Za-z0-9_-]{1,80})\.jsonl", name)
            if not m or not stat.S_ISREG(st.st_mode):
                continue
            meta = {}
            try:
                with opened(base, (*folder, f"agent-{m.group(1)}.meta.json")) as fd:
                    meta = json.loads(os.read(fd, 1 << 20))
            except (OSError, *ODD):
                pass
            meta = meta if isinstance(meta, dict) else {}
            out.append({"id": m.group(1), "parts": (*folder, name), "role": str(meta.get("agentType") or "agent"),
                        "task": str(meta.get("description") or ""), "finished": meta.get("finished") is True,
                        "tool": str(meta.get("toolUseId") or ""), "moved": st.st_mtime})
    return sorted(out, key=lambda a: -a["moved"])[:200]


# ---------------------------------------------------------------- reading a transcript

# Most rows are bookkeeping, some of them huge: told by how they begin, without parsing them.
_NOT_SHOWN = re.compile(rb'\{"type":"(?!(?:user|assistant|attachment|system|custom-title|ai-title|bridge-session)")')


def content(row):
    """The blocks of a message, text as a block too."""
    c = row["message"]["content"]
    return [{"type": "text", "text": c}] if isinstance(c, str) else [b for b in c if isinstance(b, dict)]


def flat(c):
    """The text of a tool's result, or of a message."""
    if isinstance(c, str):
        return c
    out = []
    for b in c if isinstance(c, list) else []:
        if isinstance(b, dict):
            out.append(str(b.get("text") or "") if b.get("type") == "text" else f"[{b.get('type')}, not shown here]")
    return "\n".join(out)


_REMINDER = re.compile(r"<system-reminder>.*?</system-reminder>\s*", re.S)
_WAKE = re.compile(r"<message\b[^>]*\btrust=\"principal\"[^>]*>(.*?)</message>", re.S)
_CITED = re.compile(r"<cited\b[^>]*\bauthor=\"user\"[^>]*>(.*?)</cited>", re.S)
_COMMAND = re.compile(r"<command-name>(.*?)</command-name>", re.S)
_ASKED = re.compile(r"\[This message comes from the lab's control room.*?\]\s*", re.S)   # how "lab ask" begins its message
_ARGS = re.compile(r"<command-args>(.*?)</command-args>", re.S)


def heard(row):
    """(who, summary, text) of a row that tells the agent something, or None: who is "you" for the
    human, "room" for the control room, "note" for what the app, another session or a task put in."""
    if row.get("type") == "attachment":
        a = row["attachment"]
        if a.get("type") != "queued_command":
            return None
        text, origin, meta = flat(a.get("prompt")), a.get("origin"), a.get("isMeta")
    else:
        text, origin, meta = flat([b for b in content(row) if b.get("type") != "tool_result"]), row.get("origin"), row.get("isMeta")
    kind = origin.get("kind") if isinstance(origin, dict) else None
    text = _REMINDER.sub("", text).strip()
    if not text:
        return None
    if row.get("isCompactSummary"):
        return "note", "The chat so far was summarised here, to make room", text
    if text.startswith("<command-") and _COMMAND.search(text):
        args = _ARGS.search(text)
        return "you", "", (_COMMAND.search(text).group(1) + " " + (args.group(1) if args else "")).strip()
    if _ASKED.match(text):
        return "room", "", _ASKED.sub("", text, count=1) or text
    if kind == "human" or (kind is None and not meta and not text.startswith("<")):
        said = [html.unescape(x).strip() for x in _WAKE.findall(text)] if text.startswith("<wake") else []
        return "you", "", "\n\n".join(said) or text
    cited = [html.unescape(x).strip() for x in _CITED.findall(text)]
    if text.startswith("<relay"):
        return "note", "From the project: " + (cited[0] if cited else "a note"), text
    if text.startswith("<task-notification"):
        m = re.search(r"<summary>(.*?)</summary>", text, re.S)
        return "note", m.group(1) if m else "A background task reported", text
    if kind == "peer" or "-session-message" in text[:200] or "<agent-message" in text[:200]:
        return "note", "A subagent handed back its result" if "hand-back" in text[:400] else "Message from another session", text
    return "note", re.sub(r"<[^>]*>", " ", text), text


class Transcript:
    """Where the entries of one transcript are. It grows with the file, and holds positions and no text."""

    def __init__(self):
        self.lock = threading.Lock()
        self.reset(None)

    def reset(self, ino):
        self.ino, self.pos = ino, 0
        self.rows = []         # (offset, length) of each row that shows something
        self.results = {}      # tool call -> its result's row
        self.uses = {}         # tool call -> its own row
        self.writes = set()    # tool calls that are there to change a file
        self.edits = []        # tool calls that changed files, in order
        self.agents = {}       # tool call -> the subagent it started
        self.said = set()      # a message sent while the agent works is written twice
        self.title = self.named = self.first = self.link = ""

    def feed(self, fd):
        st = os.fstat(fd)
        if st.st_size > MAX_FILE:
            raise ValueError(f"this chat's file is larger than {MAX_FILE >> 20} MB")
        if self.ino != (st.st_dev, st.st_ino) or st.st_size < self.pos:
            self.reset((st.st_dev, st.st_ino))
        if st.st_size == self.pos:
            return
        with os.fdopen(os.dup(fd), "rb") as f:
            f.seek(self.pos)
            while True:
                line = f.readline(MAX_ROW)
                size = len(line)
                whole = size < MAX_ROW or line.endswith(b"\n")
                while line and not line.endswith(b"\n"):     # the rest of a row that is too long, or one still being written
                    line = f.readline(MAX_ROW)
                    size += len(line)
                    whole = False
                if not line:
                    break
                at, self.pos = (self.pos, size), self.pos + size
                if whole and not _NOT_SHOWN.match(line):
                    try:
                        self.take(json.loads(line), at)
                    except ODD:
                        continue

    def take(self, row, at):
        kind = row.get("type")
        if kind == "custom-title":
            self.named = str(row["customTitle"])
        elif kind == "ai-title":
            self.title = str(row["aiTitle"])
        elif kind == "bridge-session":
            link = str(row["bridgeSessionId"])
            self.link = link if labstat.CHAT_RE.fullmatch(link) else ""
        elif kind == "system":
            if row.get("subtype") == "compact_boundary":
                self.rows.append(at)
        elif kind == "assistant":
            show = False
            for b in content(row):
                if b.get("type") == "tool_use":
                    self.uses[str(b["id"])] = at
                    if b.get("name") in ("Edit", "Write"):
                        self.writes.add(str(b["id"]))
                    show = True
                elif str(b.get("text") or b.get("thinking") or "").strip():
                    show = True
            if show:
                self.rows.append(at)
        elif kind in ("user", "attachment"):
            if kind == "user":
                for b in content(row):
                    if b.get("type") == "tool_result":
                        call = str(b["tool_use_id"])
                        self.results[call] = at
                        r = row.get("toolUseResult")
                        if isinstance(r, dict) and AGENT_RE.fullmatch(str(r.get("agentId") or "")):
                            self.agents[call] = r["agentId"]
                        if told_diffs(row) or (call in self.writes and not b.get("is_error")):
                            self.edits.append(call)
            said = heard(row)
            if said:
                mark = hashlib.sha1(said[2].encode("utf-8", "replace")).digest()
                if mark in self.said and (kind == "attachment" or row.get("rowSource") or row.get("queueTranscriptOnly")):
                    return
                self.said.add(mark)
                self.rows.append(at)
                if said[0] != "note" and not said[2].startswith("/") and not self.first:
                    self.first = short(said[2], 200)

    def name(self):
        return self.named or self.title or self.first


def read_row(fd, at):
    try:
        row = json.loads(os.pread(fd, at[1], at[0]))
        return row if isinstance(row, dict) else {}
    except (OSError, *ODD):
        return {}


_index, _index_lock = OrderedDict(), threading.Lock()


@contextlib.contextmanager
def transcript(base, parts):
    """(fd, Transcript) of a file, read up to its present end and kept for the next request."""
    key = (str(base), parts)
    with opened(base, parts) as fd:
        with _index_lock:
            tr = _index.pop(key, None) or Transcript()
            _index[key] = tr
            while len(_index) > 24:
                _index.popitem(last=False)
        with tr.lock:
            tr.feed(fd)
            yield fd, tr


_peeked = {}


def peek(base, s):
    """(title, link) of a session for a list, from the two ends of its file; None when nobody spoke in it."""
    key = (str(base), s["parts"], s["sid"])
    hit = _peeked.get(key)
    if hit and hit[0] == (s["mtime"], s["size"]):
        return hit[1]
    tr, out = Transcript(), None
    try:
        with opened(base, (*s["parts"], s["sid"] + ".jsonl")) as fd:
            head = os.pread(fd, 1 << 20, 0)
            tail = os.pread(fd, 1 << 17, max(len(head), s["size"] - (1 << 17)))
        for line in head.split(b"\n") + tail.split(b"\n"):
            if line and not _NOT_SHOWN.match(line):
                try:
                    tr.take(json.loads(line), (0, 0))
                except ODD:
                    continue
        out = (tr.name(), tr.link) if tr.rows or tr.name() else None
    except OSError:
        pass
    if len(_peeked) > 2000:
        _peeked.clear()
    _peeked[key] = ((s["mtime"], s["size"]), out)
    return out


# ---------------------------------------------------------------- code changes

def told_diffs(row):
    """The changes a result tells: [{path, new, hunks: [(line, [text])]}]. Edit and Write tell theirs,
    and Bash those a command made to files (Claude Code calls them bashEditDiff)."""
    out = []
    r = row.get("toolUseResult")
    r = r if isinstance(r, dict) else {}

    def hunks(v):
        return [(h.get("newStart") if isinstance(h.get("newStart"), int) else 0, [str(x) for x in h["lines"]])
                for h in v if isinstance(h, dict) and isinstance(h.get("lines"), list)] if isinstance(v, list) else []

    for bash in (r.get("bashEditDiff"), row.get("bashEditDiff")):
        for f in bash["files"] if isinstance(bash, dict) and isinstance(bash.get("files"), list) else []:
            if isinstance(f, dict) and f.get("filePath") and hunks(f.get("hunks")):
                out.append({"path": str(f["filePath"]), "new": f.get("created") is True, "hunks": hunks(f["hunks"])})
        if out:
            more = bash.get("moreFiles")
            if isinstance(more, int) and more > 0:
                out.append({"path": f"and {plural(more, 'more file')}, which Claude Code did not record", "new": False, "hunks": []})
            return out
    if isinstance(r.get("filePath"), str):
        if hunks(r.get("structuredPatch")):
            out.append({"path": r["filePath"], "new": False, "hunks": hunks(r["structuredPatch"])})
        elif r.get("type") == "create" and isinstance(r.get("content"), str):
            out.append({"path": r["filePath"], "new": True, "hunks": [(1, ["+" + x for x in r["content"].splitlines()])]})
    return out


def asked_diffs(use):
    """The change a call asked for, for a result that tells none (a subagent's does not)."""
    i = use.get("input")
    if not isinstance(i, dict) or not isinstance(i.get("file_path"), str):
        return []
    if use.get("name") == "Edit" and isinstance(i.get("old_string"), str) and isinstance(i.get("new_string"), str):
        a, b = i["old_string"].splitlines(), i["new_string"].splitlines()
        if len(a) + len(b) > 4000:
            lines = ["-" + x for x in a] + ["+" + x for x in b]
        else:
            lines = [x for x in difflib.ndiff(a, b) if x[:1] != "?"]
            lines = [x[:1] + x[2:] for x in lines]
        return [{"path": i["file_path"], "new": False, "hunks": [(0, lines)]}]
    if use.get("name") == "Write" and isinstance(i.get("content"), str):
        return [{"path": i["file_path"], "new": None, "hunks": [(1, ["+" + x for x in i["content"].splitlines()])]}]
    return []


def diffs(use, row, failed):
    return told_diffs(row) or ([] if failed or not row else asked_diffs(use))


def count(d):
    lines = [x for _, h in d["hunks"] for x in h]
    return sum(x[:1] == "+" for x in lines), sum(x[:1] == "-" for x in lines)


def path_text(p):
    return p[6:] if p.startswith("/work/") else p


def diff_html(d, ident, whole=False, when="", more=""):
    """One file's change, unfolded when it is short."""
    plus, minus = count(d)
    rows, left, total = [], WHOLE_LINES if whole else DIFF_LINES, sum(len(h) for _, h in d["hunks"])
    for line, h in d["hunks"]:
        if left <= 0:
            break
        if line and (len(d["hunks"]) > 1 or line > 1):
            rows.append(f"<span class=hk>line {line}</span>")
        for x in mask("\n".join(h)).split("\n")[:left]:      # masked as one text: a key can span lines
            cls = {"+": " class=add", "-": " class=del"}.get(x[:1], "")
            rows.append(f"<span{cls}>{html.escape(x) or ' '}</span>")
            left -= 1
    if left <= 0 < total:
        rows.append(f"<span class=hk>{total} lines in all{more}</span>")
    kind = {True: " <span class=mute>new file</span>", None: " <span class=mute>whole file written</span>"}.get(d["new"], "")
    nums = f"<span class=pm><b class=plus>+{plus}</b> <b class=minus>−{minus}</b></span>" if d["hunks"] else ""
    head = f"{when}<span class=path>{t(path_text(d['path']))}</span>{kind}{nums}"
    if not rows:
        return f"<div class='chg flatrow'>{head}</div>"
    return (f"<details class=chg id='{ident}'{' open' if total <= OPEN_LINES else ''}><summary>{head}</summary>"
            f"<div class=diff>{''.join(rows)}</div></details>")


# ---------------------------------------------------------------- entries as HTML

def prose(text):
    """What Claude wrote: Markdown as far as it helps reading (code, bold, headings, links), the rest as it is."""
    out = []
    for i, part in enumerate(re.split(r"^[ \t]*```[^\n]*\n(.*?)(?:^[ \t]*```[ \t]*$|\Z)", mask(text), flags=re.S | re.M)):
        if i % 2:
            out.append(f"<pre class=code>{html.escape(part.rstrip())}</pre>")
        elif part.strip():
            kept = []

            def keep(m):
                kept.append(f"<code>{m.group(1)}</code>")
                return f"\x00{len(kept) - 1}\x00"

            x = re.sub(r"`([^`\n]+)`", keep, html.escape(part.replace("\x00", "").strip("\n"), quote=True))
            x = re.sub(r"\*\*([^*\n]+)\*\*", r"<b>\1</b>", x)
            x = re.sub(r"^#{1,6} +(.+)$", r"<b>\1</b>", x, flags=re.M)
            x = re.sub(r"\[([^\]\n]+)\]\((https://[^\s()<>]+)\)", r"<a class=lk href='\2' target=_blank rel='noopener noreferrer'>\1</a>", x)
            out.append("<div class=prose>" + re.sub("\x00(\\d+)\x00", lambda m: kept[int(m.group(1))], x) + "</div>")
    return "".join(out)


def cut(text, whole, more=""):
    """A tool's input or result as HTML: masked, then its two ends when it is long."""
    text, n = mask(text), WHOLE_CHARS if whole else EVENT_CHARS
    if len(text) <= n + 200:
        return html.escape(text)
    a, b = text[: n * 2 // 3], text[-(n // 3):]
    return f"{html.escape(a)}<span class=gap>{len(text) - len(a) - len(b):,} characters left out{more}</span>{html.escape(b)}"


def tool_name(name):
    m = re.fullmatch(r"mcp__(.+?)__(.+)", name)
    return f"{m.group(1).replace('claude_ai_', '').replace('_', ' ')} · {m.group(2).replace('_', ' ')}" if m else name


def tool_brief(name, i):
    """What a call is about, in a line."""
    for k in ("description", "file_path", "notebook_path", "pattern", "query", "url", "title", "skill", "command", "text", "message", "prompt"):
        if isinstance(i.get(k), str) and i[k].strip():
            return path_text(i[k]) if k.endswith("path") else i[k]
    return next((str(v) for v in i.values() if isinstance(v, (str, int)) and str(v).strip()), "")


def tool_input(name, i):
    if name == "Bash" and isinstance(i.get("command"), str):
        return i["command"]
    return "\n".join(f"{k}: {v if isinstance(v, str) else json.dumps(v, ensure_ascii=False)}" for k, v in i.items() if k != "description" or len(i) == 1)


class View:
    """How the entries of one transcript are drawn: its address, its file, its subagents."""

    def __init__(self, url, chat_url, fd, tr, agents, live):
        self.url, self.chat_url, self.fd, self.tr, self.live = url, chat_url, fd, tr, live
        self.agents = {a["tool"]: a["id"] for a in agents if a["tool"]}
        self.ids = {a["id"] for a in agents}
        self.finished = {a["id"] for a in agents if a["finished"]}

    def result(self, call):
        """(row, text, failed) of a call's result; row is empty while there is none."""
        at = self.tr.results.get(call)
        row = read_row(self.fd, at) if at else {}
        try:
            for b in content(row) if row else []:
                if b.get("type") == "tool_result" and b.get("tool_use_id") == call:
                    return row, _REMINDER.sub("", flat(b.get("content"))).strip(), b.get("is_error") is True
        except ODD:
            pass
        return {}, "", False

    def tool(self, use, clock, whole=False):
        name, call = str(use.get("name") or "tool"), re.sub(r"[^A-Za-z0-9_-]", "", str(use.get("id")))
        i = use["input"] if isinstance(use.get("input"), dict) else {}
        row, text, failed = self.result(str(use.get("id")))
        if name.endswith("__post_message") and isinstance(i.get("text"), str) and not whole:
            # In a thread of a Claude project, what the person reads is posted with a tool.
            return (f"<div class='ev ev-say'><div class=who>{clock}Claude, in the thread</div>{prose(i['text'])}"
                    + ("<div class=bad>not posted</div>" if failed else "") + "</div>")
        try:
            changed = diffs(use, row, failed)
        except ODD:
            changed = []
        more = "" if whole else f" · <a class=lk href='{self.url}/tool/{call}'>show all</a>"
        agent = self.tr.agents.get(str(use.get("id"))) or self.agents.get(str(use.get("id")))
        if not row:
            state = "<span class=now>running</span>" if self.live else "<span class=mute>no result</span>"
        else:
            state = "<span class=bad>failed</span>" if failed else ""
        parts = []
        if not (changed and name in ("Edit", "Write")) or whole:
            body = f"<pre class=in>{cut(tool_input(name, i), whole, more)}</pre>" if i else ""
            if row:
                body += f"<pre class='out{' bad' if failed else ''}'>{cut(text, whole, more) if text else 'no output'}</pre>"
            brief = short(mask(tool_brief(name, i)), 120)
            parts.append(f"<details class=tool id='t-{call}'{' open' if whole else ''}><summary>{clock}<b>{t(tool_name(name))}</b> "
                         f"<span class=td>{html.escape(brief)}</span>{state}</summary>{body}</details>")
        parts += [diff_html(d, f"d-{call}-{n}", whole, "" if parts else clock, more) for n, d in enumerate(changed)]
        if agent and agent in self.ids:
            word = "finished" if agent in self.finished else "at work or ended without a report"
            parts.append(f"<a class=go href='{self.chat_url}/agent/{agent}'>Read this subagent's chat → <span class=mute>{word}</span></a>")
        return f"<div class='ev ev-tool{' ev-edit' if changed else ''}{' ev-err' if failed else ''}'>{''.join(parts)}</div>"

    def entry(self, row, given=False):
        """One row of the transcript. given: the row is the task a subagent was started with."""
        at = when(row)
        clock = f"<span class=at>{time.strftime('%H:%M', time.localtime(at))}</span>" if at else ""
        kind = row.get("type")
        if kind == "system":
            return "<div class='ev ev-note mid'>context compacted</div>"
        if kind in ("user", "attachment"):
            who, summary, text = heard(row) or ("", "", "")
            if given:
                return (f"<details class='ev ev-note' id=given open><summary>{clock}The task it was given</summary>{prose(text)}</details>")
            if who in ("you", "room"):
                name = "You" if who == "you" else "The control room, for you"
                return f"<div class='ev ev-say ev-you'><div class=who>{clock}{name}</div>{prose(text)}</div>"
            ident = "n-" + re.sub(r"[^A-Za-z0-9-]", "", str(row.get("uuid")))
            return (f"<details class='ev ev-note' id='{ident}'><summary>{clock}{html.escape(short(mask(summary), 140))}</summary>"
                    f"<pre class=in>{cut(text, False)}</pre></details>")
        out = []
        for n, b in enumerate(content(row)):
            if b.get("type") == "tool_use":
                out.append(self.tool(b, clock))
            elif b.get("type") == "text" and str(b.get("text") or "").strip():
                bad = row.get("isApiErrorMessage") is True
                out.append(f"<div class='ev ev-say{' ev-err' if bad else ''}'><div class=who>{clock}Claude</div>"
                           f"{prose(b['text']) if not bad else '<div class=bad>' + t(b['text']) + '</div>'}</div>")
            elif b.get("type") == "thinking" and str(b.get("thinking") or "").strip():
                ident = "k-" + re.sub(r"[^A-Za-z0-9-]", "", str(row.get("uuid"))) + str(n)
                out.append(f"<details class='ev ev-note' id='{ident}'><summary>{clock}Thought about it</summary>{prose(b['thinking'])}</details>")
        return "".join(out)

    def entries(self, first, last, sub=False):
        out, day = [], ""
        for n in range(first, last):
            row = read_row(self.fd, self.tr.rows[n])
            try:
                at = when(row)
                d = time.strftime("%A %d %B", time.localtime(at)) if at else day
                piece = self.entry(row, sub and n == 0 and row.get("type") == "user")
            except (*ODD, OverflowError, OSError):
                continue
            if d != day:
                day = d
                out.append(f"<div class=day>{html.escape(d)}</div>")
            out.append(piece)
        return "".join(out)

    def changes(self):
        """{path: [(when, diff, call)]} of every change in the transcript, in order."""
        out = OrderedDict()
        for call in self.tr.edits:
            use = self.use(call)
            row, _, failed = self.result(call)
            try:
                found = diffs(use, row, failed)
            except ODD:
                continue
            for d in found:
                if d["hunks"]:
                    out.setdefault(d["path"], []).append((when(row), d, re.sub(r"[^A-Za-z0-9_-]", "", call)))
        return out

    def use(self, call):
        try:
            return next((b for b in content(read_row(self.fd, self.tr.uses[call])) if b.get("type") == "tool_use" and b.get("id") == call), {})
        except ODD:
            return {}


def when(row):
    """A row's time in seconds since 1970, or 0."""
    try:
        x = time.strptime(str(row.get("timestamp"))[:19], "%Y-%m-%dT%H:%M:%S")
        return max(0, calendar.timegm(x))
    except (ValueError, OverflowError):
        return 0


# ---------------------------------------------------------------- signed-in devices

SECRETS = LAB_ROOT / "secrets"
CODE_FILE, DEVICES_FILE = SECRETS / "dashboard-code.json", SECRETS / "dashboard-devices.json"
CODE_TTL, CODE_TRIES = 600, 10          # a code: seconds it is good for, wrong tries before it is void
DEVICE_TTL = 90 * 86400
COOKIE = "lab_device"
ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"   # none that look alike
_devices_lock = threading.Lock()


def digest(x):
    return hashlib.sha256(x.encode("utf-8", "replace")).hexdigest()


def load(path, empty):
    try:
        data = json.loads(path.read_text())
        return data if isinstance(data, type(empty)) else empty
    except (OSError, ValueError):
        return empty


def store(path, data):
    old = os.umask(0o077)
    try:
        SECRETS.mkdir(exist_ok=True)
        tmp = path.with_name(f"{path.name}.{os.getpid()}.{threading.get_ident()}")
        tmp.write_text(json.dumps(data))
        os.replace(tmp, path)
    finally:
        os.umask(old)


def devices(now=None):
    now = now or time.time()
    return [d for d in load(DEVICES_FILE, []) if isinstance(d, dict) and isinstance(d.get("key"), str)
            and isinstance(d.get("made"), (int, float)) and 0 <= now - d["made"] < DEVICE_TTL]


def new_code():
    raw = "".join(rnd.choice(ALPHABET) for _ in range(8))
    store(CODE_FILE, {"key": digest(raw), "until": time.time() + CODE_TTL, "tries": CODE_TRIES})
    return raw[:4] + "-" + raw[4:]


def sign_in(code, agent):
    """The cookie's value for a device that gave the right code, which is then used up; or None."""
    raw = re.sub(r"[^A-Z0-9]", "", code.upper())[:40]
    with _devices_lock:
        c = load(CODE_FILE, {})
        if not isinstance(c.get("until"), (int, float)) or c["until"] < time.time() or not isinstance(c.get("tries"), int) or c["tries"] < 1:
            return None
        if not hmac.compare_digest(str(c.get("key")).encode(), digest(raw).encode()):
            store(CODE_FILE, {**c, "tries": c["tries"] - 1})
            return None
        CODE_FILE.unlink()
        value = rnd.token_urlsafe(32)
        what = next((w for k, w in (("iPhone", "iPhone"), ("iPad", "iPad"), ("Android", "Android"), ("Macintosh", "Mac"),
                                    ("Windows", "Windows"), ("Linux", "Linux")) if k in agent), "browser")
        store(DEVICES_FILE, devices() + [{"key": digest(value), "made": int(time.time()), "what": what}])
        return value


def signed_in(cookies):
    """Whether a request's Cookie header names a device that signed in."""
    m = re.search(rf"(?:^|;\s*){COOKIE}=([A-Za-z0-9_-]{{20,100}})(?:;|$)", cookies or "")
    key = digest(m.group(1)) if m else ""
    return bool(key) and any(hmac.compare_digest(d["key"].encode(), key.encode()) for d in devices())


def main(args):
    if args == ["sign-in"]:
        code, url = new_code(), os.environ.get("LAB_DASHBOARD_URL", "").rstrip("/")
        print(f"Code to read chats on the dashboard: {code}")
        print(f"It signs in one device, once, within {CODE_TTL // 60} minutes; the device then stays signed in for {DEVICE_TTL // 86400} days.")
        print(f"Open {url}/device?code={code}" if url else "Open any chat on the dashboard and enter it there.")
    elif args == ["devices"]:
        found = devices()
        print(f"{plural(len(found), 'device')} can read chats on the dashboard")
        for d in found:
            print(f"  {str(d.get('what'))[:20]:<10} signed in {time.strftime('%d %b %Y, %H:%M', time.localtime(d['made']))}, "
                  f"until {time.strftime('%d %b %Y', time.localtime(d['made'] + DEVICE_TTL))}")
    elif args == ["sign-out"]:
        for f in (CODE_FILE, DEVICES_FILE):
            with contextlib.suppress(FileNotFoundError):
                f.unlink()
        print("Every device is signed out: ./lab dashboard sign-in gives a code for the next one")
    else:
        print("usage: lab dashboard [sign-in | devices | sign-out]", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
