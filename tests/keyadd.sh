#!/usr/bin/env bash
# Tests "./lab key <name> --add": the lab puts a project's deploy keys on GitHub with its own
# token, and creates the repository when it is missing. A stub curl stands for GitHub's API
# and keeps each repository's deploy keys in a file. Run: tests/keyadd.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
FAKE="$T/github"
TOKEN=test-token-123

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

L="$T/lab"; K="$L/secrets/keys"
mkdir -p "$L/secrets" "$L/projects" "$FAKE"
cp "$SRC/lab" "$L/"
printf 'LAB_GITHUB_OWNER=Acme\n' > "$L/lab.conf"

# GitHub: a repository is the folder $FAKE/<owner>/<repo> (names compared in lowercase, as
# GitHub does), its deploy keys the file keys.json in it. Files in $FAKE change its mood:
#   noscope      the token may read repositories but not their deploy keys (403)
#   nocreate     the token may not create repositories (403)
#   hidden       the token sees no repository at all (404), though they exist
#   badtoken     401 for everything
#   useraccount  the owner is a user, not an organization
cat > "$T/curl" <<'STUB'
#!/usr/bin/env python3
import json, os, sys
fake = os.environ["FAKE"]
open(fake + "/last-stdin", "w").write(sys.stdin.read())
open(fake + "/calls", "a").write(" ".join(sys.argv[1:]) + "\n")
a = sys.argv[1:]; method = "GET"; body = ""; out = "/dev/null"; i = 0
while i < len(a) - 1:
    if a[i] == "-X": method = a[i + 1]; i += 1
    elif a[i] == "-d": body = a[i + 1]; i += 1
    elif a[i] == "-o": out = a[i + 1]; i += 1
    i += 1
path = a[-1][len("http://fake.invalid"):].split("?")[0].lower()
mood = lambda m: os.path.exists(fake + "/" + m)
def answer(code, text=""):
    if text: open(out, "w").write(text)
    sys.stdout.write(str(code)); sys.exit(0)
def keys_of(d):
    f = d + "/keys.json"
    return json.load(open(f)) if os.path.exists(f) else []
def create(owner):
    if mood("nocreate"): answer(403)
    d = fake + owner + "/" + json.loads(body)["name"].lower()
    if os.path.isdir(d): answer(422)
    os.makedirs(d); open(d + "/body", "w").write(body); answer(201)
if mood("badtoken"): answer(401)
p = path.split("/")
if method == "POST" and len(p) == 4 and p[1] == "orgs" and p[3] == "repos":
    if mood("useraccount"): answer(404)
    create("/" + p[2])
if method == "POST" and path == "/user/repos": create("/acme")
if len(p) >= 4 and p[1] == "repos":
    d = fake + "/" + p[2] + "/" + p[3]
    if mood("hidden") or not os.path.isdir(d): answer(404)
    if len(p) == 4 and method == "GET": answer(200)
    if len(p) == 5 and p[4] == "keys":
        if mood("noscope"): answer(403, '{"message":"Resource not accessible by personal access token"}')
        if method == "GET": answer(200, json.dumps(keys_of(d)))
        new = json.loads(body); new["key"] = " ".join(new["key"].split()[:2])   # GitHub drops the comment
        for root, _, files in os.walk(fake):
            if "keys.json" in files and any(k["key"] == new["key"] for k in keys_of(root)): answer(422)
        json.dump(keys_of(d) + [new], open(d + "/keys.json", "w")); answer(201)
answer(500)
STUB
chmod +x "$T/curl"

lab() { FAKE="$FAKE" LAB_CURL="$T/curl" LAB_DOCKER=/bin/false LAB_GITHUB_API=http://fake.invalid "$L/lab" "$@"; }
new_project() { mkdir -p "$L/projects/$1"; git init -q --bare -b main "$L/projects/$1/upstream.git"; : > "$L/projects/$1/project.env"; }
keys_on() { cat "$FAKE/$1/keys.json" 2>/dev/null || echo "[]"; }
field() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[int(sys.argv[2])][sys.argv[3]])' "$FAKE/$1/keys.json" "$2" "$3"; }
posts() { grep -c -- '-X POST' "$FAKE/calls" || true; }

