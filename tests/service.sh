#!/usr/bin/env bash
# Tests "./lab service": a database server the lab runs beside a project's chat agent, on a
# network of the project's own, with its data in the project's folder. Stub docker that
# keeps containers and networks as files (tests/containers.inc). Run: tests/service.sh
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
unset LAB_GIT_COAUTHOR LAB_ROOT

fail() { echo "FAIL: $*" >&2; exit 1; }
passed=0
ok() { passed=$((passed + 1)); echo "ok   $*"; }

mkdir -p "$T/lab" "$T/c" "$T/n"
cp -r "$SRC/lab" "$SRC/labstat.py" "$SRC/lablogin.py" "$SRC/labdash.py" "$SRC/labchat.py" "$SRC/templates" "$T/lab/"
: > "$T/lab/lab.conf"
# shellcheck source=/dev/null
. "$SRC/tests/containers.inc"
make_docker "$T/docker"
export CALLS="$T/calls" C="$T/c" N="$T/n" LAB_DOCKER="$T/docker" LAB_SERVICE_WAIT=0
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
lab() { "$T/lab/lab" "$@"; }
L="$T/lab"; P="$L/projects/demo"; S="$L/secrets/services/demo"
SVC=lab-demo-svc-sqlserver; CHAT=lab-demo-chat; NET=lab-demo-net
run_of() { grep "^run .*--name $1 " "$CALLS" | tail -n 1; }

lab chat demo >/dev/null 2>&1 || fail "lab chat failed"
[[ "$(run_of $CHAT)" == *"-v $S:/services:ro "* ]] || fail "the chat container is not given the folder of its services' credentials: $(run_of $CHAT)"
! grep -q '^network ' "$CALLS" || fail "a project without services was given a network: $(grep '^network' "$CALLS")"
out="$(lab service demo 2>&1)" || fail "lab service failed: $out"
[[ "$out" == *"demo has no services"*"./lab service demo add sqlserver"* ]] || fail "listing without services: $out"
ok "a project without services has none, and its chat container is ready for one"

: > "$CALLS"
out="$(lab service demo add sqlserver 2>&1)" || fail "lab service add failed: $out"
r="$(run_of $SVC)"
[ "$(cat "$N/$NET")" = "--internal --label lab.project=demo $NET" ] || fail "the project's network is not an internal one of its own: $(cat "$N/$NET" 2>&1)"
grep -q '^pull -q mcr.microsoft.com/mssql/server:2022-latest$' "$CALLS" || fail "the image was not fetched: $(cat "$CALLS")"
for want in "--network $NET --network-alias sqlserver " "--hostname sqlserver " "--restart unless-stopped " "--user $(id -u):$(id -g) " \
            "--label lab.project=demo --label lab.service=sqlserver " "--cpus 2 --cpu-shares 2048 --memory 3g --memory-swap 3g " \
            "-e ACCEPT_EULA=Y -e MSSQL_PID=Developer -e MSSQL_MEMORY_LIMIT_MB=2048 -e MSSQL_SA_PASSWORD " \
            "-v $P/services/sqlserver/data:/var/opt/mssql mcr.microsoft.com/mssql/server:2022-latest"; do
  [[ "$r" == *"$want"* ]] || fail "the service's container lacks '$want': $r"
done
[[ "$r" != *" -p "* && "$r" != *"--publish"* && "$r" != *"lab.agent"* ]] || fail "the service publishes a port or passes for an agent: $r"
[ -d "$P/services/sqlserver/data" ] || fail "the data folder is not in the project's folder"
ok "add starts the preset on an internal network of the project, with its data in the project's folder"

