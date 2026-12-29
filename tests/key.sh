#!/usr/bin/env bash
# Tests "./lab key": a project's deploy keys for GitHub, what the chat container is given,
# what it makes of them, and where "./lab upgrade" and "./lab publish" stand once a project
# pushes by itself. Stub docker, real git and ssh-keygen. Run: tests/key.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$1" in
  run) touch "$CALLS.created" ;;
  inspect) [ -e "$CALLS.created" ] || exit 1
    case "$*" in *Mounts*) printf '/login\n/work\n%s' "${STUB_KEYS:+/keys
}" ;; *) echo running ;; esac ;;
esac
exit 0
STUB
chmod +x "$T/docker"
export CALLS="$T/calls" LAB_DOCKER="$T/docker"; : > "$CALLS"

# The lab is a checkout of "GitHub", a folder of bare repositories.
GH="$T/github"; mkdir -p "$GH/acme"
git init -q -b main "$T/seed"
mkdir -p "$T/seed/tests" "$T/seed/worker"
cp "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$T/seed/"; cp -r "$SRC/templates" "$T/seed/"
echo 'FROM scratch' > "$T/seed/worker/Dockerfile"
printf 'projects/\nsecrets/\nlab.conf.local\n' > "$T/seed/.gitignore"
: > "$T/seed/lab.conf"
printf '#!/usr/bin/env bash\necho "PASS 1/1"\n' > "$T/seed/tests/smoke.sh"
git -C "$T/seed" add -A; git -C "$T/seed" commit -q -m "first version"
git clone -q --bare "$T/seed" "$GH/acme/kit.git"
git clone -q "$GH/acme/kit.git" "$T/lab"
L="$T/lab"; K="$L/secrets/keys"
printf 'LAB_GITHUB_OWNER=Acme\nLAB_GITHUB_URL=%s\nLAB_UPGRADE_PROJECT=kit-dev\nLAB_UPGRADE_PUSH=origin\n' "$GH" > "$L/lab.conf.local"
lab() { "$L/lab" "$@"; }
. "$SRC/tests/origins.inc"
head_of() { git -C "$1" rev-parse "${2:-HEAD}"; }

lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
run="$(grep '^run ' "$CALLS")"
[[ "$run" == *"-v $K/demo:/keys:ro"* ]] || fail "the chat container is not given the project's key folder, read-only: $run"
[[ "$run" != *"$K:"* && "$run" != *"secrets:/"* ]] || fail "the chat container is given more of the secrets than its own keys: $run"
[ "$(stat -c %a "$K/demo")" = 700 ] && [ "$(stat -c %a "$L/secrets")" = 700 ] || fail "the key folder is not private"
ok "a chat container gets its project's key folder and nothing else of the secrets"

# --- lab key: a write key for the project's repository
if out="$(lab key nosuch 2>&1)"; then fail "a key for a project that does not exist"; fi
out="$(STUB_KEYS=1 lab key demo 2>&1)" || fail "lab key failed: $out"
[ "$(cat "$K/demo/repos")" = "write Acme/demo" ] || fail "the key's repository is not the project's under LAB_GITHUB_OWNER: $(cat "$K/demo/repos")"
[ -s "$K/demo/Acme.demo" ] && [ "$(stat -c %a "$K/demo/Acme.demo")" = 600 ] || fail "no private key, or one others can read"
pub="$(cat "$K/demo/pub/Acme.demo")"
[[ "$pub" == "ssh-ed25519 "* ]] && [[ "$out" == *"$pub"* ]] || fail "the public key is not printed: $out"
priv="$(sed -n 2p "$K/demo/Acme.demo")"
[[ "$out" != *"$priv"* ]] && ! grep -qF "$priv" "$CALLS" || fail "the private key was printed or passed to docker"
[[ "$out" == *"/Acme/demo/settings/keys/new"* && "$out" == *"Allow write access"* && "$out" == *"does not exist yet"* && "$out" == *"nothing to restart"* ]] \
  || fail "the steps on GitHub are not all given: $out"
out2="$(lab key demo 2>&1)" || fail "a second lab key failed"
[ "$(cat "$K/demo/pub/Acme.demo")" = "$pub" ] && [[ "$out2" == *"$pub"* ]] || fail "a second lab key made another key instead of showing the one there is"
[[ "$out2" == *"./lab chat demo"* ]] || fail "a container from before keys is not said to need recreating: $out2"
if out="$(lab key demo --repo Acme/elsewhere 2>&1)"; then fail "a second repository to push to was accepted"; fi
[[ "$out" == *"already has a key for Acme/demo"* ]] || fail "unhelpful refusal of a second repository: $out"
for bad in 'Acme' 'Acme/demo.git' 'https://github.com/Acme/demo' 'Acme/../x' 'a b/c' 'Acme/..'; do
  if lab key demo --read "$bad" >/dev/null 2>&1; then fail "accepted the repository name '$bad'"; fi
