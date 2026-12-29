#!/usr/bin/env bash
# Also: ./lab screenshots. Renders the dashboard on the made-up lab of tests/fixtures.py and writes PNGs of the main
# view and the project view, at desktop width and at 390 px, in mono light and mono dark.
#   ./screenshots.sh [OUTDIR]        (default: screenshots/)
# Uses the default theme, mono, which follows the system colour scheme. Needs a Chromium (CHROMIUM=path to override). Names: <main|project>-<desktop|phone>-mono-<light|dark>.png (desktop 1240 px, phone 390 px)
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="${1:-$SRC/screenshots}"
PORT="${PORT:-8791}"
SHOT_PROJECT="${SHOT_PROJECT:-recipe-box}"
CHROME="${CHROMIUM:-$(command -v chromium || command -v chromium-browser || command -v google-chrome || true)}"
[ -n "$CHROME" ] || { echo "no Chromium found (set CHROMIUM=...)" >&2; exit 1; }
T="$(mktemp -d)"
export CLAUDE_CONFIG_DIR="$T/no-claude"   # this machine's own login, and its end date, are not under test
trap 'kill "${SERVER:-}" 2>/dev/null || true; rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
python3 "$SRC/tests/fixtures.py" "$T/lab" >/dev/null
LAB_ROOT="$T/lab" LAB_DOCKER="$T/lab/docker" LAB_PROC="$T/lab/proc" python3 "$SRC/labstat.py" serve --port "$PORT" >"$T/server.log" 2>&1 &
SERVER=$!
for _ in $(seq 50); do curl -fs "http://127.0.0.1:$PORT/api/status" >/dev/null 2>&1 && break; sleep 0.2; done
mkdir -p "$OUT"
shot() {  # view path, width, scheme
  local kind=desktop; [ "$3" = 390 ] && kind=phone; local file="$OUT/$1-$kind-mono-$4.png"
  "$CHROME" --headless --no-sandbox --disable-gpu --hide-scrollbars --virtual-time-budget=4000 --user-data-dir="$T/profile-$1-$3-$4" \
    --window-size="$3,${HEIGHT:-1600}" --blink-settings="preferredColorScheme=$([ "$4" = dark ] && echo 0 || echo 1)" \
    --screenshot="$file" "http://127.0.0.1:$PORT$2" >/dev/null 2>&1
  [ -s "$file" ] || { echo "no screenshot written: $file" >&2; exit 1; }
  echo "$file"
}
for scheme in light dark; do
  for width in 1240 390; do
    shot main / "$width" "$scheme"
    shot project "/p/$SHOT_PROJECT" "$width" "$scheme"
  done
done
