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
- Local commands (`.claude/local-commands/<name>.sh`, run by the hook `.claude/hooks/local-cmd.sh` when the human types `/<name>` in the control room) skip the model and therefore the permission list. Only `./lab` commands that change nothing go there, each with a stub skill `.claude/skills/<name>/SKILL.md` (`disable-model-invocation: true`) so that it shows in the `/` menu; `tests/localcmd.sh` checks both. This repository's `.claude/` is also loaded by your own sessions, so the commands exist here too, where `./lab` has nothing to show.
- Code that the lab user runs outside containers (`lab`, `labstat.py`, `labdash.py`) must never run git commands inside a project's `upstream.git`, and must never run a project's code: agents can write there.

## Layout
`lab` is the CLI (bash). `labstat.py` and `labdash.py` are status and the dashboard (Python standard library only). `worker/` is the agent image and its loop. `templates/` is copied into new worker-team projects. `host/` holds example files for running the lab in a VM.

## What is planned next
1. Closing sessions: `./lab chat-stop <name>`, and `./lab control --restart` to drop all control-room sessions.
2. Tools per project, changed on demand: a tool list kept with the project and `./lab tools <name> add|remove|list <package...>`, which builds a small image layer on the worker image and recreates that project's containers. It must survive container recreation and show in `./lab status`. No predefined tool sets.
3. Project documents: a per-project `files/` directory the human fills, mounted in the project's containers, for documents that are not in git.
4. Later: waking a waiting agent instead of restarting sessions, board timestamps stamped by the lab, pause noticed by agents idling in the done state.
5. Side sessions with a chat agent. The control room opens them by hand (`CLAUDE.md`, "A second chat session in the same project"). Two things are left to fix rather than document: such a session starts in permission mode `default` instead of the `bypassPermissions` the chat agent has (the control room cannot grant more than it has itself; a default mode set in the chat agent's own settings might do it, untried), and chat containers created before the hostname carried the project's name keep an environment named after a container id until they are recreated. A command such as `./lab chat <name> --new` would be cleaner if the lab can create sessions itself.
   **Asked by the human on 2026-11-28, to do first: every interactive (chat) session in a project container runs without permission prompts, whoever opens it.** The idea above was tried by hand and works: a user settings file in the chat home, `/home/chat/.claude/settings.json`, with `permissions.defaultMode` = `bypassPermissions` and `permissions.allow` = `["Bash", "Read", "Edit", "Write", "NotebookEdit", "WebFetch", "WebSearch"]`. In a chat container, a headless `claude -p --permission-mode default` was refused a Bash command before the file existed and ran it afterwards. Not yet confirmed with a real side session opened by the control room. To build: `worker/loop.sh` writes or merges these keys into that file at every start in chat mode, keeping other keys (the project `agent-lab` already has the file, placed by hand); a test in the style of `tests/chat.sh`; `CLAUDE.md` no longer says that a side session asks before it acts; the upgrade notes say that existing chat containers get it once they are recreated on the new image. Known limit, to state and not to fix: the edit tools still ask before writing under `.claude/` in every mode, shell commands do not.
6. Ideas left from the cost work, none of them asked for yet: a hook that hands a steer message to a running worker session at its next tool call instead of at its next pull; `./lab ask` continuing one conversation instead of starting a fresh session each time; a way to give an existing project the current prompts from `templates/`.

## What could only be checked in part
These were built with stub `docker` and a fake `claude`, so watch them on the first real run after an upgrade:
- Local commands (`/lab-status`, `/lab-logs`): the hook was tested by feeding it the JSON the hooks reference describes for `UserPromptExpansion`. Whether that event fires in a Remote Control session, and how many lines of a blocked command's output the phone shows, is not documented and was not tried. If the hook does not fire, the stub skill makes the control room run the command, at the usual cost.
- `./lab ask`: a headless `claude -p` beside an open Remote Control session, on the same login, was tried by hand in a chat container and works. The whole path through `docker exec` was not.
- The worker changes (one task per session, the wait while every task is claimed, the output caps, the context columns of `sessions.tsv`) have not run in a real worker container. `BASH_MAX_OUTPUT_LENGTH` and `CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS` are settings Claude Code 2.1 knows; that they cut output as intended was not measured.
- `./lab auth plan|api --restart` against real containers.
- That the environment of a chat agent is named after the container's hostname comes from the control room's observation; whether `--hostname <project>` gives `<project>:repo:<id>` shows on the first chat container created after the upgrade.