new_project demo

# --- without the lab's token nothing is tried, and by hand stays as it was
if out="$(lab key demo --add 2>&1)"; then fail "added a key without a token: $out"; fi
[[ "$out" == *secrets/github.env* ]] && [ ! -e "$FAKE/calls" ] || fail "without a token the refusal is unhelpful, or GitHub was called: $out"
out="$(lab key demo 2>&1)" || fail "lab key failed: $out"
[[ "$out" == *"settings/keys/new"* && "$out" != *"--add"* ]] || fail "without a token the steps by hand are not what is offered: $out"
if out="$(lab key demo --public 2>&1)"; then fail "--public was accepted without --add"; fi
(umask 077; echo "GITHUB_TOKEN=$TOKEN" > "$L/secrets/github.env")
chmod 644 "$L/secrets/github.env"
if out="$(lab key demo --add 2>&1)"; then fail "used a token that others can read"; fi
chmod 600 "$L/secrets/github.env"
out="$(lab key demo 2>&1)" || fail "lab key failed: $out"
[[ "$out" == *"settings/keys/new"* && "$out" == *"./lab key demo --add"*"approve"* ]] || fail "with a token, the lab does not offer to do the steps itself: $out"
[ ! -e "$FAKE/calls" ] || fail "lab key without --add called GitHub"
ok "--add needs the lab's token, private; without --add nothing goes to GitHub"

# --- the repository is missing: created private, the key added with write access
pub="$(cat "$K/demo/pub/Acme.demo")"; priv="$(sed -n 2p "$K/demo/Acme.demo")"
out="$(lab key demo --add 2>&1)" || fail "lab key --add failed: $out"
[[ "$out" == *"created private repository Acme/demo"* && "$out" == *"added the key of demo to Acme/demo, with write access"* && "$out" == *"./lab ask demo"* ]] \
  || fail "what was done on GitHub is not said: $out"
grep -q '"private":true' "$FAKE/acme/demo/body" || fail "the repository was not created private"
[ "$(field acme/demo 0 key)" = "$(echo "$pub" | cut -d' ' -f1,2)" ] && [ "$(field acme/demo 0 read_only)" = False ] && [ "$(field acme/demo 0 title)" = "agent-lab demo" ] \
  || fail "the key on GitHub is not the project's public key with write access: $(keys_on acme/demo)"
[[ "$out" != *"$pub"* && "$out" != *"settings/keys/new"* ]] || fail "the steps by hand are still printed when the lab did them: $out"
ok "--add creates the missing repository, private, and adds the key with write access"

if grep -q "$TOKEN" "$FAKE/calls"; then fail "token passed on curl's command line"; fi
grep -q "$TOKEN" "$FAKE/last-stdin" || fail "token not sent to the API"
[[ "$out" != *"$TOKEN"* && "$out" != *"$priv"* ]] || fail "the token or the private key was printed"
! grep -qF "$priv" "$FAKE/calls" "$FAKE/last-stdin" || fail "the private key was sent to GitHub"
ok "the token stays out of arguments and output, and the private key stays on the server"

# --- again: the key is found, nothing is added
n="$(posts)"
out="$(lab key demo --add 2>&1)" || fail "a second --add failed: $out"
[[ "$out" == *"already on Acme/demo, with write access: nothing to add"* ]] && [ "$(posts)" = "$n" ] && [ "$(keys_on acme/demo | grep -o '"key"' | wc -l)" = 1 ] \
  || fail "a key that is on GitHub was added again, or is not said to be there: $out"
ok "a key that is already added is left alone, and said to be there"

