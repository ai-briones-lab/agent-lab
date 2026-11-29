# Done
All 8 backlog items are implemented, each with a stub-based test in `tests/`
(screenshots, phone, toolsfiles, sessions, idle, hooks, boardtime, rotation).
Run: `for t in tests/*.sh; do bash "$t" || exit 1; done` (or `./test.sh`): 22/22 pass.
Screenshots: `./screenshots.sh`. Rotation: `./lab prune --keep N`.
