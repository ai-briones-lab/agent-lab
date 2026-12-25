# Workspace of {{PROJECT}}

This folder is the agents' workspace: a git repository of its own, where the agents of this project keep what is theirs. Nothing in it is ever published. This file is read at the start of every session here; it belongs to the agents and the human, so keep it short and true: a line that stops being true is rewritten or removed, not added to.

## Now
@.planning/HEADLINE.md

## Layout
- `repo/`: the project's code, a separate git repository. Only its `main` branch is published. No agent file goes in there: no plans, notes, prompts, task lists or locks. A `CLAUDE.md` inside `repo/` is part of the code, for whoever works on it later.
- `repos/<name>/` and `data/`, when the project has them: further code repositories, each with its own git and its own repository on GitHub (not tracked here), and the databases and other data that the repositories share, which this repository tracks: commit them here at each state worth keeping. Say below what each repository is for.
- `.planning/`: what is open, and nothing that is finished.
  - `HEADLINE.md`: one line, what is being worked on and what waits for the human. The lab shows it as the project's headline.
  - `STATE.md`: what waits for the human, what is in progress, what comes next. Under 20 lines; read it before work.
  - `plans/<piece>.md`: for work that takes more than a session: goal, what is out of scope, steps, a check per step. Deleted when the piece closes.
  - `decisions.md`: only choices that still bind and show nowhere else, one dated line each with the reason.
  - What was done is in git (`git log`), in no file.
- `scripts/` and `rules/`: scripts and rules of this project (`rules/<part>.md` with `paths:` loads only when a file of that part is read: use it for how one part works, once this file grows). Write there, by those paths. `.claude/scripts` and `.claude/rules` are links to them, so Claude Code finds the rules.
- `.claude/`: skills (`.claude/skills/`) and agent definitions (`.claude/agents/`), and nothing that does not have to be there: a write into `.claude/` can stop at a prompt, and a session nobody watches then waits for the human.
- With a worker team: `SPEC.md`, `tasks/`, `current_tasks/` (locks), `NOTES.md`, `notes/`, `.lab/` (the team's prompts), `DONE.md`. That board is the team's and keeps its own shape. An earlier team's files are under `.planning/teams/`.

## How we work
- Closing a piece of work is one commit: delete its plan, write what stays true where it is useful, rewrite `STATE.md` and the headline.
- Lasting feedback from the human becomes a line in this file, with its reason.
- `/tidy` audits all of the above against the code and git.

## Two repositories, two pushes
- Here: `git add <paths> && git commit`, and `git push origin HEAD:main` when the workspace has a remote (a project with a worker team; otherwise it lives in this folder alone).
- The code: the same commands inside `repo/`. The git status a session is shown at its start is this workspace's, not the code's: run `git -C repo status` for that.
- A commit never spans both. Push the code first, then what records it here.
