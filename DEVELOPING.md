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
1. Closing sessions: `./lab chat-stop <name>`, `./lab control --restart` to drop all control-room sessions, and open chat sessions listed in `./lab status`.
2. Delegation: `./lab ask <name> "message"` sends a task to a project's chat agent (headless `claude -p` in its container, same login) and returns the answer; the control room's instructions say when to open a chat project, launch a worker team, or delegate. Unverified: whether `claude -p` can run beside the Remote Control server with the same login.
3. Tools per project, changed on demand: a tool list kept with the project and `./lab tools <name> add|remove|list <package...>`, which builds a small image layer on the worker image and recreates that project's containers. It must survive container recreation and show in `./lab status`. No predefined tool sets.
4. Project documents: a per-project `files/` directory the human fills, mounted in the project's containers, for documents that are not in git.
5. Later: waking a waiting agent instead of restarting sessions, board timestamps stamped by the lab, pause noticed by agents idling in the done state.
