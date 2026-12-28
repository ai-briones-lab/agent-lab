#!/usr/bin/env python3
"""lablogin: when the lab's Claude logins end, a phone notification before they do, and
signing in again (./lab login, ./lab notify, and the dashboard's page /login).

Standard library only, and nothing here needs a Claude that is signed in. There are two
logins, each with an end date that using or renewing it does not move:
  lab     this machine's own, which the control room runs on (~/.claude)
  agents  the one all chat agents share (secrets/chat-login)
Of a credentials file only its dates, and whether it holds a login, are ever used: no
token is printed, logged or sent.
"""
import argparse
import json
import os
import queue
import re
import secrets as rnd
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from urllib.parse import urlparse

LAB_ROOT = Path(os.environ.get("LAB_ROOT") or Path(__file__).resolve().parent)
SECRETS = LAB_ROOT / "secrets"
SHARED = SECRETS / "chat-login"
NOTIFY_FILE = SECRETS / "notify-url"
WARNED_FILE = SECRETS / "login-warned.json"
TARGETS = {"lab": "the lab server's own login (control room)", "agents": "the login all chat agents share"}
DAY = 86400
EARLY = 3 * DAY       # Claude Code: a login can end at any time in the three days before its last date
CHECK_EVERY = 600     # seconds between two looks at the dates while the dashboard runs
SIGNIN_TTL = 900      # seconds a started sign-in waits for its code
URL_RE = re.compile(r"https://(?:claude\.ai|claude\.com|platform\.claude\.com|console\.anthropic\.com)/[^\s\x00-\x1f\x7f\"'<>]+")
CODE_RE = re.compile(r"[A-Za-z0-9_\-.~#%=&+/]{8,1000}")
try:
    WARN = max(4, min(25, int(os.environ.get("LAB_LOGIN_WARN") or 7))) * DAY
except ValueError:
    WARN = 7 * DAY


def host_dir():
    return Path(os.environ.get("CLAUDE_CONFIG_DIR") or Path.home() / ".claude")


# ---------------------------------------------------------------- the dates

def read_json(path, limit=1 << 20):
    """A small regular file, never through a link: agents can write in secrets/chat-login."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise ValueError("not a regular file")
        return json.loads(f.read(limit))


def login(target, now=None):
    """{target, what, state, ends}: state is ok, soon, anyday, ended, missing or unknown."""
    now = now or time.time()
    path = (host_dir() if target == "lab" else SHARED) / ".credentials.json"
    out = {"target": target, "what": TARGETS[target], "state": "unknown", "ends": None}
    try:
        o = read_json(path).get("claudeAiOauth")
        if not isinstance(o, dict) or not o.get("refreshToken"):
            out["state"] = "missing"   # Claude Code empties the file when a login is refused for good
            return out
        ends = o.get("refreshTokenExpiresAt")
        if isinstance(ends, bool) or not isinstance(ends, (int, float)) or not 1e12 < ends < 1e13:
            return out                 # a login, but from a version that does not store its end
        out["ends"] = left = ends / 1000
    except FileNotFoundError:
        out["state"] = "missing"
        return out
    except (OSError, ValueError, AttributeError):
        return out
    left -= now
    out["state"] = "ended" if left <= 0 else "anyday" if left <= EARLY else "soon" if left <= WARN else "ok"
    return out


def logins(now=None):
    """Both logins. The agents' only where chat agents are used."""
    return [login(t, now) for t in TARGETS if t == "lab" or SHARED.is_dir()]


def date(ts):
    return time.strftime("%d %b %Y", time.localtime(ts))


def text(l):
    if l["state"] == "ended":
        return f"ended on {date(l['ends'])}"
    if l["state"] == "missing":
        return "not signed in"
    if l["state"] == "unknown":
        return "end date unknown"
    if l["state"] == "anyday":
        return f"can end any time now, on {date(l['ends'])} at the latest"
    return f"ends between {date(l['ends'] - EARLY)} and {date(l['ends'])}"


# ---------------------------------------------------------------- the phone

def notify_url():
    try:
        url = NOTIFY_FILE.read_text().strip()
    except OSError:
        return ""
    return url if valid_notify(url) else ""


def valid_notify(url):
    try:
        u = urlparse(url)
        return bool(u.scheme in ("https", "http") and u.hostname and re.fullmatch(r"/[A-Za-z0-9_-]{1,64}", u.path)
                    and not (u.query or u.fragment or u.username) and not re.search(r"[\s\x00-\x1f\x7f]", url))
    except ValueError:
        return False


def push(message, title="Agent Lab"):
    """Send one notification (ntfy's format: the text is the body). Raises OSError on failure."""
    req = urllib.request.Request(notify_url(), data=message.encode(), method="POST",
                                 headers={"Title": title, "Priority": "high", "User-Agent": "agent-lab"})
    with urllib.request.urlopen(req, timeout=15) as r:
        r.read(1000)