done
ok "lab key makes one write key per project, prints the public half and the steps, never the private half"

# --- a read-only key for another repository
out="$(lab key demo --read Other/tools.x 2>&1)" || fail "lab key --read failed: $out"
[ "$(cat "$K/demo/repos")" = $'write Acme/demo\nread Other/tools.x' ] || fail "the read key is not recorded beside the write key: $(cat "$K/demo/repos")"
[[ "$out" == *"$(cat "$K/demo/pub/Other.tools.x")"* && "$out" == *"unticked"* && "$out" == *"$pub"* ]] || fail "the read key and its steps are not printed with the others: $out"
[ "$(cat "$K/demo/pub/Other.tools.x")" != "$pub" ] || fail "the read key is the write key"
if lab key demo --read Acme/demo >/dev/null 2>&1; then fail "a read key for the repository the project writes to"; fi
ok "lab key --read adds a key of its own for one other repository"

# --- a second repository to push to: a key of its own, beside the code's
out="$(lab key demo --write Acme/demo-data 2>&1)" || fail "lab key --write failed: $out"
[ "$(cat "$K/demo/repos")" = $'write Acme/demo\nread Other/tools.x\npush Acme/demo-data' ] || fail "the second write key is not recorded beside the others: $(cat "$K/demo/repos")"
dpub="$(cat "$K/demo/pub/Acme.demo-data")"
[ -s "$K/demo/Acme.demo-data" ] && [ "$(stat -c %a "$K/demo/Acme.demo-data")" = 600 ] && [ "$dpub" != "$pub" ] || fail "the second repository has no private key of its own"
[[ "$out" == *"pushes to Acme/demo-data, a second repository"*"$dpub"*"/Acme/demo-data/settings/keys/new"*"Allow write access"* && "$out" == *"$pub"* ]] \
  || fail "the second write key and its steps are not printed with the others: $out"
[[ "$out" != *"$(sed -n 2p "$K/demo/Acme.demo-data")"* ]] || fail "the private key of the second repository was printed"
out2="$(lab key demo --write Acme/demo-data 2>&1)" || fail "a second lab key --write failed"
[ "$(cat "$K/demo/pub/Acme.demo-data")" = "$dpub" ] && [ "$(grep -c . "$K/demo/repos")" = 3 ] || fail "a second lab key --write made another key or another line"
[ "$(sed -n 1p "$K/demo/repos")" = "write Acme/demo" ] && [ "$(cat "$K/demo/pub/Acme.demo")" = "$pub" ] || fail "--write touched the key of the code's repository"
if out="$(lab key demo --write Acme/demo 2>&1)"; then fail "a second key for the repository the code goes to"; fi
[[ "$out" == *"already has its own key for Acme/demo"* ]] || fail "unhelpful refusal of --write for the code's repository: $out"
lab chat codeless >/dev/null 2>&1; lab key codeless --write Acme/shared >/dev/null 2>&1 || fail "lab key --write failed for a project without a key for its code"
[ "$(cat "$K/codeless/repos")" = "push Acme/shared" ] || fail "--write alone recorded something else: $(cat "$K/codeless/repos")"
if out="$(lab key codeless --repo Acme/shared 2>&1)"; then fail "--repo took over a repository given with --write"; fi
[[ "$out" == *"as a second repository"* ]] && [ "$(cat "$K/codeless/repos")" = "push Acme/shared" ] || fail "unhelpful refusal: $out"
# from read to write and back: a new key each time, and the old one is said to be dead
rpub="$(cat "$K/demo/pub/Other.tools.x")"
out="$(lab key demo --write Other/tools.x 2>&1)" || fail "a read key could not be replaced by a write key: $out"
[[ "$out" == *"replaces the read-only key"*"delete that one on GitHub"* ]] && [ "$(cat "$K/demo/pub/Other.tools.x")" != "$rpub" ] && grep -qxF "push Other/tools.x" "$K/demo/repos" && ! grep -qxF "read Other/tools.x" "$K/demo/repos" \
  || fail "a repository went from read to write with the same key, or silently: $out"
