# Sourced by tests/service.sh and tests/limits.sh: a stub docker that keeps containers and
# networks as files, enough of it to answer what "lab service" and "lab limits" ask.
#   $C/<container>/{agent,service,state,oom,restarts,cpus,mem,memswap,nets,mounts,env}   $N/<network>
# make_docker <file>: writes the stub. It needs CALLS, C and N in the environment.
make_docker() {
  cat > "$1" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
cmd="$1"; shift
get() { cat "$C/$1/$2" 2>/dev/null; }
bytes() { case "$1" in *g) echo $(( ${1%g} * 1073741824 )) ;; *m) echo $(( ${1%m} * 1048576 )) ;; *) echo 0 ;; esac; }
case "$cmd" in
  run)
    name="" agent="" service="" cpus=0 mem=0 memswap=0 nets="bridge" mounts=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --name) name="$2"; shift ;;
        --label) case "$2" in lab.agent=*) agent="${2#lab.agent=}" ;; lab.service=*) service="${2#lab.service=}" ;; esac; shift ;;
        --cpus) cpus="$2"; shift ;;
        --memory) mem="$2"; shift ;;
        --memory-swap) memswap="$2"; shift ;;
        --network) nets="$2"; [ -e "$N/$2" ] || { echo "network $2 not found" >&2; exit 125; }; shift ;;
        -v) mounts="$mounts ${2#*:}"; shift ;;
      esac
      shift
    done
    [ ! -e "$C/$name" ] || { echo "name in use" >&2; exit 125; }
    mkdir -p "$C/$name"
    echo "$agent" > "$C/$name/agent"; echo "$service" > "$C/$name/service"
    echo "$([ -e "$CALLS.crash" ] && [ -n "$service" ] && echo restarting || echo running)" > "$C/$name/state"
    echo false > "$C/$name/oom"; echo "$([ -e "$CALLS.crash" ] && [ -n "$service" ] && echo 3 || echo 0)" > "$C/$name/restarts"
    echo "$cpus" > "$C/$name/cpus"; echo "$mem" > "$C/$name/mem"; echo "$memswap" > "$C/$name/memswap"; echo "$nets" > "$C/$name/nets"
    for m in $mounts; do echo "${m%:ro}"; done > "$C/$name/mounts"
    echo "${MSSQL_SA_PASSWORD:-}" > "$C/$name/env" ;;
  ps)
    all="$*"
    for d in "$C"/*/; do
      [ -d "$d" ] || continue
      n="${d%/}"; n="${n##*/}"; agent="$(get "$n" agent)"
      case "$all" in *"label=lab.project="*) p="${all#*label=lab.project=}"; p="${p%% *}"; [[ "$n" == "lab-$p-"* ]] || continue ;; esac
      [[ "$all" != *"label=lab.auth"* ]] || continue
      case "$all" in
        *'{{.Names}}\t{{.Label "lab.agent"}}'*) printf '%s\t%s\n' "$n" "$agent" ;;
        *'{{.Label "lab.agent"}}'?'{{.Names}}'*) printf '%s\t%s\t%s\t%s\t\t\n' "$agent" "$n" "$(get "$n" state)" "Up 2 hours" ;;
        *'{{.Label "lab.agent"}}'*) echo "$agent" ;;
        *) echo "$n" ;;
      esac
    done ;;
  stop) for a in "$@"; do [ ! -d "$C/$a" ] || echo exited > "$C/$a/state"; done ;;
  start | restart) for a in "$@"; do [ ! -d "$C/$a" ] || echo running > "$C/$a/state"; done ;;
  rm) for a in "$@"; do [ "$a" = -f ] || rm -rf "${C:?}/$a"; done ;;
  update)
    [ ! -e "$CALLS.noupdate" ] || exit 1
    while [ $# -gt 1 ]; do case "$1" in --cpus) cpus="$2" ;; --memory) mem="$2" ;; --memory-swap) memswap="$2" ;; esac; shift 2; done
    echo "$cpus" > "$C/$1/cpus"; echo "$mem" > "$C/$1/mem"; echo "$memswap" > "$C/$1/memswap" ;;
  logs) echo "sqlservr: cannot open /var/opt/mssql: Permission denied" ;;
  info) [ ! -e "$CALLS.noswaplimit" ] || echo "WARNING: No swap limit support" >&2 ;;
  image) case "$2" in lab-*) ;; *) [ -e "$CALLS.image" ] || exit 1 ;; esac ;;   # the worker image is built, a service's is fetched
  pull) [ ! -e "$CALLS.nopull" ] || exit 1; touch "$CALLS.image" ;;
  network)
    sub="$1"; shift
    case "$sub" in
      inspect) [ -e "$N/$1" ] || exit 1 ;;
      create) for a in "$@"; do :; done; echo "$*" > "$N/$a" ;;
      rm) rm -f "$N/$1" ;;
      connect) [ -e "$N/$1" ] && [ -d "$C/$2" ] || exit 1; echo "$(get "$2" nets) $1" > "$C/$2/nets" ;;
      disconnect) [ -d "$C/$2" ] || exit 1; sed -i "s/ $1//" "$C/$2/nets" ;;
    esac ;;
  inspect)
    [ "$1" = -f ] || exit 0
    f="$2"; shift 2; rc=0
    for n in "$@"; do
      [ -d "$C/$n" ] || { rc=1; continue; }
      case "$f" in
        *Mounts*) cat "$C/$n/mounts" ;;
        *NetworkSettings*) tr ' ' '\n' < "$C/$n/nets" ;;
        *'.Name}}'*) echo "/$n $(get "$n" state) $(awk -v c="$(get "$n" cpus)" 'BEGIN { printf "%.0f", c * 1e9 }') $(bytes "$(get "$n" mem)") $(bytes "$(get "$n" memswap)")" ;;
        *'{{.State.Status}}'?'{{.State.OOMKilled}}'?'{{.RestartCount}}'?'{{.HostConfig.Memory}}'*) printf '%s\t%s\t%s\t%s\n' "$(get "$n" state)" "$(get "$n" oom)" "$(get "$n" restarts)" "$(bytes "$(get "$n" mem)")" ;;
        *OOMKilled*) echo "$(get "$n" state) $(get "$n" oom) $(get "$n" restarts)" ;;
        *RestartCount*) echo "$(get "$n" state) $(get "$n" restarts)" ;;
        *) get "$n" state ;;
      esac
    done
    exit "$rc" ;;
esac
exit 0
STUB
  chmod +x "$1"
}
