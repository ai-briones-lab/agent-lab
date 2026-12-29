# Backlog: ideas and findings from before the lab developed itself

Collected while the lab was set up and its first projects ran. None of it is scheduled, and neither is the list of what is not built in `DEVELOPING.md`: the human decides what comes next. Take items from here when they fit, and delete them here once they are planned or done.

## What the human asked for, in their words
- Capabilities first (agents that really work, control from the phone), the dashboard last.
- The kit may be rewritten where that gives a better result: its first version was written quickly by a small model.
- From the chat with the main agent: open a session on a project, where the agent sees only that project's documents; keep talking to the main agent, which delegates to the others; close sessions; fewer approval prompts on the phone.
- Everything the lab publishes stays open source (GPL v3 or later). Projects are private by default.

## Findings from the first projects
- Agents wait by ending and restarting sessions: in a three-agent run, about 6 of 14 sessions only wrote "nothing for me", roughly a third of the cost. Waiting should cost nothing. Done for the case where every open task is claimed (the loop waits without a session); an agent whose tasks are blocked for another reason still finds out inside a session.
- Agents invent the timestamps they write on the shared board (out of order, in the future). Times should come from the lab or from git.
- `NOTES.md` fills up with waiting lines. New projects give each agent its own `notes/agent-N.md`; check on the next run that the shared file stays short.
- A tester agent ran no session at all in a small two-agent project: check that roles other than builder get work.
- Containers of finished or stopped projects stay up and idle (worker containers after `DONE.md`, a chat container after its project is stopped). Decide when they are removed, and show them in `./lab status`.
- The phone app keeps listing sessions that no longer exist and does not say so: the lab should be the place that tells which sessions are really open. `./lab status` now gives the number of open sessions per chat agent, not yet which ones.

## Control room permissions
- When the control room worked on the kit directly, every `git fetch`, `python3` and `docker` call became a phone prompt. With `./lab upgrade` it should never need those: check that its instructions leave no reason to.

## Messaging between agents
Today agents talk only through files in git. The idea of direct messages (one container per project holding all its agents) rests on assumptions nobody verified: that headless sessions can message each other, how such messages appear in the logs. Before building anything, a 30-minute trial with two real sessions in one container.

## Dashboard
- It is read-only today. Wanted later: actions (pause, resume, steer, stop), for signed-in devices only (`labchat.py`), the way chats are read.
- It must work well on a phone: a main view, a project view, and their phone versions.
- It listens on the loopback address only. How the human reaches it (tunnel, VPN) is a matter of their machine, not of this repository.

## Upgrade, things not yet proven
- The first upgrades through `./lab upgrade --apply` should confirm: one prompt on the phone for `--apply` and none for the preview; the worker image build; the dashboard restart from the control room's environment.
- Tests that need a real Docker run nowhere today. A small test that the lab user can run after an upgrade (`./lab doctor --deep`?) would close that gap.
- Nothing rotates old worker images or session logs.

## Inner and outer repository: what is left
Built on 2026-11-30 for new projects, for `lab team` and for chat agents (`README.md`, "How a project runs"; `DEVELOPING.md`). Left open:
- Migration of projects from before workspaces: planned, as a dashboard command (`DEVELOPING.md`, "What is not built").
- Backup: the workspace never leaves the server and `./lab rm` deletes it. Decide where a copy goes and when.
- The `nabla-poker` trial (a private repository in the chat agent's home, by hand): that agent was never asked what worked. Its project is of the older layout; ask it when it is migrated.
- A team's branch is never brought up to `main` by the lab: the chat agent merges. A team started long after the branch was made works on old code until someone does.
- `lab team` on a project whose chat container is older than its workspace: the agent only stands in the workspace, and is told how to lead, after `./lab chat-stop` and `./lab chat`.

## Commit identity and attribution: decided on 2026-11-29, what is left
The human decided: agents are the authors of their work, under `<project>/agent-N`; each commit ends with `Assisted-by: <model>`, because they need to know which model did what; and they are named as `Co-authored-by:`, because all the work is done by agents and would otherwise never count as theirs on GitHub. Claude Code's own co-author line is not kept: it claims an authorship, and it lists Claude as a contributor of every repository. Built as a commit hook (`commit_hook` in `worker/loop.sh`) and `LAB_GIT_COAUTHOR`.

Left open:
- Commits made before the setting do not count. The human allows rewriting history; nothing does it yet. A command that rewrites a project's unpublished commits to carry the lines would have to stop its agents first.
- A project with its own `commit-msg` hook or `core.hooksPath` gets neither line: chain to it instead of standing aside.
- The name does not say which session of a chat agent made a commit. The session link Claude Code offers would, but it is a private address in a public history.

## Renaming a project
There is no `./lab rename <old> <new>`. On 2026-11-30 the lab's own project was renamed by hand (to tell it apart from the installed folder and the GitHub repository, which keep the old name), and it took three steps nobody would guess: move the folder under `projects/`, fix the address of origin in `view/.git/config`, and fix `SOURCE` in the `project.env` of every project copied from it. Worth a command, since each step missed fails late and quietly. It would have to:
- refuse while the project's agents or chat container run (their mounts and container names carry the old name), or stop them first;
- move the folder and rewrite every absolute path that holds the name: the view's origin, `SOURCE` of projects copied from it, and whatever else a search of `projects/*/project.env` and the git configs turns up;
- say what it does not change: the authors of existing commits (`<old>/agent-N`), the chat agent's home and memory folder, the repository on GitHub (`./lab publish` goes by the project's name, so a renamed project would publish to a new repository unless told otherwise), and `LAB_UPGRADE_PROJECT` when the renamed project is the lab's own (print the line to put in `lab.conf.local`).