def private_write(path, content):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f"{path.name}.{rnd.token_hex(6)}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(content)
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


STAGES = {"ok": 0, "soon": 1, "anyday": 2, "ended": 3, "missing": 3}


def warn(now=None):
    """One notification per login and stage: some days before, when it can end any time, and
    once it has ended. What was sent is kept, so a restart does not repeat it, and a
    notification that could not be sent is tried again at the next look."""
    if not notify_url():
        return
    try:
        kept = json.loads(WARNED_FILE.read_text())
        kept = kept if isinstance(kept, dict) else {}
    except (OSError, ValueError):
        kept = {}
    before = json.dumps(kept, sort_keys=True)
    for l in logins(now):
        t, state = l["target"], l["state"]
        if state == "unknown":
            continue
        k = kept.get(t) if isinstance(kept.get(t), dict) else None
        if state == "missing":
            # Only for a login that was there, and only when it is still missing at the next
            # look: a sign-in replaces the file.
            if not k:
                continue
            if not k.get("missing"):
                k["missing"] = True
                continue
        elif not k or k.get("ends") != l["ends"]:
            k = kept[t] = {"ends": l["ends"], "stage": 0}
        else:
            k.pop("missing", None)
        stage = STAGES[state]
        if stage <= k.get("stage", 0):
            continue
        what = "The lab server's Claude login" if t == "lab" else "The chat agents' Claude login"
        try:
            push(f"{what} {'has ended' if stage == 3 else text(l)}. Sign in again on the lab dashboard, under \"logins\".")
            k["stage"] = stage
        except (OSError, ValueError) as exc:
            print(f"lab: the login warning could not be sent: {type(exc).__name__}", file=sys.stderr)
    if json.dumps(kept, sort_keys=True) != before:
        private_write(WARNED_FILE, json.dumps(kept))


def watch():
    """Run by the dashboard, in a thread of its own."""
    while True:
        try:
            warn()
        except Exception as exc:   # the next look may work, and the dashboard must stay up
            print(f"lab: login check failed: {type(exc).__name__}", file=sys.stderr)
        time.sleep(CHECK_EVERY)


# ---------------------------------------------------------------- signing in again

