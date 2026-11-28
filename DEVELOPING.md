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
1. Closing single sessions. `./lab chat-stop <name>` and `./lab control --restart` close all of an agent's sessions at once; nothing closes one session, or tells which ones are open (see `BACKLOG.md`).
2. Tools per project, a first version: `./lab tools <name> add|remove|list` keeps Debian package names in `projects/<name>/tools` and builds `lab-tools-<name>` on the worker image whenever one of the project's containers is created. Not built: packages from pip or npm, the dashboard showing the tools, and telling which running containers still lack them.
3. Project documents, a first version: `./lab files <name>` and a read-only `/files` in every container of the project. Not built: a way to fill it from the phone, and showing the folder in `./lab status` and on the dashboard.
4. Later: waking a waiting agent instead of restarting sessions, board timestamps stamped by the lab.
5. Side sessions with a chat agent. `./lab chat <name> --new [--title T] [--prompt P]` opens one from the server: an interactive `claude --remote-control` in the chat container, in a terminal made by `script`, tried for real in this project's container on 2026-11-28 (titled, connected, ran its prompt, link printed after 4 s). It runs in mode `acceptEdits`, because `bypassPermissions` in a terminal stops at a confirmation dialog; its free hand comes from the settings that `worker/loop.sh` (`free_hand`) keeps in the chat home: `permissions.defaultMode` and an allow list of the built-in tools. The same settings serve sessions that another session creates with its session tools, which always start in mode `default`: confirmed the same day by such a session, where shell commands and edits ran unasked. Known limit, to state and not to fix: the edit tools still ask before writing under `.claude/` in every mode, shell commands do not. Left to do: sessions opened with `--new` are separate processes, so `./lab status` does not count them (it reads the Remote Control server's capacity line) and nothing closes one of them short of `./lab chat-stop` or the app; chat containers created before the hostname carried the project's name keep an environment named after a container id until they are recreated.
6. Ideas left from the cost work, none of them asked for yet: a hook that hands a steer message to a running worker session at its next tool call instead of at its next pull; `./lab ask` continuing one conversation instead of starting a fresh session each time; a way to give an existing project the current prompts from `templates/`.

## What could only be checked in part
These were built with stub `docker` and a fake `claude`, so watch them on the first real run after an upgrade:
- Local commands (`/lab-status`, `/lab-logs`): the hook was tested by feeding it the JSON the hooks reference describes for `UserPromptExpansion`. Whether that event fires in a Remote Control session, and how many lines of a blocked command's output the phone shows, is not documented and was not tried. If the hook does not fire, the stub skill makes the control room run the command, at the usual cost.
- `./lab ask`: a headless `claude -p` beside an open Remote Control session, on the same login, was tried by hand in a chat container and works. The whole path through `docker exec` was not.
- The worker changes (one task per session, the wait while every task is claimed, the output caps, the context columns of `sessions.tsv`) have not run in a real worker container. `BASH_MAX_OUTPUT_LENGTH` and `CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS` are settings Claude Code 2.1 knows; that they cut output as intended was not measured.
- `./lab auth plan|api --restart` against real containers.
- That the environment of a chat agent is named after the container's hostname comes from the control room's observation; whether `--hostname <project>` gives `<project>:repo:<id>` shows on the first chat container created after the upgrade.
- `./lab control --restart` was tested with a stub `tmux`. Run from inside the control room, it relies on a detached helper (`setsid`) surviving the end of the tmux session it was started in, and under the systemd unit on the new tmux server staying in the service: watch the first real one.
- `./lab link` on a real login: whether `~/.local/bin` is on `PATH` depends on the machine's shell profile; the command says so when it is not.
- `./lab tools`: the image build (a Dockerfile on standard input, `apt-get` in it) ran only against the stub. The first real `./lab tools <name> add <package>` shows whether it builds, how long it takes, and whether a second build is served from docker's cache.
- `/files` in containers and the note in the chat agent's memory file: only the functions were run, not a container.
- `./lab chat <name> --new`: the session script ran for real inside a chat container, started by hand. The path from the host (`docker exec -d` with the title and prompt in the environment, the link read back from `logs/chat/sessions/`) ran only against the stub. In a chat container without the settings file of `free_hand` (created before it, never restarted on the new image) such a session asks before each command.
