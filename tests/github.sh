#!/usr/bin/env bash
# Tests "./lab github visibility" and "./lab github delete": the lab changes a repository's
# visibility and deletes a repository on GitHub with its own token, so that nobody has to
# log in there. A stub curl stands for GitHub's API. Run: tests/github.sh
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
printf 'LAB_GITHUB_OWNER=Acme\nLAB_UPGRADE_PROJECT=kit\n' > "$L/lab.conf"

# GitHub: a repository is the folder $FAKE/<owner>/<repo> (names compared in lowercase), the
# file "private" in it says true or false. Files in $FAKE change its mood:
#   noadmin    the token reads repositories but may not change or delete them (403)
#   noadmin404 the same, answered as GitHub sometimes does, with 404
#   badtoken   401 for everything
#   locked     the organization forbids changing visibility (422)
#   moved      every repository answers 301
cat > "$T/curl" <<'STUB'
#!/usr/bin/env python3
import json, os, shutil, sys
fake = os.environ["FAKE"]
open(fake + "/last-stdin", "w").write(sys.stdin.read())
open(fake + "/calls", "a").write(" ".join(sys.argv[1:]) + "\n")
a = sys.argv[1:]; method = "GET"; body = ""; out = "/dev/null"; i = 0
while i < len(a) - 1:
    if a[i] == "-X": method = a[i + 1]; i += 1
    elif a[i] == "-d": body = a[i + 1]; i += 1
    elif a[i] == "-o": out = a[i + 1]; i += 1
    i += 1
path = a[-1][len("http://fake.invalid"):].split("?")[0]
mood = lambda m: os.path.exists(fake + "/" + m)
def answer(code, text=""):
    if text: open(out, "w").write(text)
    sys.stdout.write(str(code)); sys.exit(0)
if mood("badtoken"): answer(401, '{"message":"Bad credentials"}')
p = path.split("/")
if len(p) == 4 and p[1] == "repos":
    d = fake + "/" + p[2].lower() + "/" + p[3].lower()
    if not os.path.isdir(d): answer(404, '{"message":"Not Found"}')
    if mood("moved"): answer(301, '{"message":"Moved Permanently"}')
    describe = lambda: json.dumps({"full_name": open(d + "/name").read().strip(), "private": open(d + "/private").read().strip() == "true"})
    if method == "GET": answer(200, describe())
    if mood("noadmin"): answer(403, '{"message":"Must have admin rights to Repository."}')
    if mood("noadmin404"): answer(404, '{"message":"Not Found"}')
    if method == "PATCH":
        if mood("locked"): answer(422, '{"message":"Visibility change\\n is disabled by the organization."}')
        open(d + "/private", "w").write("true" if json.loads(body)["private"] else "false")
        answer(200, describe())
    if method == "DELETE": shutil.rmtree(d); answer(204)
answer(500)
STUB
chmod +x "$T/curl"

