#!/usr/bin/env python3
"""labchat: the chats on the dashboard, to read: what was said, each tool call with its
result, code changes as diffs, and the subagents. labdash.py serves the pages.

Standard library only, and nothing here changes a chat. Claude Code writes every session as
it goes to <home>/.claude/projects/<folder>/<session>.jsonl, and its subagents to
<session>/subagents/agent-<id>.jsonl. A chat agent's home is projects/<name>/chat-home on
this machine, so no container has to help. The agent writes there too: files are opened
without following a link anywhere on the way, and every field may be missing or odd.

What was said in a chat can hold keys. There is no sign-in: the human alone reaches the
dashboard, over their VPN, and labdash.py serves these pages only where a container cannot
ask for them ("closed"). And "mask" hides what looks like a secret in every text that leaves
here: a guess, never a reason to open these pages wider.
"""
import calendar
import contextlib
import difflib
import hashlib
import html
import json
import os
import re
import stat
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
_ATTACHED = re.compile(r'(?:@"[^"\n]*"\s*)+(?=<wake\b)')      # files that came with a message stand before it
_FILE = re.compile(r"<attachment\b[^>]*?\bkind=\"(\w+)\"[^>]*?\bname=\"([^\"]*)\"[^>]*>(?:\s*</attachment>)?")
_WAKE = re.compile(r"<message\b[^>]*\btrust=\"principal\"[^>]*>(.*?)</message>", re.S)
_CITED = re.compile(r"<cited\b[^>]*\bauthor=\"user\"[^>]*>(.*?)</cited>", re.S)
_COMMAND = re.compile(r"<command-name>(.*?)</command-name>", re.S)
_NOTE = re.compile(r"<note>(.*?)</note>", re.S)
_STOPPED = re.compile(r"\[Request interrupted by user[^\]]*\]")
_CODE = re.compile(r"```.*?(?:```|\Z)|`[^`\n]*`|https?://\S+", re.S)
_QUOTED = re.compile(r'"[^"\n]*"|“[^”\n]*”|«[^»\n]*»|^[ \t]*>.*$', re.M)
_QUESTION = re.compile(r"\?(?=[\s*_)]|$)")
# A request made without a question mark, in one sentence.
_REQUEST = re.compile(
    r"\b(?:please(?! (?:re-?open|reload|refresh|note|ignore)\b)|let me know|tell me|up to you|you (?:decide|choose)|(?:waits?|waiting) (?:for|on) you|needs? you"
    r"|(?:needs?|wants?|requires?|awaits?|awaiting|pending|have|get|give me|is|it['’]s|for|on|with|without|until|after) your (?:explicit |final |own )?(?:yes|ok|okay|go|go-ahead|approval|permission|confirmation|decision|choice|call|word|answer|reply)"
    r"|s['’]il (?:te|vous) pla[iî]t|dis-moi|dites-moi|(?:ton|votre) (?:accord|feu vert|avis|choix)|(?:ta|votre) (?:décision|réponse)|à (?:toi|vous) de)\b"
    r"|^\W*your (?:decision|choice|call)\W*:", re.I)
# The same words about another day, about nothing to do, or about an answer that was given.
_NOT_YET = re.compile(
    r"^\W*(?:if|when|whenever|once|after|as soon as|si|quand|dès que|après) (?!you\b|tu\b|vous\b)|\b(?:you['’]ll|you will) be asked\b|\bI(?:['’]ll| will) ask\b"
    r"|\b(?:nothing|no longer|does(?:n['’]t| not)|do(?:n['’]t| not)|did(?:n['’]t| not)|without) (?:needs?|waits?|waiting)\b|\b(?:threads|chats|those|ones) that (?:waits?|needs?)\b|\basks for your\b|\b(?:thanks|thank you) for your\b|\b(?:got|received|following|per) your\b", re.I)
