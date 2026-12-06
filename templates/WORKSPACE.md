# Workspace of {{PROJECT}}

This folder is the agents' workspace: a git repository of its own, where the agents of this project keep what is theirs. Nothing in it is ever published. This file is read at the start of every session here; it belongs to the agents and the human, so keep it short and true.

## Layout
- `repo/`: the project's code, a separate git repository. Only its `main` branch is published. No agent file goes in there: no plans, notes, prompts, task lists or locks.
- `repos/<name>/` and `data/`, when the project has them: further code repositories, each with its own git and its own repository on GitHub (not tracked here), and the databases and other data that the repositories share, which this repository tracks: commit them here at each state worth keeping. Say below what each repository is for.
- `CLAUDE.md` (this file): what every agent of this project must know. A `CLAUDE.md` inside `repo/` is part of the code, for whoever works on it later.
- `.planning/`: `STATE.md` (done, in progress, blocked, next), `plans/<slug>.md`, `decisions/NNN-<slug>.md`.
- `.claude/`: skills, agent definitions and scripts of this project. Claude Code asks before each write under `.claude/`: write through the links in `.agent/` (`.agent/skills/...`, `.agent/agents/...`, `.agent/scripts/...`), which need no prompt.
- With a worker team: `SPEC.md`, `tasks/`, `current_tasks/` (locks), `NOTES.md`, `notes/`, `.lab/` (the team's prompts), `DONE.md`. An earlier team's files are under `.planning/teams/`.

## Two repositories, two pushes
- Here: `git add <paths> && git commit && git push origin HEAD:main`. `origin` is the project's workspace repository on the lab server.
- The code: the same commands inside `repo/`, whose `origin` is the project's code repository. The git status a session is shown at its start is this workspace's, not the code's: run `git -C repo status` for that.
- A commit never spans both. Push the code first, then what records it here (a task marked done, a note).
