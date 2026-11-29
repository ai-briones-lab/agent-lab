# agent-lab-team

## Goal
Work through the open backlog of the Agent Lab kit (this repository is a copy of the project `agent-lab`). A worker team implements the tasks below, each with a stub-based test. The chat session "agent-lab: Dashboard style and README" in the project `agent-lab` is the team's leader: it reviews this repository's `main`, brings the commits into `agent-lab`, and sends directions through `./lab steer`, which arrive in `NOTES.md`. Treat those messages as coming from the leader.

## Definition of done
All of `tests/*.sh` pass, and each of these is true and covered by a test:
1. **Screenshot script.** One command renders the dashboard from the test fixtures and writes PNGs of the main view and the project view, at desktop width and at 390 px, in at least the "mono" light and dark themes.
2. **Dashboard on a phone.** `tests/dashboard.sh` checks the viewport tag and the phone layout of both views, and the 390 px screenshots show no sideways scroll.
3. **Tools and files per project.** `./lab status` and the dashboard both show each project's extra tools and what is in its `/files` folder.
4. **Open sessions.** `./lab status` lists each open chat session of a project, including those opened with `--new`, and a command closes a single one.
5. **Idle containers.** `./lab status` shows the containers left by finished or stopped projects, and a command removes them.
6. **Commit hook chaining.** In a repository with its own `commit-msg` hook or `core.hooksPath` (husky style), a commit gets both attribution lines and the project's own hook still runs.
7. **Board timestamps.** The time of a board entry comes from the lab or from git, not from text an agent wrote.
8. **Rotation.** A command, or the upgrade, removes old worker images and session logs beyond a set number.

## How to verify
- `for t in tests/*.sh; do bash "$t" || exit 1; done` exits 0.
- Each item above has at least one test in `tests/` that fails without the change and passes with it, written against the stubs (stub `docker`, fixtures), as `DEVELOPING.md` requires.
- Item 1: run the screenshot command and open the PNGs; item 2: the 390 px PNGs show the whole page width.
- Item 6: the test builds a temporary repository with a husky-style hook, commits, and checks the message and the hook's own effect.

## Constraints
- Read `DEVELOPING.md` first and follow it: every behaviour gets a stub-based test; there is no real Docker and no running lab in the containers.
- Do not touch: the theme and CSS part of `labdash.py`, `README.md` (both belong to the leader), `CLAUDE.md`, `.claude/`, `lab.conf`, or anything machine-specific. The repository is public: no host names, addresses or credentials.
- Do not change the testing rule in `DEVELOPING.md`.
- `SPEC.md`, `NOTES.md`, `.lab/` and `current_tasks/` belong to this worker project, not to the kit: keep kit changes in commits that do not touch them, so the leader can take them over cleanly.
- Small commits, one task each, with the task number in the subject.
- Most tasks edit the single file `lab`: pull and rebase often, and keep changes local to the function at hand.
- Do not add tasks beyond the eight above. Ideas go in `NOTES.md` for the leader.

## Notes
- Not in scope, they need a decision from the user: the inner and outer repository, direct messaging between agents, dashboard actions with a login, rewriting old commits for attribution, `./lab doctor --deep`.
- Chromium is available in the containers for the screenshot script.
- `BACKLOG.md` has the background of each task.