_NO_HURRY = re.compile(r"\byou (?:do(?:n['’]t| not) (?:need|have) to|need(?:n['’]t| not)) (?:do|decide|answer)\b|\bnothing (?:for you )?to do\b|\bno action\b|\bnothing (?:is )?needed\b", re.I)
_REPLY = re.compile(r"(?:yes|yep|ok|okay|no|sure|go|do it|oui|non|d['’]accord|vas-y)\b(?:\W+\w+){0,7}\W*", re.I)      # a first message that only answers something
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
    text = _ATTACHED.sub("", _REMINDER.sub("", text).strip(), count=1)
    if not text:
        return None
    if _STOPPED.fullmatch(text):
        return "note", "You interrupted Claude", text
    if row.get("isCompactSummary"):
        return "note", "The chat so far was summarised here, to make room", text
    if text.startswith("<command-") and _COMMAND.search(text):
        args = _ARGS.search(text)
        return "you", "", (_COMMAND.search(text).group(1) + " " + (args.group(1) if args else "")).strip()
    if _ASKED.match(text):
        return "room", "", _ASKED.sub("", text, count=1) or text
    if kind == "human" or (kind is None and not meta and not text.startswith("<")):
        said = [html.unescape(_FILE.sub(r"[\1: \2]", x)).strip() for x in _WAKE.findall(text)] if text.startswith("<wake") else []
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


def asks(text):
    """Whether a message seems to wait for its reader: a guess from its words, sentence by sentence,
    with code, links and quotations left out."""
    lines = [x for x in re.split(r"(?<=[.!?…])\s+|\n+", _QUOTED.sub(" ", _CODE.sub(" ", str(text)))) if x.strip()]
    return any(_QUESTION.search(x) or (_REQUEST.search(x) and not _NOT_YET.search(x) and not _NO_HURRY.search(" ".join(lines[n:n + 2])))
               for n, x in enumerate(lines))


def answered(text, since):
    """Whether a message of another session carries words of the human that are newer than "since"."""
    for tag in re.findall(r"<cited\b[^>]*\bauthor=\"user\"[^>]*>", text):
        at = re.search(r"\bat=\"([^\"]*)\"", tag)
        if not at or when({"timestamp": at.group(1)}) >= since:
            return True
    return False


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
        self.renamed = self.cited = ""       # of a thread of a Claude project: the title it gave itself, the words it was started for
        self.note = self.spoke = ""          # what the coordinator told it to do, the first thing Claude said
        self.thread = self.resolved = False  # whether it is such a thread, and whether it closed itself
        self.asked = 0         # when Claude asked the human something they have not answered, else 0
        self.card = False      # whether this turn put a card with a choice or a draft before them
        self.owed = False      # whether a thread has not reacted yet to what the human wrote in it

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
                    given = b["input"] if isinstance(b.get("input"), dict) else {}
                    tool = str(b.get("name")).rpartition("__")[2] if str(b.get("name")).startswith("mcp__hearthbot__") else ""
                    self.thread = self.thread or bool(tool)
                    if tool == "rename_thread" and isinstance(given.get("title"), str):
                        self.renamed = given["title"]
                    elif tool == "set_thread_resolved":
                        self.resolved = given.get("resolved") is True
                    if tool and tool != "update_progress_checklist":
                        self.owed = False
                    if tool in ("post_message", "post_widget", "request_decision"):
                        # The last post decides; a card stays open through what is posted after it in its turn.
                        self.card = self.card or tool == "request_decision" or given.get("widget") in ("message_compose_v1", "writing_draft_v0")
                        self.asked = (when(row) or 1) if self.card or asks(given.get("text") or "") else 0
                        self.spoke = self.spoke or short(str(given.get("text") or ""), 200)
                    if b.get("name") in ("Edit", "Write"):
                        self.writes.add(str(b["id"]))
                    show = True
                elif str(b.get("text") or b.get("thinking") or "").strip():
                    show = True
                    if str(b.get("text") or "").strip():
                        self.spoke = self.spoke or short(str(b["text"]), 200)
                        if not self.thread:        # what a thread writes outside its tools reaches nobody
                            self.asked = (when(row) or 1) if asks(b["text"]) else 0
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
                self.card = False
                if said[0] == "note":
                    if said[2].startswith(("<relay", "<project_claude_message")):
                        self.thread = True
                        if self.asked and answered(said[2], self.asked):
                            self.asked = 0
                        words, told = _CITED.search(said[2]), _NOTE.search(said[2]) if 'reason="spawn"' in said[2][:400] else None
                        self.note = self.note or (short(html.unescape(told.group(1)), 200) if told else "")
                        self.cited = self.cited or (short(html.unescape(words.group(1)), 200) if words else "")
                    return
                if said[0] == "you":
                    self.resolved, self.asked, self.owed = False, 0, True      # the human wrote again
                    self.thread = self.thread or '<message trigger="true"' in flat(row["message"]["content"] if kind == "user" else row["attachment"].get("prompt"))
                if not said[2].startswith("/") and not self.first:
                    self.first = short(re.sub(r"\[(?:image|file): [^\]\n]*\]", "", said[2]), 200)

    def name(self, place=""):
        first = "" if self.note and _REPLY.fullmatch(self.first) else self.first
        return next((x for x in (self.renamed, self.named, self.title, first, self.cited, self.note, self.spoke) if x and not says_little(place, x)), "")


