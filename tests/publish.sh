#!/usr/bin/env bash
# Tests "./lab publish" against a fake GitHub: a stub curl for the API and a local
# directory in place of https://github.com. Run: tests/publish.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The repositories made here must not take on the caller's git settings (in an agent's
# container: the lab's commit hook, which would rewrite the messages under test).
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
FAKE="$T/github"
TOKEN=test-token-123
G=(git -c user.name=t -c user.email=t@example.invalid -c init.defaultBranch=main)

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets" "$T/lab/projects" "$FAKE"
cp "$SRC/lab" "$SRC/LICENSE" "$T/lab/"
printf 'LAB_GITHUB_OWNER=acme\nLAB_PUBLISH_LICENSE=LICENSE\n' > "$T/lab/lab.conf"

# The stub answers like the three API calls publish makes and logs what it was given.
cat > "$T/curl" <<'STUB'
#!/usr/bin/env bash
method=GET body=
cat > "$FAKE/last-stdin"
echo "$*" >> "$FAKE/calls"
while [ $# -gt 1 ]; do
  case "$1" in
    -X) method="$2"; shift ;;
    -d) body="$2"; shift ;;
  esac
  shift
done
path="${1#http://fake.invalid}"
case "$method $path" in
  "GET /repos/"*) if [ -d "$FAKE/${path#/repos/}.git" ]; then printf 200; else printf 404; fi ;;
  "POST /orgs/"*"/repos")
    owner="${path#/orgs/}"; owner="${owner%/repos}"
    name="$(printf '%s' "$body" | sed 's/.*"name":"\([^"]*\)".*/\1/')"
    git init -q --bare -b main "$FAKE/$owner/$name.git"
    printf '%s\n' "$body" > "$FAKE/$owner/$name.body"
    printf 201 ;;
  *) printf 500 ;;
esac
STUB
chmod +x "$T/curl"

lab() { FAKE="$FAKE" LAB_CURL="$T/curl" LAB_GITHUB_API=http://fake.invalid LAB_GITHUB_URL="$FAKE" "$T/lab/lab" "$@"; }

new_project() { # new_project <name>: a shared repo with one commit, as "lab new" leaves it
  local p="$T/lab/projects/$1"
  mkdir -p "$p"
  git init -q --bare -b main "$p/upstream.git"
  "${G[@]}" clone -q "$p/upstream.git" "$T/seed-$1" 2>/dev/null
  echo hello > "$T/seed-$1/README.md"
  "${G[@]}" -C "$T/seed-$1" add -A
  "${G[@]}" -C "$T/seed-$1" commit -q -m first
  "${G[@]}" -C "$T/seed-$1" push -q origin HEAD:main
  : > "$p/project.env"
}

new_project demo

out="$(lab publish demo 2>&1)" && fail "published without a token: $out"
[[ "$out" == *secrets/github.env* ]] || fail "unhelpful message without a token: $out"
ok "refuses without secrets/github.env"

(umask 077; echo "GITHUB_TOKEN=$TOKEN" > "$T/lab/secrets/github.env")

# A hook planted by an agent in the shared repo must not run during the push.
printf '#!/bin/sh\necho "$GITHUB_TOKEN" > "%s/leaked"\n' "$T" > "$T/lab/projects/demo/upstream.git/hooks/pre-push"
chmod +x "$T/lab/projects/demo/upstream.git/hooks/pre-push"

out="$(lab publish demo 2>&1)" || fail "publish failed: $out"
[ -d "$FAKE/acme/demo.git" ] || fail "repository not created"
grep -q '"private":true' "$FAKE/acme/demo.body" || fail "repository not private by default"
ok "creates a private repository by default"

[ "$(git -C "$FAKE/acme/demo.git" rev-parse main)" = "$(git -C "$T/lab/projects/demo/upstream.git" rev-parse main)" ] \
  || fail "published main differs from the project's main"
git -C "$FAKE/acme/demo.git" cat-file -e main:README.md || fail "project files missing"
ok "pushes the project's main branch"

git -C "$FAKE/acme/demo.git" cat-file -e main:LICENSE || fail "no LICENSE added"
ok "adds the license when the project has none"

[ ! -e "$T/leaked" ] || fail "a hook from the shared repo ran with the token"
if grep -q "$TOKEN" "$FAKE/calls"; then fail "token passed on curl's command line"; fi
grep -q "$TOKEN" "$FAKE/last-stdin" || fail "token not sent to the API"
[[ "$out" != *"$TOKEN"* ]] || fail "token printed"
if grep -rq "$TOKEN" "$T/lab/projects/demo/view/.git/config" "$T/lab/projects/demo/project.env"; then fail "token stored in the project"; fi
ok "keeps the token out of arguments, output, hooks and git config"

grep -q "^PUBLISHED=$FAKE/acme/demo$" "$T/lab/projects/demo/project.env" || fail "PUBLISHED not recorded"
before="$(git -C "$FAKE/acme/demo.git" rev-parse main)"
out="$(lab publish demo 2>&1)" || fail "second publish failed: $out"
[ "$(git -C "$FAKE/acme/demo.git" rev-parse main)" = "$before" ] || fail "second publish changed history"
[ "$(git -C "$FAKE/acme/demo.git" rev-list --count main)" = 2 ] || fail "license added twice"
ok "publishing again is harmless"

new_project open
echo "my own terms" > "$T/seed-open/LICENSE.md"
"${G[@]}" -C "$T/seed-open" add -A
"${G[@]}" -C "$T/seed-open" commit -q -m license
"${G[@]}" -C "$T/seed-open" push -q origin HEAD:main
out="$(lab publish open --public 2>&1)" || fail "publish --public failed: $out"
grep -q '"private":false' "$FAKE/acme/open.body" || fail "--public did not create a public repository"
git -C "$FAKE/acme/open.git" cat-file -e main:LICENSE 2>/dev/null && fail "license added over the project's own"
ok "--public creates a public repository and keeps the project's own license"

# A project that came from a repository the lab did not create ("--from"): publishing goes
# to the repository named like the project, as it is, and never overwrites what it holds.
new_project theirs
echo "their terms" > "$T/seed-theirs/LICENSE"
"${G[@]}" -C "$T/seed-theirs" add -A
"${G[@]}" -C "$T/seed-theirs" commit -q -m "their license"
"${G[@]}" -C "$T/seed-theirs" push -q origin HEAD:main
mkdir -p "$FAKE/acme"; git clone -q --bare "$T/lab/projects/theirs/upstream.git" "$FAKE/acme/theirs.git"
echo "from an agent" > "$T/seed-theirs/work.txt"
"${G[@]}" -C "$T/seed-theirs" add -A
"${G[@]}" -C "$T/seed-theirs" commit -q -m "agent work"
"${G[@]}" -C "$T/seed-theirs" push -q origin HEAD:main
out="$(lab publish theirs 2>&1)" || fail "publishing to a repository that was already there failed: $out"
[[ "$out" == *"acme/theirs exists on GitHub"* ]] && [ ! -e "$FAKE/acme/theirs.body" ] || fail "an existing repository was created again: $out"
[ "$(git -C "$FAKE/acme/theirs.git" rev-parse main)" = "$(git -C "$T/lab/projects/theirs/upstream.git" rev-parse main)" ] \
  || fail "the new commits did not reach the existing repository"
"${G[@]}" clone -q "$FAKE/acme/theirs.git" "$T/elsewhere" 2>/dev/null
echo "pushed from a laptop" > "$T/elsewhere/laptop.txt"
"${G[@]}" -C "$T/elsewhere" add -A
"${G[@]}" -C "$T/elsewhere" commit -q -m "laptop work"
"${G[@]}" -C "$T/elsewhere" push -q origin HEAD:main
there="$(git -C "$FAKE/acme/theirs.git" rev-parse main)"
echo "more" >> "$T/seed-theirs/work.txt"
"${G[@]}" -C "$T/seed-theirs" commit -q -am "more agent work"
"${G[@]}" -C "$T/seed-theirs" push -q origin HEAD:main
if out="$(lab publish theirs 2>&1)"; then fail "published over commits the project does not have: $out"; fi
[[ "$out" == *"push to acme/theirs failed"* ]] && [ "$(git -C "$FAKE/acme/theirs.git" rev-parse main)" = "$there" ] \
  || fail "commits made on GitHub were overwritten or the refusal is not explained: $out"
ok "publishes into a repository that already existed, and refuses when it holds commits the project lacks"

# The lab remembers where a copy came from: it makes no new repository for it unasked, and
# never puts its own license into it.
new_project copied
echo "SOURCE=$FAKE/someone/original.git" >> "$T/lab/projects/copied/project.env"
if out="$(lab publish copied 2>&1)"; then fail "a copy of another repository became a new repository unasked: $out"; fi
[[ "$out" == *"copied from another repository ($FAKE/someone/original.git)"*"./lab publish copied --create"* ]] && [ ! -e "$FAKE/acme/copied.body" ] \
  || fail "the refusal does not name the source and the way on, or the repository was created: $out"
out="$(lab publish copied --create 2>&1)" || fail "publish --create failed: $out"
grep -q '"private":true' "$FAKE/acme/copied.body" || fail "--create did not create a private repository"
git -C "$FAKE/acme/copied.git" cat-file -e main:LICENSE 2>/dev/null && fail "the lab's license was added to a copied project"
# Back to where it came from: the repository is there, under the lab's owner and the project's name.
new_project back
mkdir -p "$FAKE/acme"; git clone -q --bare "$T/lab/projects/back/upstream.git" "$FAKE/acme/back.git"
echo "SOURCE=\"$FAKE/Acme/Back.git/\"" >> "$T/lab/projects/back/project.env"
echo more > "$T/seed-back/more.txt"; "${G[@]}" -C "$T/seed-back" add -A; "${G[@]}" -C "$T/seed-back" commit -q -m more; "${G[@]}" -C "$T/seed-back" push -q origin HEAD:main
out="$(lab publish back 2>&1)" || fail "publishing back to where the copy came from failed: $out"
[ "$(git -C "$FAKE/acme/back.git" log -1 --format=%s main)" = more ] || fail "the new commit did not go back to the source, or a license was put on top: $(git -C "$FAKE/acme/back.git" log --format=%s main)"
# An address that is not plain is not kept, but the project stays a copy; a token is never kept.
cp -r "$SRC/templates" "$T/lab/"; mkdir "$T/with space"; "${G[@]}" clone -q "$T/lab/projects/back/upstream.git" "$T/with space/repo" 2>/dev/null
out="$(LAB_DOCKER=/bin/true lab new spaced --spec "$T/lab/LICENSE" --from "$T/with space/repo" --no-start 2>&1)" || fail "lab new --from a path with a space failed: $out"
grep -qx 'SOURCE=unknown' "$T/lab/projects/spaced/project.env" || fail "a copy whose address cannot be kept is no longer known as a copy: $(cat "$T/lab/projects/spaced/project.env")"
if out="$(lab publish spaced 2>&1)"; then fail "a copy with an unknown source became a new repository unasked: $out"; fi
[[ "$(lab source spaced 2>&1)" == *"address was not kept"* ]] || fail "lab source does not say what is known about a copy"
[[ "$(lab source demo 2>&1)" == *"no source recorded"*"./lab source demo <address>"* ]] || fail "lab source does not say how to record a source"
lab source demo "https://ghp_SECRETTOKEN@github.com/Someone/Thing.git" >/dev/null 2>&1 || fail "lab source refused an address"
grep -qx 'SOURCE=https://github.com/Someone/Thing.git' "$T/lab/projects/demo/project.env" || fail "a token in an address was kept, or the address lost: $(grep SOURCE "$T/lab/projects/demo/project.env")"
lab source demo 'https://user:pa$$@github.com/a/b' >/dev/null 2>&1; ! grep -q 'pa\$' "$T/lab/projects/demo/project.env" || fail "a password was kept"
sed -i '/^SOURCE=/d' "$T/lab/projects/demo/project.env"
# Only an address on the lab's GitHub is a way back.
fn="$(sed -n '/^source_repo() {$/,/^}$/p' "$SRC/lab")"; [ -n "$fn" ] || fail "source_repo not found in lab"; eval "$fn"
src_is() { [ "$(LAB_GITHUB_URL="${3:-https://github.com}" source_repo "$1")" = "$2" ] || fail "source_repo $1 gave '$(LAB_GITHUB_URL="${3:-https://github.com}" source_repo "$1")', not '$2'"; }
src_is https://github.com/Owner/Repo.git owner/repo; src_is git@github.com:o/r.git o/r; src_is ssh://git@github.com/o/r/ o/r; src_is https://GitHub.com/O/R o/r
src_is https://notgithub.com/o/r ""; src_is https://gitlab.com/g/github.com/o/r ""; src_is /srv/mirror/github.com/o/r ""; src_is https://github.com/o/r/tree/main ""
src_is https://github.com/o/r "" https://ghe.example.com; src_is git@ghe.example.com:o/r.git o/r https://ghe.example.com
ok "a copied project gets no new repository unasked and no license from the lab"

# With a co-author set, the lab's own commits name them, and publishing says how many
# commits GitHub will not count for them.
echo 'LAB_GIT_COAUTHOR="Ana Example <ana@example.invalid>"' >> "$T/lab/lab.conf"
new_project credit
out="$(lab publish credit 2>&1)" || fail "publish with a co-author failed: $out"
[[ "$(git -C "$FAKE/acme/credit.git" log -1 --format=%B main)" == *$'\n\nCo-authored-by: Ana Example <ana@example.invalid>' ]] \
  || fail "the license commit the lab made does not name the co-author"
[[ "$out" == *"note: 1 commit(s) on main lack the line 'Co-authored-by: Ana Example <ana@example.invalid>'"* ]] \
  || fail "publishing does not say that a commit will not count: $out"
echo 'LAB_GIT_COAUTHOR=nobody' >> "$T/lab/lab.conf"
out="$(lab publish credit 2>&1)" || fail "a malformed co-author stopped the lab: $out"
[[ "$out" == *"LAB_GIT_COAUTHOR is not used"* && "$out" != *"note: "* ]] || fail "a malformed co-author is not set aside with a warning: $out"
ok "the lab's own commits name the co-author, and publishing counts the commits that don't"

echo "PASS $passed/10"
