#!/usr/bin/env bash
# Tests "./lab podman": what a project's chat container gets so that rootless Podman runs in
# it, only for a project that was switched on. Stub docker that records calls and the
# Dockerfile it is given. Run: tests/podman.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab/secrets" "$T/dev/net"
touch "$T/dev/fuse" "$T/dev/net/tun"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/labchat.py" "$SRC/lablogin.py" "$SRC/templates" "$T/lab/"
echo 'LAB_GIT_COAUTHOR="Ana Example <ana@example.invalid>"' > "$T/lab/lab.conf"
echo 'ANTHROPIC_API_KEY=test' > "$T/lab/secrets/worker.env"
# The stub keeps each container as a file named after it, from "run" to "rm".
cat > "$T/docker" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
cmd="$1"; shift
case "$cmd" in
  build) cat > "$CALLS.dockerfile"; [ ! -e "$CALLS.failbuild" ] || { echo "E: build failed"; exit 1; } ;;
  run) while [ $# -gt 1 ]; do [ "$1" != --name ] || touch "$C/$2"; shift; done ;;
  rm) for a in "$@"; do rm -f "$C/$a"; done ;;
  ps) for f in "$C"/*; do [ -e "$f" ] || continue; n="${f##*/}"; [[ "$n" == *-chat ]] || { case "$*" in *.Names*) printf '%s\t%s\n' "$n" "${n##*-}" ;; *--format*) echo "${n##*-}" ;; *) echo "$n" ;; esac; }; done ;;
  inspect)
    [ "$1" = -f ] || exit 0
    [ -e "$C/$3" ] || exit 1
    case "$2" in *Mounts*) echo /login ;; *) echo running ;; esac ;;
esac
exit 0
STUB
chmod +x "$T/docker"
mkdir "$T/c"
export CALLS="$T/calls" C="$T/c" LAB_DOCKER="$T/docker" LAB_DEV="$T/dev"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
unset LAB_ROOT
lab() { "$T/lab/lab" "$@"; }
P="$T/lab/projects/box"
LOOSE='--security-opt seccomp=unconfined --security-opt apparmor=unconfined --security-opt systempaths=unconfined --device /dev/fuse --device /dev/net/tun -e LAB_PODMAN=1'
chatrun() { grep '^run .*lab.agent=chat' "$CALLS" || true; }

lab chat box >/dev/null 2>&1 || fail "lab chat failed"
lab chat other >/dev/null 2>&1 || fail "lab chat failed"
[ "$(chatrun | wc -l)" = 2 ] || fail "two chat containers were expected: $(cat "$CALLS")"
! grep -q -e 'security-opt' -e '--device' -e 'cap-add' -e 'privileged' -e 'LAB_PODMAN' "$CALLS" || fail "a project that was not switched on got a looser container: $(cat "$CALLS")"
out="$(lab podman box 2>&1)" || fail "lab podman failed: $out"
[[ "$out" == *"rootless Podman is off"* ]] || fail "the state without the switch: $out"
ok "a project is off unless switched on, and its container is as before"

if out="$(lab podman box on 2>&1)"; then fail "on passed without the packages: $out"; fi
[[ "$out" == *"./lab tools box add podman uidmap"* && "$out" == *"Nothing was changed"* ]] || fail "the missing packages are not named: $out"
! grep -q '^PODMAN=' "$P/project.env" || fail "a refused switch was recorded"
lab tools box add podman uidmap slirp4netns fuse-overlayfs passt nftables >/dev/null 2>&1 || fail "lab tools add failed"
[[ "$(cat "$CALLS.dockerfile")" != *subuid* ]] || fail "ids were written into the image of a project that is off"
rm "$T/dev/net/tun"
if out="$(lab podman box on 2>&1)"; then fail "on passed without /dev/net/tun: $out"; fi
[[ "$out" == *"no /dev/net/tun"* && "$out" == *"modprobe"* ]] || fail "the missing device is not named: $out"
touch "$T/dev/net/tun"
touch "$CALLS.failbuild"
if out="$(lab podman box on 2>&1)"; then fail "on passed with an image that does not build: $out"; fi
[[ "$out" == *"nothing was changed"* ]] && ! grep -q '^PODMAN=' "$P/project.env" || fail "a failed build left the switch on: $out"
rm "$CALLS.failbuild"
if lab podman box maybe >/dev/null 2>&1; then fail "an unknown action passed"; fi
if lab podman nosuch on >/dev/null 2>&1; then fail "an unknown project passed"; fi
ok "on is refused, with the reason, without the packages, the devices or an image that builds"