out="$(lab key demo --read Other/tools.x 2>&1)" || fail "a write key could not be replaced by a read key: $out"
[[ "$out" == *"replaces the write key"* ]] && [ "$(cat "$K/demo/repos")" = $'write Acme/demo\npush Acme/demo-data\nread Other/tools.x' ] || fail "a repository did not go back to read-only: $out $(cat "$K/demo/repos")"
ok "lab key --write adds a key of its own for a second repository to push to, and leaves the code's alone"

# --- inside the container: ssh and git are set up from /keys, and the agent is told
fns="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  github_keys() {$/,/^  }$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
for f in key_repos github_keys lab_notes; do [[ "$fns" == *"$f() {"* ]] || fail "$f not found in worker/loop.sh"; done
eval "$fns"
lab_all() { local t; lab_notes; for t in $(lab_topic list); do lab_topic "$t"; done; }   # all an agent is told: the block, and the skills it names
H="$T/home"; mkdir -p "$H"; : > "$H/.gitconfig"
box() { HOME="$H" GIT_CONFIG_GLOBAL="$H/.gitconfig" KEYDIR="${KEYDIR_IS:-$K/demo}" GH_HOST=github.com LOGS="$T" PROJECT=demo ROOT=/work LAB_TOOLS= "$@"; }
box github_keys || fail "github_keys failed"
cfg="$(cat "$H/.ssh/lab_config")"
[[ "$cfg" == *"Host lab-key-Acme--demo"*"IdentityFile $K/demo/Acme.demo"*"IdentitiesOnly yes"*"StrictHostKeyChecking yes"*"Host lab-key-Other--tools.x"*"IdentityFile $K/demo/Other.tools.x"* ]] \
  || fail "the ssh configuration does not give each repository its own key: $cfg"
grep -q '^github.com ssh-ed25519 ' "$H/.ssh/lab_known_hosts" || fail "GitHub's host key is not pinned"
! grep -rqF "$priv" "$H" || fail "a private key was copied into the home"
url() { box git ls-remote --get-url "$1"; }
[ "$(url git@github.com:Acme/demo.git)" = "git@lab-key-Acme--demo:Acme/demo.git" ] || fail "git does not pick the write key for the project's repository: $(url git@github.com:Acme/demo.git)"
[ "$(url https://github.com/Other/tools.x.git)" = "git@lab-key-Other--tools.x:Other/tools.x.git" ] || fail "git does not pick the read key: $(url https://github.com/Other/tools.x.git)"
[ "$(url git@github.com:Acme/demo-data.git)" = "git@lab-key-Acme--demo-data:Acme/demo-data.git" ] || fail "git does not pick the second repository's own key: $(url git@github.com:Acme/demo-data.git)"
[[ "$cfg" == *"Host lab-key-Acme--demo-data"*"IdentityFile $K/demo/Acme.demo-data"* ]] || fail "the second repository has no ssh host of its own: $cfg"
[ "$(url git@github.com:Acme/demo-two.git)" = "git@github.com:Acme/demo-two.git" ] || fail "a repository without a key is sent through another one's key"
[ "$(box git config --global core.sshCommand)" = "ssh -F $H/.ssh/lab_config" ] || fail "git is not given the ssh configuration by name"
box github_keys; [ "$(box git config --global --get-all include.path | wc -l)" = 1 ] || fail "a second start added a second include to the git settings"
got="$(box lab_all)"
for want in 'deploy key for the code'"'"'s repository, `git@github.com:Acme/demo.git`, with write access' 'for a second repository: `git@github.com:Acme/demo-data.git`' 'ssh host `lab-key-Acme--demo-data`' 'a repository of its own' 'the code'"'"'s key cannot push here' 'remote rename origin lab' 'git -C /work/repo remote add origin git@github.com:Acme/demo.git' \
            '`./lab publish` is not used for this project' './lab key demo' 'Read-only deploy keys: `git@github.com:Other/tools.x.git`' 'no GitHub token and no `gh`' 'they are your remotes'; do
  [[ "$got" == *"$want"* ]] || fail "a chat agent with a deploy key is not told: $want"
done
got="$(KEYDIR_IS="$T/nokeys" box lab_all)"
[[ "$got" == *'./lab publish demo'* && "$got" == *'./lab key demo'* && "$got" != *"deploy key for the code's repository"* && "$got" != *'for a second repository: `git@'* && "$got" == *'They are your only remotes'* ]] \
  || fail "a chat agent without a key is not told how its code reaches GitHub today, and that a key would change it"