# --- a read key: added read-only; its repository is never created
mkdir -p "$FAKE/other/tools.x"
out="$(lab key demo --read Other/tools.x --add 2>&1)" || fail "lab key --read --add failed: $out"
[[ "$out" == *"added the read key of demo to Other/tools.x, read-only"* && "$out" == *"already on Acme/demo"* ]] || fail "the read key is not said to be added: $out"
[ "$(field other/tools.x 0 read_only)" = True ] && [ "$(field other/tools.x 0 title)" = "agent-lab demo (read)" ] || fail "the read key can write: $(keys_on other/tools.x)"
if out="$(lab key demo --read Other/missing --add 2>&1)"; then fail "a read key for a repository that is not there was reported as added: $out"; fi
[[ "$out" == *"Other/missing does not exist on GitHub, or the token"*"by hand"* ]] && [ ! -e "$FAKE/other/missing" ] || fail "a repository to read was created, or the refusal is unhelpful: $out"
[[ "$out" == *"already on Acme/demo"*"already on Other/tools.x"* ]] || fail "one key that failed kept the others from being looked at: $out"
ok "a read key is added read-only, and a repository that is only read is never created"

# --- a second repository to push to: created private when missing, its own key with write access
sed -i '/^read Other\/missing$/d' "$K/demo/repos"   # the read key that could not be added above
n="$(posts)"
out="$(lab key demo --write Acme/demo-data --add 2>&1)" || fail "lab key --write --add failed: $out"
[[ "$out" == *"created private repository Acme/demo-data"*"added the key of demo to Acme/demo-data, with write access"* && "$out" == *"already on Acme/demo, with write access"* ]] \
  || fail "what was done for the second repository is not said: $out"
[[ "$out" == *"can now push to Acme/demo and Acme/demo-data"*"./lab ask demo"* ]] || fail "the repositories the agent can push to are not both named: $out"
grep -q '"private":true' "$FAKE/acme/demo-data/body" || fail "the second repository was not created private"
[ "$(field acme/demo-data 0 key)" = "$(cut -d' ' -f1,2 "$K/demo/pub/Acme.demo-data")" ] && [ "$(field acme/demo-data 0 read_only)" = False ] && [ "$(field acme/demo-data 0 key)" != "$(field acme/demo 0 key)" ] \
  || fail "the key on the second repository is not its own key with write access: $(keys_on acme/demo-data)"
[ "$(posts)" = "$((n + 2))" ] && [ "$(keys_on acme/demo | grep -o '"key"' | wc -l)" = 1 ] || fail "--write --add did more than create one repository and add one key"
[[ "$out" != *"$(sed -n 2p "$K/demo/Acme.demo-data")"* && "$out" != *"$TOKEN"* ]] || fail "the token or the private key was printed"
n="$(posts)"
out="$(lab key demo --write Acme/demo-data --add 2>&1)" || fail "a second --write --add failed: $out"
[[ "$out" == *"already on Acme/demo-data, with write access: nothing to add"* ]] && [ "$(posts)" = "$n" ] || fail "a second --write --add added something again: $out"
if out="$(lab key demo --write Partner/data --add 2>&1)"; then fail "a missing second repository of another owner was reported as done: $out"; fi
[[ "$out" == *"creates repositories only under LAB_GITHUB_OWNER (Acme)"* ]] && [ ! -e "$FAKE/partner" ] || fail "a second repository was created outside the lab's owner: $out"
mkdir -p "$FAKE/partner/data"
out="$(lab key demo --write Partner/data --add 2>&1)" || fail "--write --add failed for an existing repository of another owner: $out"
[ "$(field partner/data 0 read_only)" = False ] || fail "the key on another owner's existing repository cannot write"
ok "--write --add creates the second repository private under the lab's owner and adds its own key with write access"

# --- a key that is there with the wrong access is not taken for done
python3 - "$FAKE/acme/demo/keys.json" <<'PY'
import json, sys
k = json.load(open(sys.argv[1])); k[0]["read_only"] = True; json.dump(k, open(sys.argv[1], "w"))
PY
new_project solo; mkdir -p "$FAKE/acme/solo"
lab key solo >/dev/null 2>&1; spub="$(cut -d' ' -f1,2 "$K/solo/pub/Acme.solo")"
printf '[{"key":"%s","read_only":true}]' "$spub" > "$FAKE/acme/solo/keys.json"
if out="$(lab key solo --add 2>&1)"; then fail "a key without write access was taken for added: $out"; fi
[[ "$out" == *"without write access"*"/Acme/solo/settings/keys"* ]] || fail "a key added read-only by mistake is not explained: $out"
printf '[]' > "$FAKE/acme/solo/keys.json"; mkdir -p "$FAKE/acme/elsewhere"; printf '[{"key":"%s","read_only":false}]' "$spub" > "$FAKE/acme/elsewhere/keys.json"
if out="$(lab key solo --add 2>&1)"; then fail "a key in use on another repository was reported as added: $out"; fi
[[ "$out" == *"HTTP 422"*"another repository"* ]] || fail "a key in use elsewhere is not explained: $out"
rm -rf "$FAKE/acme/elsewhere"
python3 - "$FAKE/acme/demo/keys.json" <<'PY'
import json, sys
k = json.load(open(sys.argv[1])); k[0]["read_only"] = False; json.dump(k, open(sys.argv[1], "w"))
PY
ok "a key with the wrong access, or in use on another repository, is reported and not taken for done"