def says_little(place, title):
    """Whether a title is only the project's name, as the Claude app gives it to a chat nobody named
    ("Recipe-box", "recipe-box-graceful-unicorn")."""
    return bool(place and re.fullmatch(re.escape(place) + r"(?:-[a-z]+-[a-z]+(?:-\d+)?)?", title.strip().replace(" ", "-"), re.I))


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
            while len(_index) > 48:
                _index.popitem(last=False)
        with tr.lock:
            tr.feed(fd)
            yield fd, tr


_peeked = {}


def peek(base, s, place=""):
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
        out = (tr.name(place), tr.link) if tr.rows or tr.name() else None
    except OSError:
        pass
    if len(_peeked) > 2000:
        _peeked.clear()
    _peeked[key] = ((s["mtime"], s["size"]), out)
    return out


# ---------------------------------------------------------------- which chats are open now

DAY = 86400
_procs, _shells, _procs_at, _procs_lock = {}, set(), 0.0, threading.Lock()
_facts = {}
NOTES = {}        # (place, session) -> what the coordinator told a thread to do, when its title is only the human's message
NAMES = {}        # (place, session) -> the best title its transcript gives. Text of a chat: only for pages that may show chats


def running():
    """({False: this machine's own processes, True: those in containers}, each as {(process id as its own
    container counts it, its start): its id here}, the ids here of processes that run a command of
    Claude Code's). The start is counted from the boot, inside and outside alike."""
    global _procs, _shells, _procs_at
    with _procs_lock:
        if time.time() - _procs_at > 2:
            root, found = os.environ.get("LAB_PROC") or "/proc", {False: {}, True: {}}
            shells = set()
            for name in os.listdir(root):
                if not name.isdigit():
                    continue
                try:
                    with open(f"{root}/{name}/status", "rb") as f:
                        ids = re.search(rb"^NSpid:\s*(.+)$", f.read(), re.M).group(1).split()
                    with open(f"{root}/{name}/stat", "rb") as f:     # the name in it may hold spaces and brackets
                        what = f.read()
                    rest = what.rsplit(b") ", 1)[1].split()
                    found[len(ids) > 1][(int(ids[-1]), rest[19].decode())] = int(name)
                    if re.match(rb"\d+ \((?:ba|z)?sh\) ", what):
                        with open(f"{root}/{name}/cmdline", "rb") as f:   # the Bash tool begins every command so; other shells may serve an MCP server
                            if b"/shell-snapshots/" in f.read(4096):
                                shells.add(int(rest[1]))
                except (OSError, *ODD):
                    continue                                         # it ended meanwhile
            _procs, _shells, _procs_at = found, shells, time.time()
        return _procs, _shells


def facts(base, s, place):
    """{title, note, thread, resolved, asked, silent} of a session from its whole transcript, kept until the file changes."""
    key, seen = (str(base), s["parts"], s["sid"]), (s["mtime"], s["size"])
    hit = _facts.get(key)
    if not hit or hit[0] != seen:
        try:
            with transcript(base, (*s["parts"], s["sid"] + ".jsonl")) as (_, tr):
                out = {"title": tr.name(place), "thread": tr.thread, "resolved": tr.resolved, "asked": bool(tr.asked), "silent": tr.thread and not tr.owed, "link": tr.link,
                       "note": "" if tr.renamed or tr.named or tr.title else tr.note}
        except (OSError, ValueError):
            out = {"title": (peek(base, s, place) or ("",))[0], "note": "", "thread": False, "resolved": False, "asked": False, "silent": False, "link": ""}
        if len(_facts) > 2000:
            _facts.clear()
            NAMES.clear()
            NOTES.clear()
        hit = _facts[key] = (seen, out)
    NAMES[(place, s["sid"])], NOTES[(place, s["sid"])] = hit[1]["title"], hit[1]["note"]
    return hit[1]


def best_name(place, sid):
    """The title of a session that facts has read, or "". Threads started from one message of the human
    would all be called by it: each is then called by what it was told to do."""
    name, note = NAMES.get((place, sid), ""), NOTES.get((place, sid), "")
    twins = name and note and any(k[0] == place and k[1] != sid and v == name for k, v in list(NAMES.items()))
    return note if twins else name


