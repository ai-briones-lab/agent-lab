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
- A tester agent ran no session at all in a small two-agent project: check that roles other than builder get work.
- Containers of finished or stopped projects stay up and idle (worker containers after `DONE.md`, a chat container after its project is stopped). Decide when they are removed, and show them in `./lab status`.
- The phone app keeps listing sessions that no longer exist and does not say so: the lab should be the place that tells which sessions are really open. `./lab status` now gives the number of open sessions per chat agent, not yet which ones.

## Control room permissions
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

## Inner and outer repository: agent state out of the delivered code
Asked by the human on 2026-11-29. Recorded only: nothing is designed or built. The next step is a design proposed to the human, not code.

**The need.** Agents need a git repository of their own for their working state: plans, state files, notes, the board, task locks, role instructions. The delivery repository, the one that gets published, must stay clean of agent files and of agent functions (hooks, scripts and instructions that exist only for the agents).

**Today.**
- A worker team keeps its state inside the delivered repository: `.lab/` (agent and bootstrap prompts, the bootstrapped marker), `NOTES.md` and `notes/agent-N.md`, the board and task list, `current_tasks/` (the locks), `DONE.md`. `./lab steer` and `./lab stop` write there too, and `./lab publish` pushes all of it to GitHub with the code.
- A chat agent has no versioned place for its state at all: what it does not put in the project's repository lives unversioned in `chat-home`.

**A hand-made trial, outside the kit.** In the project `nabla-poker` the chat agent has a private git repository at `/home/chat/agent-state` (in `chat-home`, so it survives the container) and an instruction in its `~/.claude/CLAUDE.md` never to commit agent files into `/work/repo`. Before designing, ask that agent what worked and what did not (`./lab ask nabla-poker`), and read its layout.

**What the design must answer.**
- Worker teams: where the state repository lives (a second bare repository beside the project's, mounted in each container?), and how agents claim tasks and read steering there. The locks rely on git's push as the atomic step: that must keep working across two repositories, and a commit of code and its task update are no longer one commit.
- Chat agents: the same layout as the workers or a simpler one, and whether the `nabla-poker` arrangement becomes the kit's. A project can have both a worker team and a chat agent: one state repository for the project, or one per kind of agent.
- What belongs to which side. Clear: locks, board, notes, prompts are state. To decide: the spec, the task list, `DONE.md`, the tests the agents wrote from the spec, a `CLAUDE.md` in the delivered code that a later human reader would want.
- How the delivery repository is kept clean: by instruction only (as in the trial), or enforced (a hook on the upstream that refuses agent paths, a check in `./lab publish`).
- What `./lab publish` pushes: the delivery repository only. Whether the state repository is ever published (a second private repository?) or never leaves the server.
- What reads the state today and has to follow it: `./lab status`, `./lab wait`, `./lab steer`, `./lab stop` (clears locks), `./lab view`, the dashboard, the worker loop's check for claimed tasks and for `DONE.md`.
- Migration of an existing project: moving the agent files out of a repository that has history, with agents stopped. Whether the old history is left as it is (agent files stay in past commits) or rewritten before the first publish; what happens to a project already published with agent files in it.
- Backup of the state repository: it is no longer carried by the project's clones or by GitHub. For a chat agent it sits in `chat-home` only, and `./lab rm` deletes it. Decide where a copy goes and when.
- `--from <repo>`: starting from an existing repository becomes cleaner (nothing of the lab is added to it); check that this holds.

## Commit identity and attribution: a proposal, not built
Asked on 2026-11-29 after the chat agent of a public project could not tell which identity was meant. Today `worker/loop.sh` sets `agent-N <agent-N@lab.local>` in every container at each start (`agent-0` for a chat agent), the lab's own commits are `human <human@lab.local>`, and `./lab publish` pushes them as they are.

**Proposed.**
- One setting for the lab, `LAB_GIT_EMAIL` in `lab.conf.local`: the e-mail every agent commits with, for instance the human's GitHub noreply address, so that published commits are tied to their account. Names stay `agent-N`: the worker loop tells task locks apart by the author name (`all_claimed`), and the history keeps saying which agent did what.
- One setting per project for chat agents, `./lab identity <name> "Name <email>"` kept in `project.env`: for a repository that came with `--from` and whose history carries a person's name. Not for workers, for the reason above.
- Both reach containers as environment variables at creation, like `LAB_TOOLS`, and the text in `lab_notes` names the identity that is really set.
- The trailer: Claude Code adds `Co-Authored-By` to commit messages unless told otherwise, which is how a commit that `LAB_UPGRADE_REFUSE` refuses got into the lab's own project. A lab-wide choice, `LAB_GIT_TRAILER=no`, written into the agents' Claude Code settings by the worker loop (the setting's name to be checked against the installed version), would settle it at the source instead of in each agent's instructions.

**To decide first.** Whether agent commits should look like the human's at all, on GitHub: it hides which commits a person wrote. And whether `human@lab.local` for the lab's own commits gets the same e-mail.
