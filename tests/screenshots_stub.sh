#!/usr/bin/env bash
# Item 1: ./screenshots.sh renders the dashboard on the fixture lab and writes PNGs of the main and the
# project view, at 1240 and 390 px, in mono light and dark. A stub Chromium stands in for the browser: it
# fetches the page it is given (so the dashboard really serves it) and writes a PNG file.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$T/chromium" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    --screenshot=*) file="${a#*=}" ;;
    --window-size=*) size="${a#*=}" ;;
    --blink-settings=*) scheme="${a#*=}" ;;
    http*) url="$a" ;;
  esac
done
body="$(curl -fs "$url")" || exit 1
grep -q 'name=viewport' <<<"$body" || exit 1
printf '\x89PNG stub %s %s %s\n' "$size" "$scheme" "$url" > "$file"
echo "$size $scheme $url" >> "$CHROMIUM_LOG"
STUB
chmod +x "$T/chromium"

CHROMIUM="$T/chromium" CHROMIUM_LOG="$T/log" PORT="${PORT:-8798}" "$SRC/screenshots.sh" "$T/out" >"$T/stdout" 2>"$T/stderr" \
  || { cat "$T/stderr" >&2; fail "screenshots.sh failed"; }
for v in main project; do for w in desktop phone; do for s in light dark; do
  [ -s "$T/out/$v-$w-mono-$s.png" ] || fail "missing $v-$w-mono-$s.png"
done; done; done
[ "$(wc -l < "$T/stdout")" -eq 8 ] || fail "should print the 8 file names"
grep -q '^1240,[0-9]* preferredColorScheme=1 http://127.0.0.1:[0-9]*/$' "$T/log" || fail "main view, desktop, light not requested"
grep -q '^390,[0-9]* preferredColorScheme=0 http://127.0.0.1:[0-9]*/p/pixel-quest$' "$T/log" || fail "project view, 390, dark not requested"
echo "ok   screenshots.sh writes main and project views, desktop and 390 px, light and dark"

# no browser: a clear failure
mkdir "$T/bin"; ln -s "$(command -v dirname)" "$T/bin/dirname"
out="$(env -i PATH="$T/bin" "$(command -v bash)" "$SRC/screenshots.sh" "$T/out2" 2>&1)" && fail "should fail without a browser"
grep -q 'no Chromium' <<<"$out" || fail "no clear message without a browser: $out"
echo "ok   a missing browser is reported"
