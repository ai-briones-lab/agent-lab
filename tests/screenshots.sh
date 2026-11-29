#!/usr/bin/env bash
# Item 1/2: `./lab screenshots <outdir>` renders the dashboard from tests/fixtures.py (headless chromium)
# and writes <outdir>/{main,project}-{desktop,phone}-mono-{light,dark}.png.
# desktop = 1240 px wide, phone = exactly 390 px wide (the page has no sideways scroll).
# Skipped (exit 0, says so) when no chromium is on the machine.
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
command -v chromium >/dev/null || command -v chromium-browser >/dev/null || { echo "SKIP: no chromium"; exit 0; }
"$SRC/lab" screenshots "$T/out" > "$T/log" 2>&1 || { tail -n 5 "$T/log" >&2; fail "./lab screenshots failed"; }
for view in main project; do for kind in desktop phone; do for mode in light dark; do
  f="$T/out/$view-$kind-mono-$mode.png"
  [ -s "$f" ] || fail "missing $(basename "$f")"
  python3 -I - "$f" "$kind" <<'PY' || fail "$(basename "$f"): bad PNG size"
import struct, sys
d = open(sys.argv[1], "rb").read(24)
assert d[:8] == b"\x89PNG\r\n\x1a\n", "not a PNG"
w, h = struct.unpack(">II", d[16:24])
want = 390 if sys.argv[2] == "phone" else 1240
assert w == want and h > 300, f"{w}x{h}, want width {want}"
PY
  echo "ok   $(basename "$f")"
done; done; done
for view in main project; do for kind in desktop phone; do
  cmp -s "$T/out/$view-$kind-mono-light.png" "$T/out/$view-$kind-mono-dark.png" && fail "$view-$kind: light and dark are identical"
done; done
[ "$(cmp -s "$T/out/main-phone-mono-light.png" "$T/out/project-phone-mono-light.png" && echo same)" != same ] || fail "main and project views are identical"
echo "ok   light differs from dark, views differ"