pw="$(sed -n 's/^PASSWORD=//p' "$S/sqlserver.env")"
[ "$(cat "$S/sqlserver.env")" = "HOST=sqlserver
PORT=1433
USER=sa
PASSWORD=$pw" ] || fail "the credentials file is not host, port, user and password: $(cat "$S/sqlserver.env")"
[[ "$pw" =~ ^Lab1[A-Za-z0-9]{28}$ ]] || fail "the password is not a generated one that SQL Server accepts: $pw"
[ "$(stat -c %a "$S/sqlserver.env")" = 600 ] && [ "$(stat -c %a "$S")" = 700 ] || fail "the credentials are not private"
[ "$(cat "$C/$SVC/env")" = "$pw" ] || fail "the server was not given the password of the file"
! grep -qF "$pw" "$CALLS" || fail "the password was on a command line"
[[ "$out" != *"$pw"* ]] || fail "the password was printed"
ok "the password is generated, kept private, handed over in the environment and never shown"

[ "$(cat "$C/$CHAT/nets")" = "bridge $NET" ] || fail "the running chat container was not connected to the network: $(cat "$C/$CHAT/nets")"
! grep -q "^\(stop\|rm\|restart\) .*$CHAT" "$CALLS" || fail "the chat container was touched: $(cat "$CALLS")"
for want in "ACCEPT_EULA=Y" "not for production" "$P/services/sqlserver/data" "not a Docker volume" "sqlserver:1433" "no port is published" "/services/sqlserver.env" "nothing to restart"; do
  [[ "$out" == *"$want"* ]] || fail "add does not say '$want': $out"
done
ok "the running chat agent is connected without a restart, and the human is told the terms and where the data lies"

if out="$(lab service demo add sqlserver 2>&1)"; then fail "a second sqlserver was accepted: $out"; fi
[[ "$out" == *"already has sqlserver (running)"* ]] || fail "a second add is not explained: $out"
if out="$(lab service demo add postgres 2>&1)"; then fail "an unknown service was accepted"; fi
[[ "$out" == *"no such service: 'postgres' (there is: sqlserver)"* ]] || fail "an unknown service is not explained: $out"
for bad in "add" "add sqlserver extra" "frobnicate sqlserver" "rm sqlserver --all" "restart"; do
  # shellcheck disable=SC2086
  if lab service demo $bad >/dev/null 2>&1; then fail "accepted: lab service demo $bad"; fi
done
if lab service nosuch >/dev/null 2>&1; then fail "an unknown project was accepted"; fi
ok "a second one, an unknown one and a malformed command are refused"

out="$(lab service demo 2>&1)"
[[ "$out" == *"sqlserver  running"*"sqlserver:1433 for the chat agent"*"up to 2 cores, 3g"*"data: $P/services/sqlserver/data ("* ]] || fail "the list does not show the service: $out"
out="$(lab status demo 2>&1)" || fail "lab status failed: $out"
[[ "$out" == *"  service sqlserver running · sqlserver:1433, up to 3 GB"* ]] || fail "status does not show the service: $out"
[ "$(lab status demo --json | python3 -c 'import json,sys; d=json.load(sys.stdin); p=d[0] if isinstance(d, list) else (d.get("projects") or [d])[0]; s=p["services"][0]; print(s["name"], s["state"], s["address"], s["oom"])')" = "sqlserver running sqlserver:1433 False" ] \
  || fail "status --json does not carry the service"
attention() { (cd "$L" && LAB_ROOT="$L" python3 -c 'import time, labstat, labdash
p = labstat.project_info(labstat.project_dir("demo"))
print(labdash.attention(p, time.time())); print(labdash.resources_card(p))'); }
out="$(attention)"; [[ "$out" == "[]"*"<b>Service</b> sqlserver running"* ]] || fail "the dashboard does not show a healthy service quietly: $out"
echo exited > "$C/$SVC/state"; echo true > "$C/$SVC/oom"
out="$(lab status demo 2>&1)"
[[ "$out" == *"service sqlserver stopped (exited) · killed for using more than its memory · ./lab service demo restart sqlserver"* ]] || fail "status does not show a service killed for memory: $out"
out="$(lab service demo 2>&1)"; [[ "$out" == *"sqlserver  exited, killed for using more than its memory (3g)"* ]] || fail "the list does not show a service killed for memory: $out"
out="$(attention)"; [[ "$out" == *"('bad', 'The service sqlserver is not running: it was killed for using more than its memory (./lab service demo restart sqlserver).')"* ]] || fail "the dashboard does not raise a dead service: $out"
echo running > "$C/$SVC/state"; echo false > "$C/$SVC/oom"; echo 4 > "$C/$SVC/restarts"
out="$(lab status demo 2>&1)"; [[ "$out" == *"service sqlserver running · started again 4 times after it ended by itself · sqlserver:1433"* ]] || fail "status does not show a service that keeps restarting: $out"
out="$(attention)"; [[ "$out" == *"('warn', 'The service sqlserver ended by itself and was started again (4 times).')"* ]] || fail "the dashboard does not warn of restarts: $out"
echo 0 > "$C/$SVC/restarts"
ok "list, status and the dashboard show it: running, stopped, killed for memory, restarting"

: > "$CALLS"
lab stop demo >/dev/null 2>&1 || fail "lab stop failed"
lab start demo >/dev/null 2>&1 || true
[ -d "$C/$SVC" ] && [ "$(cat "$C/$SVC/state")" = running ] || fail "stop or start touched the service"
lab chat-stop demo >/dev/null 2>&1 || fail "lab chat-stop failed"
[ -d "$C/$SVC" ] && [ "$(cat "$C/$SVC/state")" = running ] && [ ! -d "$C/$CHAT" ] || fail "chat-stop touched the service"
! grep -q "$SVC" "$CALLS" || fail "stop, start or chat-stop named the service's container: $(grep "$SVC" "$CALLS")"
lab chat demo >/dev/null 2>&1 || fail "lab chat failed with a service"
[ "$(cat "$C/$CHAT/nets")" = "bridge $NET" ] || fail "a new chat container is not connected to the services' network: $(cat "$C/$CHAT/nets")"
lab chat demo >/dev/null 2>&1; [ "$(cat "$C/$CHAT/nets")" = "bridge $NET" ] || fail "the chat container was connected twice"
ok "stop, start and chat-stop leave the service alone, and a new chat container joins its network"

: > "$CALLS"
out="$(lab service demo restart sqlserver 2>&1)" || fail "restart failed: $out"
grep -q "^restart -t 30 $SVC$" "$CALLS" && [[ "$out" == *"restarted sqlserver of demo"* ]] || fail "restart did not restart the container: $out"
rm -rf "${C:?}/$SVC"
out="$(lab status demo 2>&1)"; [[ "$out" == *"service sqlserver has no container: ./lab service demo restart sqlserver creates it again"* ]] || fail "status does not show a service without container: $out"
out="$(lab service demo restart sqlserver 2>&1)" || fail "restart without a container failed: $out"
[ -d "$C/$SVC" ] && [ "$(cat "$C/$SVC/env")" = "$pw" ] && [[ "$out" == *"made a new one on its data"* ]] || fail "a lost container is not made again with the same password: $out"
ok "restart restarts it, and makes its container again on the same data when it is gone"

echo kept > "$P/services/sqlserver/data/master.mdf"; : > "$CALLS"
out="$(lab service demo rm sqlserver 2>&1)" || fail "rm failed: $out"
[ ! -d "$C/$SVC" ] && [ -f "$P/services/sqlserver/data/master.mdf" ] && [[ "$out" == *"Its data is kept"*"--purge deletes it"* ]] || fail "rm did not remove the container and keep the data: $out"
[ ! -e "$S/sqlserver.env" ] && [ -s "$S/sqlserver.env.off" ] || fail "the agent is still told of a removed service, or its password is lost"
[ ! -e "$N/$NET" ] && [ "$(cat "$C/$CHAT/nets")" = "bridge" ] || fail "the network of the last service was left behind"
out="$(lab status demo 2>&1)"; [[ "$out" != *"service sqlserver"* ]] || fail "status still shows a removed service: $out"
out="$(lab service demo 2>&1)"; [[ "$out" == *"sqlserver  removed, its data is kept"* ]] || fail "the list does not show kept data: $out"
out="$(lab service demo add sqlserver 2>&1)" || fail "adding it again failed: $out"
[ "$(cat "$C/$SVC/env")" = "$pw" ] && [ -s "$S/sqlserver.env" ] && [ -f "$P/services/sqlserver/data/master.mdf" ] || fail "adding it again does not come back to the same data and password"
ok "rm keeps the data and the password, and add comes back to them"

rm -rf "${C:?}/$SVC"; rm -f "$S/sqlserver.env"
if out="$(lab service demo restart sqlserver 2>&1)"; then fail "data without its password was started: $out"; fi
[[ "$out" == *"its password is gone"*"--purge"* ]] && [ ! -d "$C/$SVC" ] || fail "data without its password is not explained: $out"
out="$(lab service demo rm sqlserver --purge 2>&1)" || fail "rm --purge failed: $out"
[ ! -e "$P/services" ] && [ -z "$(ls -A "$S")" ] && [[ "$out" == *"deleted its data and its password"* ]] || fail "--purge left something: $out $(ls -A "$S" "$P/services" 2>&1)"
if lab service demo rm sqlserver >/dev/null 2>&1; then fail "removing a service that is not there passed"; fi
ok "--purge deletes the data and the password, and data whose password is gone is not started"

touch "$CALLS.crash"
if out="$(lab service demo add sqlserver 2>&1)"; then fail "a server that keeps ending was called started: $out"; fi
[[ "$out" == *"Permission denied"*"did not stay up (restarting 3)"*"./lab service demo rm sqlserver"* ]] || fail "a server that does not stay up is not explained with its output: $out"
rm "$CALLS.crash"; lab service demo rm sqlserver --purge >/dev/null 2>&1 || fail "a failed service could not be removed"
touch "$CALLS.nopull"; rm -f "$CALLS.image"
if out="$(lab service demo add sqlserver 2>&1)"; then fail "an image that could not be fetched passed: $out"; fi
[[ "$out" == *"couldn't fetch"*"nothing was started"* ]] && [ ! -d "$C/$SVC" ] || fail "a failed fetch is not explained: $out"
rm "$CALLS.nopull"
ok "a server that does not stay up, or an image that can't be fetched, is reported with the reason"

lab chat-stop demo >/dev/null 2>&1
out="$(lab service demo add sqlserver 2>&1)" || fail "add without a chat container failed: $out"
[[ "$out" == *"demo has no chat container now: ./lab chat demo starts one that reaches the service"* ]] || fail "add without a chat container: $out"
lab rm demo --yes >/dev/null 2>&1 || fail "lab rm failed"
[ ! -d "$C/$SVC" ] && [ ! -e "$N/$NET" ] && [ ! -e "$S" ] && [ ! -e "$P" ] || fail "lab rm left the service, its network, its password or its data behind"
ok "lab rm removes the service with the project"

# --- inside the container: the agent is told what it has
fns="$(sed -n -e '/^tools_text() {$/,/^}$/p' -e '/^key_repos() {$/,/^}$/p' -e '/^remote_for() {$/,/^}$/p' -e '/^  lab_facts() {$/,/^  }$/p' -e '/^  lab_notes() {$/,/^  }$/p' -e '/^  lab_topic() {$/,/^  }$/p' -e '/^  topic_skills() {$/,/^  }$/p' "$SRC/worker/loop.sh")"
[[ "$fns" == *"lab_notes() {"* ]] || fail "lab_notes not found in worker/loop.sh"
eval "$fns"
lab_all() { local t; lab_notes; for t in $(lab_topic list); do lab_topic "$t"; done; }   # all an agent is told: the block, and the skills it names
mkdir -p "$T/services" "$T/home" "$T/nokeys"; printf 'HOST=sqlserver\nPORT=1433\nUSER=sa\nPASSWORD=Lab1secret\n' > "$T/services/sqlserver.env"; echo x > "$T/services/sqlserver.env.off.env.off"
box() { ( set +e +o pipefail; HOME="$T/home" KEYDIR="$T/nokeys" SERVICES="${SERVICES_IS:-$T/services}" GH_HOST=github.com LOGS="$T" PROJECT=demo ROOT=/work LAB_TOOLS= "$@" ); }
got="$(box lab_all)"
for want in '## Services' 'The lab runs `sqlserver` beside this container' 'reach it as `sqlserver:1433`' "\`$T/services/sqlserver.env\`" 'keep it out of every repository' 'you cannot start, stop or restart it' \
            './lab service demo restart <service>' 'projects/demo/services/<service>/data' './lab limits demo --cpus N --memory SIZE' 'cat /sys/fs/cgroup/memory.max'; do
  [[ "$got" == *"$want"* ]] || fail "the agent's notes lack '$want'"
done
[[ "$got" != *"Lab1secret"* ]] || fail "the password is written into the agent's notes"
got="$(SERVICES_IS="$T/none" box lab_all)"; [[ "$got" != *"## Services"* ]] || fail "an agent without services is told of some"
ok "the agent is told the address, the credentials file and whom to ask, and never the password itself"

echo "PASS $passed/13"
