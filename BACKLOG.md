# Backlog: ideas and findings from before the lab developed itself

Collected while the lab was set up and its first projects ran. None of it is scheduled: the plan lives in `DEVELOPING.md`. Take items from here into the plan when they fit, and delete them here once they are planned or done.

## What the human asked for, in their words
- Capabilities first (agents that really work, control from the phone), the dashboard last.
- The kit may be rewritten where that gives a better result: its first version was written quickly by a small model.
- From the chat with the main agent: open a session on a project, where the agent sees only that project's documents; keep talking to the main agent, which delegates to the others; close sessions; fewer approval prompts on the phone.
- Everything the lab publishes stays open source (GPL v3 or later). Projects are private by default.

## Findings from the first projects
- Agents wait by ending and restarting sessions: in a three-agent run, about 6 of 14 sessions only wrote "nothing for me", roughly a third of the cost. Waiting should cost nothing. Done for the case where every open task is claimed (the loop waits without a session); an agent whose tasks are blocked for another reason still finds out inside a session.
- Agents invent the timestamps they write on the shared board (out of order, in the future). Times should come from the lab or from git.
- `NOTES.md` fills up with waiting lines. New projects give each agent its own `notes/agent-N.md`; check on the next run that the shared file stays short.
- `./lab pause` is not noticed by agents idling in the done state (they sleep 300 s before looking).
- A tester agent ran no session at all in a small two-agent project: check that roles other than builder get work.
- Containers of finished or stopped projects stay up and idle (worker containers after `DONE.md`, a chat container after its project is stopped). Decide when they are removed, and show them in `./lab status`.
- The phone app keeps listing sessions that no longer exist and does not say so: the lab should be the place that tells which sessions are really open. `./lab status` now gives the number of open sessions per chat agent, not yet which ones.

## Control room permissions
- The allow rule `Bash(git -C projects/*)` is broader than what the control room needs (reading a project's view): it also allows writing, and running git inside `upstream.git`, which the kit itself avoids. Narrow it to what reading needs, or replace it with a `./lab` command that shows project files.
- When the control room worked on the kit directly, every `git fetch`, `python3` and `docker` call became a phone prompt. With `./lab upgrade` it should never need those: check that its instructions leave no reason to.

## Bringing another project's work into the lab
A dashboard was once developed in a separate project (`lab-dashboard`) and brought into the kit by hand, with a cherry-pick and a conflict. `./lab upgrade` only takes the lab's own project. Either the lab's project pulls from other projects itself, or a command adopts one: decide, and document the way.

## Messaging between agents
Today agents talk only through files in git. The idea of direct messages (one container per project holding all its agents) rests on assumptions nobody verified: that headless sessions can message each other, how such messages appear in the logs. Before building anything, a 30-minute trial with two real sessions in one container.

## Dashboard
- It is read-only today. Wanted later, in this order: actions (pause, resume, steer, stop) and, with them, a login.
- It must work well on a phone: a main view, a project view, and their phone versions.
- Screenshots of the real dashboard in the README.
- It listens on the loopback address only. How the human reaches it (tunnel, VPN) is a matter of their machine, not of this repository.

## Upgrade, things not yet proven
- The first upgrades through `./lab upgrade --apply` should confirm: one prompt on the phone for `--apply` and none for the preview; the worker image build; the dashboard restart from the control room's environment.
- Tests that need a real Docker run nowhere today. A small test that the lab user can run after an upgrade (`./lab doctor --deep`?) would close that gap.
- Nothing rotates old worker images or session logs.
