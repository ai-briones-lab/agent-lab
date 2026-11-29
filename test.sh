#!/usr/bin/env bash
# Runs every tests/*.sh. ./test.sh --fast runs a sample seeded by $AGENT_ID (the suite is small: all but a few).
# Output: one ERROR line per failing test file (last line of its output), then "PASS n/m". Logs: /tmp/test-logs.
cd "$(dirname "$0")"
mkdir -p /tmp/test-logs
files=(tests/*.sh)
if [ "${1:-}" = "--fast" ]; then
  mapfile -t files < <(printf '%s\n' "${files[@]}" | awk -v s="${AGENT_ID:-0}" 'BEGIN{srand(s)} {print rand() "\t" $0}' | sort | cut -f2 | head -n 12)
fi
pass=0; total=${#files[@]}; errs=()
for t in "${files[@]}"; do
  log=/tmp/test-logs/$(basename "$t").log
  if timeout 300 bash "$t" > "$log" 2>&1; then pass=$((pass+1)); else
    errs+=("ERROR $t: $(grep -v '^ok ' "$log" | tail -n 1 | cut -c1-200) (log $log)"); fi
done
printf '%s\n' "${errs[@]:0:20}" | sed '/^$/d'
[ ${#errs[@]} -gt 20 ] && echo "... and $((${#errs[@]}-20)) more failures"
echo "PASS $pass/$total"
[ "$pass" -eq "$total" ]