got="$(KEYDIR_IS="$K/codeless" box lab_all)"
[[ "$got" == *'./lab publish demo'* && "$got" == *'for a second repository: `git@github.com:Acme/shared.git`'* && "$got" != *"deploy key for the code's repository"* ]] \
  || fail "a chat agent with a key for a second repository only is not told both: how its code is published, and where it pushes itself"
KEYDIR_IS="$T/nokeys" box github_keys || fail "github_keys fails without keys"
[ "$(url git@github.com:Acme/demo.git)" = "git@github.com:Acme/demo.git" ] || fail "a key that is gone still redirects git"
grep -q 'sleep 15; share_login; trim_log; github_keys; chat_notes' "$SRC/worker/loop.sh" || fail "a key made while the container runs is not taken up"
ok "the container gives git one ssh host per repository and tells the agent what it can push to and read"

# --- publish and rm
if out="$(lab publish demo 2>&1)"; then fail "lab publish pushed a project whose agent pushes by itself"; fi
[[ "$out" == *"has a deploy key"*"Acme/demo"* ]] || fail "unhelpful refusal to publish: $out"
lab chat gone >/dev/null 2>&1; lab key gone >/dev/null 2>&1; [ -d "$K/gone" ] || fail "no key folder"
lab rm gone --yes >/dev/null 2>&1; [ ! -e "$K/gone" ] || fail "lab rm left the project's keys behind"
ok "a project with a key is not published by the lab, and its keys go with it"

# --- the lab's own project: with a key, the upgrade installs what is on GitHub and pushes nothing
lab chat kit-dev --from "$GH/acme/kit.git" >/dev/null 2>&1 || fail "lab chat --from failed"
old_origins "$L/projects/kit-dev"   # a project that has the shared repositories: the upgrade's way back reads them
U="$L/projects/kit-dev/upstream.git"
git clone -q -b main "$U" "$T/work"; V0="$(head_of "$L")"
echo 1 > "$T/work/VERSION"; git -C "$T/work" add -A; git -C "$T/work" commit -q -m "In the project only"; git -C "$T/work" push -q origin HEAD:main
V1="$(head_of "$T/work")"
out="$(lab upgrade 2>&1)" || fail "upgrade preview failed: $out"
[[ "$out" == *"kit-dev has: "*"In the project only"* ]] || fail "without a key the upgrade no longer reads the project: $out"
out="$(lab key kit-dev 2>&1)" || fail "lab key for the lab's own project failed: $out"
[ "$(cat "$K/kit-dev/repos")" = "write acme/kit" ] || fail "the lab's own project does not push to where the lab is installed from: $(cat "$K/kit-dev/repos")"
out="$(lab upgrade 2>&1)" || fail "upgrade preview failed with a key: $out"
[[ "$out" == *"acme/kit on GitHub has nothing newer"* ]] || fail "with a key the upgrade still reads the project instead of GitHub: $out"
git -C "$T/work" push -q "$GH/acme/kit.git" HEAD:main   # the agent pushes to GitHub itself
echo 2 > "$T/work/VERSION"; git -C "$T/work" commit -q -am "Not pushed to GitHub"; git -C "$T/work" push -q origin HEAD:main
out="$(lab upgrade 2>&1)" || fail "upgrade preview failed: $out"
[[ "$out" == *"acme/kit on GitHub has: "*"In the project only"* && "$out" != *"Not pushed to GitHub"* && "$out" == *"--apply ${V1:0:12}"* ]] || fail "the upgrade does not offer exactly what is on GitHub: $out"
out="$(lab upgrade --apply "${V1:0:12}" 2>&1)" || fail "upgrade from GitHub failed: $out"
[ "$(head_of "$L")" = "$V1" ] || fail "the version on GitHub was not installed"
[[ "$out" != *"pushed to"* ]] && [ "$(head_of "$GH/acme/kit.git" main)" = "$V1" ] || fail "the upgrade pushed, or moved GitHub: $out"
mv "$GH/acme/kit.git" "$GH/acme/away.git"
if out="$(lab upgrade 2>&1)"; then fail "an unreachable GitHub was taken for nothing new"; fi
[[ "$out" == *"couldn't read the main branch of acme/kit on GitHub"* ]] && [ "$(head_of "$L")" = "$V1" ] || fail "an unreachable GitHub is not reported: $out"
ok "once its project has a key the lab installs only what is on GitHub and pushes nothing"

echo "PASS $passed"