def began(base, parts):
    """When a transcript's first row was written, or None."""
    try:
        with opened(base, parts) as fd:
            m = re.search(rb'"timestamp":\s*"([0-9T:-]{19})', os.pread(fd, 1 << 18, 0))
        return when({"timestamp": m.group(1).decode()}) or None if m else None
    except OSError:
        return None


def open_now(place, now):
    """The chats open in a place, as labstat.read_status tells them, or None when that cannot be known.
    Claude Code keeps a file per session at work or waiting, <home>/sessions/<process>.json, and leaves
    it behind when the process dies: one counts while its process runs. Read from here, so a chat
    container of any age will do."""
    base, parts = base_dir(place)
    folder = (*parts[:-1], "sessions")
    try:
        with opened(base, folder, True):
            procs, shells = running()
            procs = procs[place != SERVER]
    except OSError:
        return None
    if not procs:
        return None                  # a container runs, so its processes are hidden from this user
    every, out = {s["sid"]: s for s in sessions(place)}, {}

    def seconds(v):
        return int(v / 1000) if isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v < 1e15 else None

    for name, st in listing(base, folder):
        if not re.fullmatch(r"\d+\.json", name) or not stat.S_ISREG(st.st_mode):
            continue
        try:
            with opened(base, (*folder, name)) as fd:
                row = json.loads(os.read(fd, 1 << 20))
            sid = row["sessionId"]
            if row.get("kind") not in (None, "interactive") or not SID_RE.fullmatch(sid) or (int(row["pid"]), str(row["procStart"])) not in procs:
                continue
            process = procs[(int(row["pid"]), str(row["procStart"]))]
        except (OSError, *ODD):
            continue
        link, s, title, subs = str(row.get("bridgeSessionId") or ""), every.get(sid), "", []
        said = facts(base, s, place) if s else {}
        if s:
            try:
                with opened(base, (*s["parts"], sid, "custom-title.json")) as fd:
                    title = short(str(json.loads(os.read(fd, 1 << 16)).get("customTitle") or ""), 100)
            except (OSError, *ODD):
                pass
            subs = [{"role": short(a["role"], 40), "task": short(a["task"], 100), "finished": a["finished"], "started": began(base, a["parts"]),
                     "moved": int(a["moved"])} for a in subagents(base, s["parts"], sid) if now - a["moved"] < 3600]
        out[sid] = {"id": sid, "title": "" if says_little(place, title) else title,
                    "state": row["status"] if row.get("status") in ("busy", "idle", "waiting") else "",
                    "started": seconds(row.get("startedAt")), "since": seconds(row.get("statusUpdatedAt")), "active": int(s["mtime"]) if s else None,
                    "url": "https://claude.ai/code/" + link if labstat.CHAT_RE.fullmatch(link) else "",
                    "background": process in shells, "asked": said.get("asked", False), "silent": said.get("silent", False),
                    "agents": sorted(subs, key=lambda a: (a["finished"], -a["moved"]))[:30]}
    return list(out.values())[:50]


def paused(place, chats, now):
    """Threads of Claude projects that wrote within a day, did not close themselves and have no process:
    chats as open_now tells them, with "paused". The app ends the process of a silent thread and starts one when a message
    comes. That a person closed a thread in the app is not written anywhere here."""
    base, _ = base_dir(place)
    there = {c["id"] for c in chats}
    out = []
    for s in sessions(place):
        if now - s["mtime"] >= DAY or len(out) == 50:
            break
        if s["sid"] not in there:
            f = facts(base, s, place)
            if f["thread"] and not f["resolved"]:
                out.append({"id": s["sid"], "title": "", "state": "idle", "started": None, "since": None, "active": int(s["mtime"]), "paused": True,
                            "url": "https://claude.ai/code/" + f["link"] if f["link"] else "", "background": False,
                            "asked": f["asked"], "silent": f["silent"], "agents": []})
    return out


def fill(p, now):
    """Put the open chats and paused threads into a project as labstat.project_info gives it, and their
    number where it shows one. Without the titles of their transcripts: /api/status answers this."""
    if p["chat"] and p["chat"]["state"] == "running":
        p["open"] = open_now(p["name"], now)
        p["paused"] = paused(p["name"], p["open"], now) if p["open"] is not None else []
        if p["open"] is not None:
            p["chat"]["sessions"] = len(p["open"])
    return p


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