class SignIn:
    """One run of "claude auth login": it prints a link, then reads the code the browser shows.

    The agents' login is made in an empty home of its own and moved into secrets/chat-login
    only when it is complete, so the old one stays in use until then, no container is needed,
    and the running agents find the new file by themselves."""

    def __init__(self, target):
        self.target, self.url, self.error, self.done = target, "", "", False
        self.started, self.home = time.time(), None
        self.lock = threading.Lock()
        env = {k: v for k, v in os.environ.items()
               if k not in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN")}
        env["PATH"] = f"{Path.home()}/.local/bin:{env.get('PATH', '/usr/bin:/bin')}"
        if target == "agents":
            SECRETS.mkdir(mode=0o700, exist_ok=True)
            self.home = Path(tempfile.mkdtemp(prefix="signin-", dir=SECRETS))
            env["HOME"] = str(self.home)
            env.pop("CLAUDE_CONFIG_DIR", None)
        self.lines = queue.Queue()
        exe = shutil.which("claude", path=env["PATH"])
        if not exe:
            self.fail("Claude Code is not installed on the lab server")
            return
        try:
            self.proc = subprocess.Popen([exe, "auth", "login", "--claudeai"], env=env, cwd=str(self.home or LAB_ROOT),
                                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                         start_new_session=True)
        except OSError:
            self.fail("Claude Code could not be started")
            return
        threading.Thread(target=self._read, daemon=True).start()
        timer = threading.Timer(SIGNIN_TTL, self.cancel, ["the sign-in waited too long for its code"])
        timer.daemon = True
        timer.start()
        end = time.time() + 30
        while time.time() < end and not self.url:
            try:
                line = self.lines.get(timeout=0.5)
            except queue.Empty:
                continue
            if line is None:
                break
            m = URL_RE.search(line)
            if m:
                self.url = m.group(0)
        if not self.url:
            self.cancel("Claude Code gave no sign-in link")

    def _read(self):
        for raw in self.proc.stdout:
            self.lines.put(re.sub(r"\x1b(\[[0-9;?]*[A-Za-z]|\][^\x07]*\x07)", "", raw.decode("utf-8", "replace")))
        self.lines.put(None)

    def active(self):
        return bool(self.url) and not self.done and not self.error

    def fail(self, why):
        self.error = self.error or why
        self._clean()

    def _clean(self):
        if self.home:
            shutil.rmtree(self.home, ignore_errors=True)

    def cancel(self, why="cancelled"):
        if self.done or self.error:
            return
        self._kill()
        self.fail(why)

    def _kill(self):
        try:
            os.killpg(self.proc.pid, signal.SIGKILL)
        except OSError:
            pass
        self.proc.wait()

    def code(self, code):
        """Hand over the code. True when the new login is in place."""
        with self.lock:
            if not self.active():
                return self.done
            if not CODE_RE.fullmatch(code):
                return False   # a slip of the paste: the sign-in keeps waiting
            try:
                self.proc.stdin.write(code.encode() + b"\n")
                self.proc.stdin.close()
                rc = self.proc.wait(timeout=60)
            except (OSError, subprocess.TimeoutExpired):
                self._kill()
                rc = -1
            if self.error:
                return False
            if rc != 0:
                # What Claude Code prints may quote the code, so it is not passed on.
                self.fail("the code was not accepted, or claude.ai did not answer: start again for a new link")
                return False
            try:
                if self.target == "agents":
                    self._install()
            except (OSError, ValueError) as exc:
                self.fail(f"signed in, but the login could not be stored ({type(exc).__name__}): the old one is unchanged")
                return False
            if login(self.target)["state"] in ("missing", "ended"):
                self.fail("Claude Code said it signed in, but no login was stored")
                return False
            self.done = True
            self._clean()
            return True

    def _install(self):
        cred = read_json(self.home / ".claude" / ".credentials.json")
        if not isinstance(cred.get("claudeAiOauth"), dict) or not cred["claudeAiOauth"].get("refreshToken"):
            raise ValueError("no login")
        account = read_json(self.home / ".claude.json").get("oauthAccount")
        private_write(SHARED / ".credentials.json", json.dumps(cred))
        if account:
            private_write(SHARED / "account.json", json.dumps(account))


_signins, _signins_lock = {}, threading.Lock()


def current(target):
    return _signins.get(target)


def start(target):
    """The sign-in of this login that waits for its code, or a new one."""
    with _signins_lock:
        s = _signins.get(target)
        if not s or not s.active():
            s = _signins[target] = SignIn(target)
        return s


def restart_control():
    """Start the control room's Remote Control over, in the tmux pane it runs in: the tmux
    server must not become a child of the dashboard, whose restart would then end it."""
    tmux = os.environ.get("LAB_TMUX", "tmux")
    try:
        return subprocess.run([tmux, "respawn-pane", "-k", "-t", "lab-control:"], stdin=subprocess.DEVNULL,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15).returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


# ---------------------------------------------------------------- commands

def cmd_login(args):
    if not args.target:
        for l in logins():
            print(f"  {l['target']:<7} {text(l)}  ({l['what']})")
        print("Sign in again: on the dashboard, under \"logins\", or in a terminal: ./lab login lab | agents")
        return
    if not sys.stdin.isatty():
        sys.exit("lab: ./lab login lab|agents asks for a code and needs a terminal; the dashboard has the same under \"logins\"")
    s = start(args.target)
    try:
        while s.active():
            print(f"Open this link, sign in, and copy the code it shows:\n\n{s.url}\n")
            if not s.code(input("Code: ").strip()) and s.active():
                print("That does not look like the code. Copy all of it.")
    except (EOFError, KeyboardInterrupt):
        s.cancel()
    if not s.done:
        sys.exit(f"lab: {s.error}")
    print(f"lab: signed in: {TARGETS[args.target]} {text(login(args.target))}")
    if args.target == "lab":
        print("lab: if the control room does not come back in the Claude app: ./lab control --restart")


def cmd_notify(args):
    url = notify_url()
    if args.action == "on":
        new = args.url or url or f"https://ntfy.sh/agent-lab-{rnd.token_hex(12)}"
        if not valid_notify(new):
            sys.exit("lab: the address must look like https://ntfy.sh/<topic>")
        private_write(NOTIFY_FILE, new + "\n")
        u = urlparse(new)
        print(f"lab: notifications go to {new}\n"
              f"On the phone: install the app \"ntfy\", add a subscription, topic {u.path[1:]}"
              + ("" if u.hostname == "ntfy.sh" else f", server {u.scheme}://{u.netloc}")
              + "\nWhoever knows the topic can read and send these notifications. Then: ./lab notify test")
    elif args.action == "off":
        NOTIFY_FILE.unlink(missing_ok=True)
        print("lab: no notifications are sent")
    elif args.action == "test":
        if not url:
            sys.exit("lab: notifications are off: ./lab notify on")
        try:
            push("Test: the lab can reach this phone.")
        except (OSError, ValueError) as exc:
            sys.exit(f"lab: not sent: {exc}")
        print("lab: sent")
    else:
        print(f"lab: notifications go to {url} (sent by the dashboard, which must be running)" if url
              else "lab: notifications are off: ./lab notify on")


def main():
    ap = argparse.ArgumentParser(prog="lab")
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("login")
    s.add_argument("target", nargs="?", choices=list(TARGETS))
    s.set_defaults(fn=cmd_login)
    s = sub.add_parser("notify")
    s.add_argument("action", nargs="?", choices=["on", "off", "test", "status"], default="status")
    s.add_argument("url", nargs="?")
    s.set_defaults(fn=cmd_notify)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
