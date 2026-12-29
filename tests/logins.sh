#!/usr/bin/env bash
# Tests the end dates of the Claude logins (./lab login, ./lab status), the phone notification
# before they end (./lab notify), and signing in again on the dashboard's page /login. A stub
# claude is the sign-in, which takes the code "good-code#1"; a small server is the phone's
# notification service. No credential is real, and none may appear in any output.
# Run: tests/logins.sh
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'kill ${SERVER:-} ${PHONE:-} 2>/dev/null || true; rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }
port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

mkdir -p "$T/lab/secrets/chat-login" "$T/home/.claude" "$T/bin"
cp "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$T/lab/"; cp -r "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
export HOME="$T/home" PATH="$T/bin:$PATH" LAB_ROOT="$T/lab" LAB_DOCKER="$T/bin/docker" LAB_TMUX="$T/bin/tmux" T
unset CLAUDE_CONFIG_DIR LAB_LOGIN_WARN LAB_DASHBOARD_URL ANTHROPIC_API_KEY
printf '#!/bin/sh\nexit 0\n' > "$T/bin/docker"
printf '#!/bin/sh\necho "$*" >> "$T/tmux.calls"\n' > "$T/bin/tmux"
cred() { # cred <file> <days until its last date, or "dead"> [name]
  python3 - "$@" <<'PY'
import json, sys, time
path, days, name = sys.argv[1], sys.argv[2], (sys.argv + ["old"])[3]
o = {"accessToken": f"SECRET-access-{name}", "refreshToken": f"SECRET-refresh-{name}", "expiresAt": 1}
if days == "dead": o = {}
else: o["refreshTokenExpiresAt"] = int((time.time() + float(days) * 86400) * 1000)
open(path, "w").write(json.dumps({"claudeAiOauth": o}))
PY
}
cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "auth login" ] || exit 1
echo "$HOME" >> "$T/claude.homes"
[ -z "${ANTHROPIC_API_KEY:-}" ] || echo leaked >> "$T/leaked"
echo "If the browser didn't open, visit:"
echo "https://claude.ai/oauth/authorize?state=$$&x=<b>"
printf 'Paste code here if prompted > '
read -r code
[ "$code" = "good-code#1" ] || { echo "not accepted: $code"; exit 1; }
[ ! -e "$T/hollow" ] || exit 0
mkdir -p "$HOME/.claude"
echo "{\"claudeAiOauth\":{\"accessToken\":\"SECRET-access-new\",\"refreshToken\":\"SECRET-refresh-new\",\"refreshTokenExpiresAt\":$(( ($(date +%s) + 30 * 86400) * 1000 ))}}" > "$HOME/.claude/.credentials.json"
echo '{"oauthAccount":{"emailAddress":"new@example.invalid"}}' > "$HOME/.claude.json"
STUB
chmod +x "$T"/bin/*
HOST="$HOME/.claude/.credentials.json"; AG="$T/lab/secrets/chat-login/.credentials.json"
lab() { "$T/lab/lab" "$@" 2>&1 | tee -a "$T/all.out"; }

# --- the dates
cred "$HOST" 20; cred "$AG" 5
out="$(lab login)"
grep -q 'lab  *ends between .* and ' <<<"$out" && grep -q 'agents  *ends between' <<<"$out" || fail "./lab login does not show both dates: $out"
out="$(lab status)"
grep -q 'WARNING login: the login all chat agents share ends between' <<<"$out" || fail "status does not warn: $out"
[ "$(grep -c 'WARNING login' <<<"$out")" = 1 ] || fail "status warns about a login that has weeks left: $out"
cred "$AG" 2; grep -q 'can end any time now' <<<"$(lab status)" || fail "the last three days are not told apart"
cred "$AG" -1; grep -q 'ended on' <<<"$(lab status)" || fail "a login past its date is not reported"
mv "$AG" "$T/x"; ln -s "$T/x" "$AG"; grep -q 'agents  *end date unknown' <<<"$(lab login)" || fail "a link in the folder agents write to was followed"
rm "$AG"
ok "./lab login and ./lab status tell when each login ends"

# --- the phone
P="$(port)"
cat > "$T/phone.py" <<'PY'
import http.server, os, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        down = os.path.exists(os.environ["T"] + "/down")
        if not down: open(os.environ["T"] + "/phone", "a").write(self.path + " " + body + "\n")
        self.send_response(500 if down else 200); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$T/phone.py" "$P" & PHONE=$!
for _ in $(seq 50); do (: > "/dev/tcp/127.0.0.1/$P") 2>/dev/null && break; sleep 0.1; done
look() { python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); import lablogin; lablogin.warn()' "$T/lab" 2>> "$T/all.out"; }
sent() { cat "$T/phone" 2>/dev/null | wc -l; }
cred "$HOST" 20; cred "$AG" 5
look; [ "$(sent)" = 0 ] && grep -q 'notifications are off' <<<"$(lab notify)" || fail "notifications are not off until asked for"
grep -q 'https://ntfy.sh/agent-lab-[0-9a-f]\{24\}$' <<<"$(lab notify on)" || fail "no topic of its own"
[ "$(stat -c %a "$T/lab/secrets/notify-url")" = 600 ] || fail "the topic is readable by others"
! lab notify on 'https://x.example/a b' >/dev/null || fail "took a malformed address"
lab notify on "http://127.0.0.1:$P/topic" >/dev/null; lab notify test >/dev/null
grep -q '^/topic Test' "$T/phone" || fail "the test notification did not arrive"
: > "$T/phone"
touch "$T/down"; look; [ "$(sent)" = 0 ] || fail "phone stub"
rm "$T/down"; look; look
[ "$(sent)" = 1 ] && grep -q "chat agents' Claude login ends between" "$T/phone" || fail "want one warning, sent again after a failure and not repeated: $(cat "$T/phone")"
cred "$AG" 2; look; look; [ "$(sent)" = 2 ] || fail "the date changed, a login near its end should warn: $(cat "$T/phone")"
cred "$AG" -1; look; look; [ "$(sent)" = 3 ] && tail -n1 "$T/phone" | grep -q 'has ended' || fail "the end is not told once: $(cat "$T/phone")"
cred "$HOST" dead; look; [ "$(sent)" = 3 ] || fail "told of a missing login at the first look, which may be a file being replaced"
look; look; [ "$(sent)" = 4 ] && tail -n1 "$T/phone" | grep -q "lab server's Claude login has ended" || fail "a login refused before its date is not told once: $(cat "$T/phone")"
cred "$HOST" 30; cred "$AG" 30; look; [ "$(sent)" = 4 ] || fail "told of a new login"
ok "the phone is told once per stage, after a failure again, and also when a login is refused early"

# --- signing in on the dashboard
cred "$AG" -1; echo '{"emailAddress":"old@example.invalid"}' > "$T/lab/secrets/chat-login/account.json"
D="$(port)"; ANTHROPIC_API_KEY=x "$T/lab/lab" dashboard --port "$D" 2>> "$T/all.out" & SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "127.0.0.1:$D/app.js" && break; sleep 0.1; done
U="http://127.0.0.1:$D"
get() { curl -s "$U$1" | tee -a "$T/all.out"; }
post() { local a="$1"; shift; curl -s -w '\n%{http_code}' "$@" "$U/login/$a" | tee -a "$T/all.out"; }
grep -q "chat agents.* Claude login: ended" <<<"$(get / | sed 's/&#x27;/'"'"'/g')" || fail "the overview does not say that the login ended"
page="$(get /login)"; TOK="$(grep -o "name=token value='[^']*'" <<<"$page" | head -n1 | cut -d"'" -f2)"
[ -n "$TOK" ] || fail "no sign-in form: $page"
curl -sI -X GET "$U/login" | grep -q "form-action 'self'" || fail "the browser would block the form"
curl -sI -X GET "$U/" | grep -q "form-action 'none'" || fail "forms are allowed on other pages"
[ "$(post start -d "token=wrong&target=agents" | tail -n1)" = 403 ] || fail "a form without the page's token was taken"
[ "$(post start -H 'Host: evil.example' --data-urlencode "token=$TOK" -d target=agents | tail -n1)" = 403 ] || fail "a foreign host name was taken"
! curl -s -H 'Host: evil.example' "$U/login" | grep -q 'name=token' || fail "the token is shown under a foreign host name"
curl -s -H 'Host: box.tail1.ts.net' "$U/login" | grep -q 'name=token' || fail "refused over Tailscale"
[ ! -e "$T/claude.homes" ] || fail "a refused request started a sign-in"
ok "only the dashboard's own page can start a sign-in"

act() { post "$1" --data-urlencode "token=$TOK" -d "target=$2" --data-urlencode "code=${3:-}" >/dev/null; }
act start agents; page="$(get /login)"
grep -q "href='https://claude.ai/oauth/authorize?state=[0-9]*&amp;x='" <<<"$page" && grep -q 'name=code' <<<"$page" || fail "no link and code field: $page"
act code agents 'oops'; grep -q 'name=code' <<<"$(get /login)" || fail "a code cut short ended the sign-in"
act code agents 'wrong-code#1'; page="$(get /login)"
grep -q 'Not signed in' <<<"$page" && ! grep -q 'wrong-code' <<<"$page" && grep -q 'SECRET-refresh-old' "$AG" || fail "a refused code: $page"
act start agents; act code agents 'good-code#1'
grep -q 'Signed in' <<<"$(get /login)" && grep -q SECRET-refresh-new "$AG" && grep -q new@example "$T/lab/secrets/chat-login/account.json" || fail "the agents' login was not replaced"
[ "$(stat -c %a "$AG")" = 600 ] && grep -q SECRET-refresh-old "$HOST" || fail "the login is readable by others, or the lab's own was touched"
! grep -qx "$HOME" "$T/claude.homes" && ! ls -d "$T"/lab/secrets/signin-* 2>/dev/null || fail "the sign-in's own home was not used, or was left behind"
act start lab; act code lab 'good-code#1'
grep -q SECRET-refresh-new "$HOST" && [ ! -e "$T/leaked" ] || fail "the lab's own login was not replaced, or an API key was passed on"
act control lab; grep -q '^respawn-pane -k -t lab-control:' "$T/tmux.calls" || fail "the control room was not restarted"
act start agents; act cancel agents; sleep 0.2; ! pgrep -f "$T/bin/claude" >/dev/null || fail "a cancelled sign-in still runs"
touch "$T/hollow"; cred "$AG" 20; act start agents; act code agents 'good-code#1'
grep -q 'old one is unchanged' <<<"$(get /login)" && grep -q SECRET-refresh-old "$AG" || fail "a sign-in that stored nothing replaced the login"
ok "a sign-in on the dashboard replaces a login only once it is complete, with no Claude signed in"

kill "$SERVER"; wait "$SERVER" 2>/dev/null || true
"$T/lab/lab" dashboard --bind 0.0.0.0 --port "$D" 2>/dev/null & SERVER=$!
for _ in $(seq 50); do curl -sf -o /dev/null "$U/app.js" && break; sleep 0.1; done
! get /login | grep -q 'name=token' || fail "signing in is offered on a dashboard that others can reach"
ok "no sign-in on a dashboard that listens beyond the machine"
! grep -q SECRET "$T/all.out" || fail "a credential was shown: $(grep -m1 SECRET "$T/all.out")"
ok "no credential in any output"
echo "all $passed tests passed"