lab() { FAKE="$FAKE" LAB_CURL="$T/curl" LAB_DOCKER=/bin/false LAB_GITHUB_API=http://fake.invalid "$L/lab" "$@"; }
github_repo() { mkdir -p "$FAKE/$(echo "$1" | tr '[:upper:]' '[:lower:]')"; echo "$1" > "$FAKE/$(echo "$1" | tr '[:upper:]' '[:lower:]')/name"; echo "$2" > "$FAKE/$(echo "$1" | tr '[:upper:]' '[:lower:]')/private"; }
is() { cat "$FAKE/$1/private" 2>/dev/null || echo gone; }
changes() { grep -c -e '-X PATCH' -e '-X DELETE' "$FAKE/calls" 2>/dev/null || true; }
new_project() { mkdir -p "$L/projects/$1"; : > "$L/projects/$1/project.env"; }

github_repo Acme/site true; github_repo Acme/old true; github_repo Other/theirs true

# --- what is asked must be whole, and the token is needed
for bad in "" "visibility" "visibility Acme/site" "visibility Acme/site hidden" "visibility Acme/site public now" "delete" "delete Acme/site --yes" "rename Acme/site x"; do
  # shellcheck disable=SC2086
  if out="$(lab github $bad 2>&1)"; then fail "'lab github $bad' was accepted: $out"; fi
  [[ "$out" == *"usage: lab github visibility OWNER/REPO public|private | lab github delete OWNER/REPO"* ]] || fail "'lab github $bad' does not say how it is used: $out"
done
for bad in "site" "Acme/site.git" "https://github.com/Acme/site" "Acme/.." "Acme/a/b"; do
  if out="$(lab github delete "$bad" 2>&1)"; then fail "the name '$bad' was accepted: $out"; fi
  [[ "$out" == *"OWNER/REPO"* ]] || fail "a wrong name is not explained: $out"
done
if out="$(lab github delete Acme/old 2>&1)"; then fail "deleted without a token: $out"; fi
[[ "$out" == *secrets/github.env* ]] && [ ! -e "$FAKE/calls" ] || fail "without a token the refusal is unhelpful, or GitHub was called: $out"
(umask 077; echo "GITHUB_TOKEN=$TOKEN" > "$L/secrets/github.env")
chmod 644 "$L/secrets/github.env"
if out="$(lab github visibility Acme/site public 2>&1)"; then fail "used a token that others can read"; fi
chmod 600 "$L/secrets/github.env"
[ ! -e "$FAKE/calls" ] || fail "GitHub was called before the command was found whole"
ok "a command that is not whole, a wrong name or a missing token: usage, and nothing goes to GitHub"

# --- only under the lab's owner
for c in "visibility Other/theirs public" "delete Other/theirs"; do
  # shellcheck disable=SC2086
  if out="$(lab github $c 2>&1)"; then fail "'$c' was done outside the lab's owner: $out"; fi
  [[ "$out" == *"only under LAB_GITHUB_OWNER (Acme)"*"/Other/theirs/settings"* ]] || fail "the refusal outside the owner is unhelpful: $out"
done
[ ! -e "$FAKE/calls" ] && [ "$(is other/theirs)" = true ] || fail "GitHub was called for a repository of another owner"
sed -i '/^LAB_GITHUB_OWNER=/d' "$L/lab.conf"
if out="$(lab github delete Acme/old 2>&1)"; then fail "deleted without LAB_GITHUB_OWNER: $out"; fi
[[ "$out" == *"LAB_GITHUB_OWNER (not set)"* ]] && [ ! -e "$FAKE/calls" ] || fail "without an owner the refusal is unhelpful: $out"
echo 'LAB_GITHUB_OWNER=Acme' >> "$L/lab.conf"
ok "nothing is changed or deleted outside LAB_GITHUB_OWNER"

# --- visibility
out="$(lab github visibility acme/site public 2>&1)" || fail "making a repository public failed: $out"
[[ "$out" == *"acme/site is now PUBLIC on GitHub (it was private)"*"everyone"* ]] && [ "$(is acme/site)" = false ] || fail "public: not done, or not said: $out"
grep -q -- '-X PATCH .*-d {"private":false} http://fake.invalid/repos/acme/site$' "$FAKE/calls" || fail "the request is not PATCH /repos/OWNER/REPO with {\"private\":false}: $(cat "$FAKE/calls")"
n="$(changes)"
out="$(lab github visibility Acme/site public 2>&1)" || fail "a second 'public' failed: $out"
[[ "$out" == *"already public"*"nothing to change"* ]] && [ "$(changes)" = "$n" ] || fail "a repository that is public already was changed again: $out"
out="$(lab github visibility Acme/site private 2>&1)" || fail "making a repository private failed: $out"
[[ "$out" == *"Acme/site is now private on GitHub (it was public)"* ]] && [ "$(is acme/site)" = true ] || fail "private: not done, or not said: $out"
grep -q -- '-d {"private":true} ' "$FAKE/calls" || fail "the request for private is not {\"private\":true}"
ok "visibility makes a repository public or private, says what it was, and leaves one that is there already"

if grep -q "$TOKEN" "$FAKE/calls"; then fail "token passed on curl's command line"; fi
grep -q "$TOKEN" "$FAKE/last-stdin" || fail "token not sent to the API"
[[ "$out" != *"$TOKEN"* ]] || fail "the token was printed"
ok "the token stays out of arguments and output"

# --- a token that lacks the permission, or other refusals: said clearly, nothing changed
for m in noadmin noadmin404; do
  touch "$FAKE/$m"; code=403; [ "$m" = noadmin ] || code=404
  if out="$(lab github visibility Acme/site public 2>&1)"; then fail "$m: a refused change was reported as done: $out"; fi
  [[ "$out" == *"may not change the settings of Acme/site (HTTP $code"*"Administration: read and write"*"Nothing was changed: Acme/site is still private"*"/Acme/site/settings"* ]] || fail "$m: what the token lacks for visibility is not said: $out"
  if out="$(lab github delete Acme/old 2>&1)"; then fail "$m: a refused deletion was reported as done: $out"; fi
  [[ "$out" == *"may not delete Acme/old (HTTP $code"*"delete_repo"*"Administration: read and write"*"Nothing was deleted"*"/Acme/old/settings"* ]] || fail "$m: what the token lacks to delete is not said: $out"
  [[ "$out" != *"$TOKEN"* && "$out" != *"Traceback"* && "$out" != *"deleted the"* ]] || fail "$m: the failure is not clean: $out"
  rm "$FAKE/$m"
done
touch "$FAKE/noadmin"; out="$(lab github delete Acme/old 2>&1)" || true; rm "$FAKE/noadmin"
[[ "$out" == *"Must have admin rights to Repository."* ]] || fail "GitHub's own reason is not passed on: $out"
[ "$(is acme/site)" = true ] && [ "$(is acme/old)" = true ] || fail "something changed though the token was refused"
touch "$FAKE/locked"
if out="$(lab github visibility Acme/site public 2>&1)"; then fail "a change GitHub refused (422) was reported as done: $out"; fi
[[ "$out" == *"GitHub refused to make Acme/site public (HTTP 422: Visibility change is disabled by the organization.)"*"still private"* ]] || fail "a 422 is not explained on one line with GitHub's reason: $out"
rm "$FAKE/locked"; touch "$FAKE/badtoken"
for c in "visibility Acme/site public" "delete Acme/old"; do
  # shellcheck disable=SC2086
  if out="$(lab github $c 2>&1)"; then fail "a rejected token was reported as success: $out"; fi
  [[ "$out" == *"rejected the token"* ]] || fail "a rejected token is not explained: $out"
done
rm "$FAKE/badtoken"; touch "$FAKE/moved"
if out="$(lab github delete Acme/old 2>&1)"; then fail "a moved repository was reported as deleted: $out"; fi
[[ "$out" == *"renamed or moved"* ]] || fail "a moved repository is not explained: $out"
rm "$FAKE/moved"
mkdir "$T/tmp"; touch "$FAKE/noadmin"
TMPDIR="$T/tmp" lab github delete Acme/old >/dev/null 2>&1 || true; TMPDIR="$T/tmp" lab github visibility Acme/site public >/dev/null 2>&1 || true
rm "$FAKE/noadmin"; TMPDIR="$T/tmp" lab github visibility Acme/site private >/dev/null 2>&1 || fail "visibility failed"
[ -z "$(ls -A "$T/tmp")" ] || fail "GitHub's answers were left behind in the temporary folder: $(ls "$T/tmp")"
for c in "visibility Acme/nothing private" "delete Acme/nothing"; do
  # shellcheck disable=SC2086
  if out="$(lab github $c 2>&1)"; then fail "a repository that is not there was reported as done: $out"; fi
  [[ "$out" == *"Acme/nothing does not exist on GitHub, or the token"*"does not reach it"*"nothing was changed"* ]] || fail "a missing repository is not explained: $out"
done
[ "$(is acme/site)" = true ] && [ "$(is acme/old)" = true ] || fail "a failed command changed something"
ok "a token without the permission, a refusal by GitHub and a missing repository are said clearly, and nothing changes"

# --- delete
new_project demo; new_project reader; new_project kit
mkdir -p "$K/demo" "$K/reader" "$K/kit"
printf 'write Acme/demo\npush Acme/Old\n' > "$K/demo/repos"; printf 'write Acme/reader\nread acme/old\n' > "$K/reader/repos"; printf 'write Acme/the-kit\n' > "$K/kit/repos"
github_repo Acme/demo false; github_repo Acme/the-kit false
cp -r "$L/projects" "$T/before"; cp -r "$K" "$T/keys-before"
out="$(lab github delete Acme/old 2>&1)" || fail "deleting a repository failed: $out"
[[ "$out" == *"deleted the private repository Acme/old on GitHub"*"Nothing in the lab was deleted"* ]] && [ "$(is acme/old)" = gone ] || fail "delete: not done, or not said: $out"
grep -q -- '-X DELETE .*http://fake.invalid/repos/Acme/old$' "$FAKE/calls" || fail "the request is not DELETE /repos/OWNER/REPO"
[[ "$out" == *"project demo pushes to Acme/old"*"./lab key demo --write Acme/Old --add"* && "$out" == *"project reader has a key to read Acme/old"* ]] || fail "the projects that used the repository are not named: $out"
[[ "$out" != *"project kit"* ]] || fail "a project that does not use the repository is named: $out"
diff -r "$L/projects" "$T/before" >/dev/null && diff -r "$K" "$T/keys-before" >/dev/null || fail "deleting on GitHub changed a project or a key in the lab"
[ "$(is acme/site)" = true ] && [ "$(is acme/demo)" = false ] || fail "another repository was touched"
out="$(lab github delete Acme/demo 2>&1)" || fail "deleting a project's code repository failed: $out"
[[ "$out" == *"deleted the public repository Acme/demo"*"project demo pushes to Acme/demo"*"./lab key demo --add"* ]] && [ -d "$L/projects/demo" ] || fail "deleting a project's code repository: $out"
if out="$(lab github delete Acme/demo 2>&1)"; then fail "deleting what is gone was reported as done: $out"; fi
ok "delete removes the repository on GitHub only, and names the projects that pushed to it or read it"

# --- the repository the lab itself is installed from is not deleted
n="$(changes)"
if out="$(lab github delete acme/The-Kit 2>&1)"; then fail "the lab's own repository was deleted: $out"; fi
[[ "$out" == *"installed and upgraded from"*"on GitHub"* ]] && [ "$(is acme/the-kit)" = false ] && [ "$(changes)" = "$n" ] || fail "the refusal for the lab's own repository is unhelpful: $out"
out="$(lab github visibility Acme/the-kit private 2>&1)" || fail "the visibility of the lab's own repository could not be changed: $out"
rm -rf "$K/kit"; github_repo Acme/elsewhere true; github_repo Acme/Installed true
git init -q "$L"; git -C "$L" remote add origin git@github.com:Acme/Installed.git; git -C "$L" remote add pub https://github.com/Acme/elsewhere.git
n="$(changes)"
for r in Acme/elsewhere acme/installed; do
  if out="$(LAB_UPGRADE_PUSH=pub lab github delete "$r" 2>&1)"; then fail "the lab's own repository ($r), known without a key, was deleted: $out"; fi
  [[ "$out" == *"installed and upgraded from"* ]] || fail "the refusal for $r is unhelpful: $out"
done
[ "$(changes)" = "$n" ] && [ "$(is acme/elsewhere)" = true ] && [ "$(is acme/installed)" = true ] || fail "GitHub was asked to delete the lab's own repository"
ok "the repository the lab is upgraded from can be made private or public, but not deleted here"

# --- the human approves both, and the control room is told so
python3 - "$SRC/.claude/settings.json" <<'PY' || fail "settings.json: ./lab github no longer asks the human"
import json, sys
p = json.load(open(sys.argv[1]))["permissions"]
assert "Bash(./lab github *)" in p["ask"]
assert "Read(./secrets/**)" in p["deny"]
PY
for w in 'lab github visibility' 'lab github delete'; do
  grep -q "$w" "$SRC/.claude/skills/lab-github/SKILL.md" && grep -q "$w" "$SRC/README.md" && lab help 2>&1 | grep -q "$w" || fail "'$w' is missing from the control room's skill lab-github, README.md or the usage"
done
grep -q '`./lab github`' "$SRC/CLAUDE.md" && grep -q '`./lab github visibility` and `delete`' "$SRC/CLAUDE.md" || fail "CLAUDE.md: ./lab github is missing from the table of skills or from the commands that ask for approval"
ok "both ask for the human's approval, and the instructions and usage say how"

echo "PASS $passed/8"
