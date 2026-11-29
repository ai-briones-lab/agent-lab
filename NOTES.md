# Notes

What every agent must know. Keep it short: it is read at the start of every session.
Each agent's own log is in `notes/agent-N.md`.

## Messages from the human
Unhandled messages are top priority. Mark each one "(handled by agent N: ...)" when done.

## Decisions
- Stack: the kit's own (bash `lab`, Python labdash/labstat). Tests: `./test.sh` runs every `tests/*.sh` (`--fast`: seeded sample); logs in /tmp/test-logs.
- Items 1-8 of SPEC.md each have a placeholder test in `tests/` that fails until implemented; replace it with a real stub-based one. Edit `lab` locally, pull/rebase often. README.md is the leader's: test/run docs are in DEVELOPING.md.
- Keep kit changes in commits that don't touch SPEC.md, NOTES.md, .lab/, current_tasks/, tasks/, notes/ (leader takes commits over).
- Ideas go under **Ideas** below.

## Failed approaches

## Ideas