# --- a token without the needed permission
touch "$FAKE/noscope"
if out="$(lab key solo --add 2>&1)"; then fail "a token that may not manage deploy keys was reported as success: $out"; fi
[[ "$out" == *"may not manage the deploy keys of Acme/solo (HTTP 403)"*"Administration: read and write"*"./lab key solo prints it"* ]] \
  || fail "a token without the permission is not explained, with the way by hand: $out"
[[ "$out" != *"can now push"* && "$out" != *"$TOKEN"* && "$out" != *"Traceback"* ]] || fail "the failure is not clean: $out"
[ "$(keys_on acme/solo)" = "[]" ] || fail "something was added without the permission"
rm "$FAKE/noscope"
new_project fresh; touch "$FAKE/nocreate"
if out="$(lab key fresh --add 2>&1)"; then fail "a token that may not create repositories was reported as success: $out"; fi
[[ "$out" == *"GitHub refused to create Acme/fresh (HTTP 403)"*"/new"* ]] && [ ! -e "$FAKE/acme/fresh" ] || fail "a token that may not create is not explained: $out"
[ -s "$K/fresh/Acme.fresh" ] || fail "the key made before the failure was thrown away"
rm "$FAKE/nocreate"; touch "$FAKE/hidden"
if out="$(lab key demo --add 2>&1)"; then fail "a repository the token cannot see was reported as done: $out"; fi
[[ "$out" == *"Acme/demo exists on GitHub, but the token"*"does not reach it"* ]] || fail "an existing repository outside the token's reach is not explained: $out"
rm "$FAKE/hidden"; touch "$FAKE/badtoken"
if out="$(lab key demo --add 2>&1)"; then fail "a rejected token was reported as success: $out"; fi
[[ "$out" == *"rejected the token"* ]] || fail "a rejected token is not explained: $out"
rm "$FAKE/badtoken"
ok "a token without the permission, or rejected, fails cleanly, says what it needs and changes nothing"

# --- what is created, and where
out="$(lab key fresh --add --public 2>&1)" || fail "lab key --add --public failed: $out"
[[ "$out" == *"created PUBLIC repository Acme/fresh"* ]] && grep -q '"private":false' "$FAKE/acme/fresh/body" || fail "--public did not create a public repository: $out"
new_project away
if out="$(lab key away --repo Someone/thing --add 2>&1)"; then fail "a missing repository of another owner was reported as done: $out"; fi
[[ "$out" == *"creates repositories only under LAB_GITHUB_OWNER (Acme)"* ]] && [ ! -e "$FAKE/someone" ] && [ "$(posts)" = "$(grep -c -- '-X POST' "$FAKE/calls")" ] \
  || fail "a repository was created outside the lab's owner, or the refusal is unhelpful: $out"
! grep -q 'POST.*someone' "$FAKE/calls" || fail "the lab tried to create a repository under another owner"
new_project mine; touch "$FAKE/useraccount"
out="$(lab key mine --add 2>&1)" || fail "--add failed when the owner is a user account: $out"
[ -d "$FAKE/acme/mine" ] && [ "$(field acme/mine 0 read_only)" = False ] || fail "no repository or key under a user account: $out"
rm "$FAKE/useraccount"
ok "--public makes the new repository public, and nothing is created outside the lab's owner"

