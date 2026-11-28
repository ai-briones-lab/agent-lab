# Developing Agent Lab

The lab is developed inside itself: a chat agent works on this repository in the project `agent-lab` (`./lab chat agent-lab --from <this repository>`), in a container. This file is for that agent and for anyone else changing the code.

## How a change reaches the running lab
1. Work in your clone, commit on `main`, push with `git push origin HEAD:main`.
2. Nothing changes in the running lab until the human asks the control room for `./lab upgrade`. It shows them your commits, then `./lab upgrade --apply <commit>` runs every `tests/*.sh` and installs the commit only if all pass.
3. So tell the human, in the chat, when something is ready to install and what it changes for them.

## Rules
- Run all tests before every push: `for t in tests/*.sh; do bash "$t" || break; done`. They use stub `docker`, `curl` and `systemctl` and a throwaway lab in a temp directory, so they run in the container. A real Docker is not available here: what needs one can only be checked after the upgrade, so say so.
- Every new command or behavior gets a test in `tests/`, written against what the user sees, in the style of the existing ones.
- Small commits whose message says why. No `Co-Authored-By` or "generated with" lines: the upgrade refuses them.
- The upgrade only moves forward. Never rewrite pushed history. If the installed lab has commits you don't have, `git pull` them from the published repository first.
- Don't add `.lab/` or `current_tasks/`: those belong to worker-team projects and block the upgrade.
- The repository is public (GPL v3 or later). Nothing about a particular machine goes in: no addresses, host names, account names or tokens. Machine settings live in the untracked `lab.conf.local`.
- `CLAUDE.md` and `.claude/settings.json` are the control room's instructions and permissions, not yours. Change them with care and point the change out to the human: the control room holds the lab's credentials, and every command outside its allow list becomes a prompt on their phone.
- Code that the lab user runs outside containers (`lab`, `labstat.py`, `labdash.py`) must never run git commands inside a project's `upstream.git`, and must never run a project's code: agents can write there.

## Layout
`lab` is the CLI (bash). `labstat.py` and `labdash.py` are status and the dashboard (Python standard library only). `worker/` is the agent image and its loop. `templates/` is copied into new worker-team projects. `host/` holds example files for running the lab in a VM.

## What is planned next
Items A to D come from the control room's request of 2026-11-28, after a three-agent run that cost about 50 USD in four hours. Work on them one agent at a time, with tests, and have a second agent review before telling the human that something is ready for `./lab upgrade`.

A. Cut context rereading in worker sessions (`templates/` prompts and `worker/loop.sh`). Findings: every session starts near 19k tokens and grows 1 to 1.5k per tool call; no compaction ever happened; sessions that chained several tasks reached 150 to 210k tokens and cost 5 to 8 USD each (over half the bill), against 1 to 2 USD for sessions of about 40 turns. Almost all of the cost was cache reads.
  1. One task per session: after the task is pushed and its lock released, the agent ends the session instead of claiming another task.
  2. Keep tool output small: tests run with a failures-only summary written to a file, of which only the tail is read; large files are searched, never read whole.
  3. Fewer merge conflicts: agents lost many turns resolving conflicts in `tasks.json` and `NOTES.md`, which all of them edit. One file per task (status inside it) and per-agent or append-only notes.
  4. No scope creep: the task list grew from 30 to 45 because agents kept adding tasks after the definition of done was met. An agent may add a task only when the spec's definition of done requires it; otherwise it notes the idea and stops. When everything in the definition of done is verified, it writes `DONE.md`.
  5. Steering arrives too late: a steer message is only read at the start of the next session. Agents should look for new human messages each time they pull.

B. Switching worker billing between API and plan usage: `./lab auth status | plan | api`.
  - Both credentials stay stored under `secrets/` (the plan token from `claude setup-token`, and the API key); the command only selects which one workers get. It never prints a credential, and the control room never has to read `secrets/`.
  - `./lab auth status`, `./lab status` and `./lab doctor` show the current mode and whether each credential is present. In plan mode, costs are labelled as API-equivalent estimates, not a bill.
  - Running agents keep their mode until their project is stopped and started: say so clearly, and offer a flag that restarts them.
  - A way for the human to store or replace a credential without it passing through the control-room chat (for example a prompt in an SSH terminal).
  - Control-room permissions: `auth status` without a prompt; switching mode asks the human, since it changes who pays. `CLAUDE.md` says so, and the change is pointed out to the human.

C. Nice to have: per-session context size (start, peak) and turns in `./lab status --json` and the dashboard, so that long sessions are visible without parsing logs.

D. Delegation, raised in priority: `./lab ask <name> "message"` sends a message from the control room to a project's chat agent, which acts on it without the human relaying it (`./lab steer` only commits to `NOTES.md`, which a running chat session never sees). It works while the human's chat session is open, or says clearly why it cannot; returns the agent's answer, or at least an acknowledgement; runs on the same claude.ai login (plan usage, not the API); and needs no permission prompt in the control room. The control room's instructions say when to open a chat project, launch a worker team, or delegate. Open chat sessions are listed in `./lab status`: a project whose only agent is a chat agent was reported as stopped while the human was talking to it.

Then, as before:
1. Closing sessions: `./lab chat-stop <name>`, and `./lab control --restart` to drop all control-room sessions.
2. Tools per project, changed on demand: a tool list kept with the project and `./lab tools <name> add|remove|list <package...>`, which builds a small image layer on the worker image and recreates that project's containers. It must survive container recreation and show in `./lab status`. No predefined tool sets.
3. Project documents: a per-project `files/` directory the human fills, mounted in the project's containers, for documents that are not in git.
4. Later: waking a waiting agent instead of restarting sessions, board timestamps stamped by the lab, pause noticed by agents idling in the done state.
