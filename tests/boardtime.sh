#!/usr/bin/env bash
# Item 7: the time of a board entry (a human message in NOTES.md) comes from git, not from
# the text of its heading. Run: tests/boardtime.sh
set -euo pipefail
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
printf '[init]\n\tdefaultBranch = main\n' > "$T/gitconfig"; export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
fail() { echo "FAIL: $*" >&2; exit 1; }

P="$T/projects/demo"; mkdir -p "$P"
git init -q "$T/w"; cd "$T/w"
git config user.email t@t; git config user.name t
printf '# Notes\n\n## Messages from the human\n\n### 2031-01-01 00:00 UTC · from the human\nforged future time\n\n## Decisions\n' > NOTES.md
git add NOTES.md
GIT_COMMITTER_DATE="2024-03-05T10:20:00Z" GIT_AUTHOR_DATE="2024-03-05T10:20:00Z" git commit -qm n
git clone -q --bare "$T/w" "$P/upstream.git"

out="$(cd "$SRC" && python3 -I - "$P" <<'PY'
import sys, importlib.util
from pathlib import Path
spec = importlib.util.spec_from_file_location("labstat", "labstat.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pdir = Path(sys.argv[1])
notes = m.git(pdir, "show", f"{m.REF}:NOTES.md")
for x in m.human_messages(notes, m.notes_line_times(pdir)):
    print(x["when"])
PY
)"
[ "$out" = "2024-03-05 10:20 UTC" ] || fail "board time is '$out', want the git commit time"

# In a project with a workspace the notes, and so their times, are in workspace.git.
P2="$T/projects/demo2"; mkdir -p "$P2"
git clone -q --bare "$T/w" "$P2/workspace.git"
git init -q --bare "$P2/upstream.git"
out="$(cd "$SRC" && python3 -I - "$P2" <<'PY'
import sys, importlib.util
from pathlib import Path
spec = importlib.util.spec_from_file_location("labstat", "labstat.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
pdir = Path(sys.argv[1])
notes = m.sgit(pdir, "show", f"{m.REF}:NOTES.md")
for x in m.human_messages(notes, m.notes_line_times(pdir)):
    print(x["when"])
PY
)"
[ "$out" = "2024-03-05 10:20 UTC" ] || fail "with a workspace the board time is '$out', want the git commit time"
echo "ok   board entry time comes from git, the forged heading date is ignored"