# --- a repository deleted on GitHub is not made again as a side effect of another command
rm -rf "$FAKE/acme/demo"   # the human deleted the code's repository on GitHub
n="$(posts)"
out="$(lab repo demo add Acme/extra --add 2>&1)" || fail "adding a repository failed because another one is gone from GitHub: $out"
[ ! -e "$FAKE/acme/demo" ] || fail "the code's repository, deleted on GitHub, was created again by 'repo add OTHER --add'"
[ -d "$FAKE/acme/extra" ] && [ "$(field acme/extra 0 read_only)" = False ] && [ "$(posts)" = "$((n + 2))" ] || fail "the repository being added was not created with its key, or more was done: $out"
[[ "$out" == *"note: Acme/demo, which demo pushes its code to, is not on GitHub"*"does not create it"*"./lab key demo --add"* ]] || fail "the missing code repository is not named with the command that creates it: $out"
[[ "$out" == *"can now push to Acme/demo-data and Partner/data and Acme/extra:"* ]] || fail "the repository that is gone is still listed as one the agent can push to: $out"
rm -rf "$FAKE/acme/demo-data"; n="$(posts)"
out="$(lab key demo --add 2>&1)" || fail "lab key --add failed: $out"
[[ "$out" == *"created private repository Acme/demo"* && "$out" == *"note: Acme/demo-data, which demo also pushes to, is not on GitHub"*"./lab key demo --write Acme/demo-data --add"* ]] || fail "'key --add' does not create the code's repository again, or does not name the other missing one: $out"
[ -d "$FAKE/acme/demo" ] && [ ! -e "$FAKE/acme/demo-data" ] && [ "$(posts)" = "$((n + 2))" ] || fail "'key --add' created a second repository that was deleted on GitHub"
out="$(lab key demo --write Acme/demo-data --add 2>&1)" || fail "naming the missing repository failed: $out"
[ -d "$FAKE/acme/demo-data" ] && [[ "$out" == *"created private repository Acme/demo-data"* && "$out" != *"note:"* ]] || fail "a missing repository is not created when the command names it: $out"
out="$(lab key demo --write Acme/later 2>&1)" || fail "lab key --write failed: $out"
[[ "$out" == *"./lab key demo --write Acme/later --add (you are asked to approve it; it creates Acme/later"* ]] || fail "the offer to add a second repository's key names a command that would not create it: $out"
rm -rf "$FAKE/acme/demo"
out="$(lab key demo --read Other/tools.x --add 2>&1)" || fail "a read key's --add failed because the code's repository is gone: $out"
[ ! -e "$FAKE/acme/demo" ] && [ ! -e "$FAKE/acme/later" ] || fail "'--read X --add' created a repository"
lab key demo --add >/dev/null 2>&1 || fail "the code's repository could not be created again"
sed -i '/^push Acme\/later$/d' "$K/demo/repos"
ok "only the repository a command is about is created: one deleted on GitHub stays deleted, and is named"

# --- the human approves it, and the control room is told so
python3 - "$SRC/.claude/settings.json" <<'PY' || fail "settings.json: ./lab key --add no longer asks the human"
import json, sys
p = json.load(open(sys.argv[1]))["permissions"]
assert "Bash(./lab key *--add*)" in p["ask"]
assert "Read(./secrets/**)" in p["deny"]
PY
grep -q 'lab key <name> --add' "$SRC/.claude/skills/lab-github/SKILL.md" && grep -q 'lab key <name> --add' "$SRC/README.md" && lab help 2>&1 | grep -q 'lab key <name> --add' \
  || fail "--add is missing from the control room's skill lab-github, README.md or the usage"
grep -q 'lab key <name> --write' "$SRC/.claude/skills/lab-github/SKILL.md" && grep -q 'lab key <name> --write' "$SRC/README.md" && lab help 2>&1 | grep -q 'lab key <name> --write' \
  || fail "--write is missing from the control room's skill lab-github, README.md or the usage"
grep -q 'key $PROJECT --add' "$SRC/worker/loop.sh" || fail "the chat agent is not told that the lab can add its key"
ok "adding a key asks for the human's approval, and the instructions and usage say how"

echo "PASS $passed/11"