: > "$CALLS"
out="$(lab podman box on 2>&1)" || fail "lab podman on failed: $out"
grep -q '^PODMAN=1$' "$P/project.env" || fail "the switch is not kept with the project"
df="$(cat "$CALLS.dockerfile")"
want="$(id -u):100000:65536"
[[ "$df" == "FROM lab-worker:latest"* && "$df" == *"install -y --no-install-recommends fuse-overlayfs nftables passt podman slirp4netns uidmap &&"* ]] || fail "the image lost its tools: $df"
[[ "$df" == *"getent passwd $(id -u) "* && "$df" == *"agent:x:$(id -u):$(id -g)::/home/chat:/bin/bash"* && "$df" == *'"$u:100000:65536" > /etc/subuid'* && "$df" == *'"$u:100000:65536" > /etc/subgid'* ]] || fail "the image gives the lab's user no ids: $df"
[[ "$out" == *"seccomp"* && "$out" == *"confined less"* ]] || fail "on does not say what it loosens: $out"
[[ "$out" == *"./lab chat-stop box"* ]] || fail "on does not say that the chat container must be recreated: $out"
! grep -q -e '^run ' -e '^stop ' -e '^rm ' "$CALLS" || fail "on touched a container: $(cat "$CALLS")"
# The line that writes the ids, run for real on files of the test: a user the image knows keeps its name.
line="$(grep '^RUN u=' "$CALLS.dockerfile" | sed 's/^RUN //')"
mkdir "$T/etc"; echo "known:x:$(id -u):$(id -g)::/home/known:/bin/sh" > "$T/etc/passwd"
run_ids() { ( getent() { awk -F: -v u="$2" '$3 == u' "$T/etc/passwd"; }; eval "${line//\/etc\//$T/etc/}" ); }
run_ids
[ "$(cat "$T/etc/subuid")" = "known:100000:65536" ] && [ "$(cat "$T/etc/subgid")" = "known:100000:65536" ] && [ "$(wc -l < "$T/etc/passwd")" = 1 ] || fail "ids for a user the image knows: $(cat "$T/etc/subuid" "$T/etc/passwd")"
: > "$T/etc/passwd"; run_ids
[ "$(cat "$T/etc/subuid")" = "agent:100000:65536" ] && [ "$(cat "$T/etc/passwd")" = "agent:x:$(id -u):$(id -g)::/home/chat:/bin/bash" ] || fail "ids for a user the image has no name for: $(cat "$T/etc/subuid" "$T/etc/passwd")"
# The line that lets newuidmap and newgidmap write the map, run for real with the two writes shown instead of done.
caps="$(grep '^RUN chmod u-s ' "$CALLS.dockerfile" | sed 's/^RUN //')"
[ -n "$caps" ] || fail "the image leaves newuidmap and newgidmap setuid, which a container without SYS_ADMIN refuses: $df"
got="$( chmod() { echo "chmod $*"; }; python3() { command python3 -c "import os; os.setxattr = lambda f, k, v: print(f, k, v.hex())
$2"; }; eval "$caps" )" || fail "the line of the capabilities does not run: $caps"
[ "$got" = "chmod u-s /usr/bin/newuidmap /usr/bin/newgidmap
/usr/bin/newuidmap security.capability 0100000280000000000000000000000000000000
/usr/bin/newgidmap security.capability 0100000240000000000000000000000000000000" ] || fail "newuidmap and newgidmap are not given cap_setuid=ep and cap_setgid=ep in place of setuid: $got"
ok "on records the switch and builds the project's image with a name and ids for the lab's user, and the capability to map them"

lab chat-stop box --force >/dev/null 2>&1 || fail "lab chat-stop failed"
: > "$CALLS"
lab chat box >/dev/null 2>&1 || fail "lab chat failed after on"
r="$(chatrun)"
[[ "$r" == *" $LOOSE "* ]] || fail "the chat container was not created for Podman: $r"
[[ "$r" == *" lab-tools-box:latest" && "$r" == *"--user $(id -u):$(id -g) "* ]] || fail "the chat container changed otherwise: $r"
[[ "$r" != *privileged* && "$r" != *cap-add* ]] || fail "the chat container was given capabilities: $r"
out="$(lab podman box 2>&1)"
[[ "$out" == *"rootless Podman is on"* ]] || fail "the state with the switch: $out"
ok "the chat container of a project that is on is created with user namespaces allowed and the two devices, and no capability"

lab chat-stop other --force >/dev/null 2>&1 || fail "lab chat-stop failed"
: > "$CALLS"
lab chat other >/dev/null 2>&1 || fail "lab chat failed"
[[ "$(chatrun)" != *security-opt* && "$(chatrun)" != *--device* && "$(chatrun)" != *LAB_PODMAN* ]] || fail "another project's container changed: $(chatrun)"
lab new wk --spec "$SRC/templates/SPEC.example.md" --agents 1 >/dev/null 2>&1 || fail "lab new failed"
lab tools wk add podman uidmap >/dev/null 2>&1 || fail "lab tools failed"
lab podman wk on >/dev/null 2>&1 || fail "lab podman on failed for a project with workers"
lab stop wk >/dev/null 2>&1; : > "$CALLS"; out="$(lab start wk 2>&1)" || fail "lab start failed: $out"
w="$(grep '^run ' "$CALLS" || true)"
[[ "$w" == *"lab.agent=1"* && "$w" == *" lab-tools-wk:latest" ]] || fail "no worker was started on the project's image: $w"
[[ "$w" != *security-opt* && "$w" != *--device* && "$w" != *LAB_PODMAN* ]] || fail "a worker container got the looser settings: $w"
ok "other projects, and the workers of a project that is on, are unchanged"

lab chat-stop box --force >/dev/null 2>&1 || fail "lab chat-stop failed"
rm "$T/dev/fuse"; : > "$CALLS"
if out="$(lab chat box 2>&1)"; then fail "a chat container was started without /dev/fuse: $out"; fi
[[ "$out" == *"no /dev/fuse"* && "$out" == *"./lab podman box off"* ]] && [ -z "$(chatrun)" ] || fail "a machine without the device at the start: $out"
touch "$T/dev/fuse"
out="$(lab podman box off 2>&1)" || fail "lab podman off failed: $out"
! grep -q '^PODMAN=' "$P/project.env" || fail "off left the switch"
: > "$CALLS"
lab chat box >/dev/null 2>&1 || fail "lab chat failed after off"
[[ "$(chatrun)" != *security-opt* && "$(chatrun)" != *--device* && "$(chatrun)" != *LAB_PODMAN* ]] || fail "off left the container loose: $(chatrun)"
[[ "$(cat "$CALLS.dockerfile")" != *subuid* && "$(cat "$CALLS.dockerfile")" != *"chmod u-s"* ]] || fail "off left the ids in the image"
out="$(lab podman box off 2>&1)"; [[ "$out" == *"nothing to change"* ]] || fail "off twice: $out"
ok "off brings the next chat container back to the usual confinement"

# What the agent is told: only in a container created for it.
texts="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^  lab_topic() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$texts" == *"tools_text()"* && "$texts" == *"lab_topic()"* ]] || fail "tools_text or lab_topic not found in worker/loop.sh"
told() { ( eval "$texts"; PROJECT=box SERVICES="$T/none" og="" wr="" cr="" ; tools_text; lab_topic container ) 2>/dev/null; }
off="$(told)"; on="$(LAB_PODMAN=1 told)"
[[ "$off" != *Podman* ]] || fail "an agent without it is told about Podman"
[[ "$on" == *"set up for rootless Podman: skill \`lab-container\`"* && "$on" == *"- Rootless Podman:"* && "$on" == *"unshare -rn nft -c -f"* && "$on" == *'cgroups = "disabled"'* && "$on" == *"./lab podman box on"* ]] || fail "an agent with it is not told how to use it: $on"
[ "$(printf '%s\n' "$off" | grep -c '^$')" = "$(printf '%s\n' "$on" | grep -c '^$')" ] || fail "the line leaves a gap in the skill"
ok "the agent is told about Podman only in a container created for it"

echo "PASS $passed/7"
