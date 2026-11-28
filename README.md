# Agent Lab

Run teams of Claude agents on your home server, and start, watch and steer them from your phone or computer.

It copies the setup Anthropic described in [Building a C compiler with a team of parallel Claudes](https://www.anthropic.com/engineering/building-c-compiler): each agent is Claude Code in a loop inside its own Docker container, agents coordinate through a shared git repo and lock files, and there is no orchestrator. It adds the session hand-off ideas from [Effective harnesses for long-running agents](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents): a bootstrap session, a JSON task list, shared notes, and a test script that defines "done".

```
 phone / laptop                         home server
┌──────────────────┐        ┌─────────────────────────────────────────────┐
│ Claude app       │◄──────►│ control room: claude remote-control (tmux)  │
│ → Code tab       │ Remote │   reads CLAUDE.md, runs ./lab               │
│                  │ Control│                                             │
│ browser          │◄──────►│ dashboard: ./lab dashboard (read-only)      │
│ (via Tailscale)  │        │                                             │
└──────────────────┘        │ project "foo"                               │
                            │   upstream.git ◄─push/pull─┬ agent 1 (docker)│
                            │   logs/, control/PAUSE     ├ agent 2 (docker)│
                            │                            └ agent 3 (docker)│
                            └─────────────────────────────────────────────┘
```

## What you need

- A Linux machine that stays on, with Docker, git, Python 3.8+ and tmux.
- A Claude Pro, Max, Team or Enterprise plan. Remote Control (the phone part) works only with a claude.ai login, not with an API key.
- The Claude app on your phone, signed in to the same account.
- Optional but recommended: [Tailscale](https://tailscale.com) on the server and your devices, to open the dashboard from anywhere without exposing it to the internet.

## Setup

1. **Install Claude Code on the server** and sign in: follow https://code.claude.com/docs/en/setup, then run `claude` and `/login` with your claude.ai account. While you're in there, run `/config` and turn on **Push when Claude decides** so the control room can notify your phone.

2. **Copy this folder** to the server (for example `~/agent-lab`) and run:
   ```bash
   cd ~/agent-lab && ./setup.sh
   ```
   This checks the tools, creates the folders and builds the worker image.

3. **Give the workers a credential** in `secrets/worker.env`, keeping one line:
   - `CLAUDE_CODE_OAUTH_TOKEN=...` from `claude setup-token`. This runs on your subscription, so all agents share your plan's usage limits, and they'll hit them quickly. When they do, the agents back off and retry on their own.
   - or `ANTHROPIC_API_KEY=...` from the Claude Console. This is pay-as-you-go: set a spend limit in the Console, and optionally `LAB_MAX_BUDGET_USD` in `lab.conf` to cap each session.

4. **Start the control room**:
   ```bash
   ./lab control
   tmux attach -t lab-control
   ```
   Answer the one-time prompts (enable Remote Control, trust the folder), press space and scan the QR code with your phone, then detach with `Ctrl+B` then `D`.

5. **Check everything**: `./lab doctor`

6. **Optional: dashboard on your phone and laptop.**
   ```bash
   ./lab dashboard            # listens on 127.0.0.1:8787
   tailscale serve --bg 8787  # private HTTPS URL, only reachable from your tailnet
   ```
   Put the URL in `LAB_DASHBOARD_URL` in `lab.conf` so the control room can hand it to you. The dashboard is read-only and updates live: what needs your attention, progress and pace per project, each agent's last day of sessions and commits, the task list, and a log that follows along. To try it without agents: `python3 tests/fixtures.py /tmp/fakelab && LAB_ROOT=/tmp/fakelab LAB_DOCKER=/tmp/fakelab/docker python3 labstat.py serve`.

7. **Optional: start at boot.** `./setup.sh --systemd` installs user services for the control room and the dashboard. Then run `sudo loginctl enable-linger $USER` so they keep running when you're logged out. Agent containers restart by themselves (`--restart unless-stopped`).

## Using it from your phone

Open the Claude app, tap **Code**, and open the **Agent Lab** session or start a new session on your server. Then just talk to it:

- *"New project: a CLI that converts my bank's CSV exports into a monthly budget report. 3 agents."* It asks a couple of questions, writes a spec, shows you a summary, and launches after you say go.
- *"How are my projects doing?"*
- *"Tell the agents to use SQLite instead of JSON files."* (`lab steer`)
- *"Pause the budget project."* / *"Add a reviewer agent."* / *"Stop it."*
- *"Ping me when it's done or if it gets stuck."* You'll get a push notification.

From your computer, use the same session at https://claude.ai/code, the dashboard, or `./lab` over SSH.

## How a project runs

1. `lab new` creates `projects/<name>/upstream.git` with your `SPEC.md`, the agent prompts in `.lab/`, `NOTES.md` and `current_tasks/`, then starts the containers.
2. **Agent 1 bootstraps** (`.lab/INIT_PROMPT.md`): a skeleton, `test.sh` (with a `--fast` sample mode), and `tasks.json`. The other agents wait for `.lab/bootstrapped`.
3. **Every session after that** (`.lab/AGENT_PROMPT.md`), each agent clones the repo fresh, reads the spec, notes and git log, claims one task with a lock file, works on it, tests, updates notes and tasks, pushes, and releases the lock. Then the loop starts a new session.
4. When everything in the definition of done is verified, an agent writes `DONE.md` and all agents go idle.

You can edit `.lab/AGENT_PROMPT.md` in a project's repo to change how its agents behave, or `templates/` to change it for future projects.

### Files on the server

```
agent-lab/
  lab, labstat.py, lab.conf     CLI, status, settings
  lab.conf.local                optional: settings of this machine, not tracked by git
  labdash.py                    the web dashboard (./lab dashboard)
  CLAUDE.md, .claude/           instructions and permissions for the control room
  worker/                       Dockerfile and loop.sh for agent containers
  templates/                    prompts, NOTES.md and SPEC template copied into new projects
  drafts/                       specs the control room writes before launching
  secrets/worker.env            worker credential (chmod 600)
  secrets/github.env            optional GitHub token for ./lab publish (chmod 600)
  secrets/chat-login/           claude.ai login shared by all chat agents (./lab chat-login, once)
  projects/<name>/
    upstream.git                the shared repo: the real project
    view/                       a clone for you to read; ./lab steer pushes from here
    logs/agent-N/               session logs (stream-json), sessions.tsv, state.json
    control/PAUSE               present = paused
    project.env                 agent count, roles, model, where it was published
```

### Publishing a project to GitHub

`./lab publish <name>` creates a repository named after the project under `LAB_GITHUB_OWNER` (set it in `lab.conf`) and pushes the project's `main` branch to it. The repository is private unless you add `--public`. Running it again pushes the new commits; it never changes the visibility of a repository that already exists. If the project has no license file, the one named by `LAB_PUBLISH_LICENSE` is added first (by default the lab's own, GPL v3).

It needs a GitHub token in `secrets/github.env`, as a single line `GITHUB_TOKEN=...`, with `chmod 600`. Use a fine-grained token limited to that organization, with Administration and Contents set to read and write: a dedicated organization keeps the token away from your personal repositories. The token is used by `./lab` on the server only. Agent containers never see it.

### Letting the lab upgrade itself

The lab can be developed like any of its projects. `./lab chat agent-lab --from <git URL of this repository>` creates a project that is an unchanged copy of the lab and starts a chat agent in it. That agent works in its container, where nothing asks for permission, and pushes to the project's `main` branch. Nothing it does reaches the running lab by itself.

- `./lab upgrade` shows what the project has that the running lab does not: the commits, the files, and a note when the control room's instructions or permissions change. It runs none of the new code.
- `./lab upgrade --apply <commit>` takes exactly the commit that was shown, runs every script in its `tests/` on a separate copy, and builds the worker image from it. If anything fails, the running lab is left as it was. Otherwise the lab's files move to that commit, the dashboard service restarts, and the commit is pushed to the remote named by `LAB_UPGRADE_PUSH` if you set one (with the token from `secrets/github.env`).
- `./lab upgrade --rollback` returns to the version and worker image from before the last upgrade. It does not rewrite what was pushed.

The control room asks you before the last two (`.claude/settings.json`). That approval matters: the tests and the new version run as your lab user, outside any container, so read what `./lab upgrade` shows before you agree. Agents that are already running keep the previous worker image until their project is stopped and started again.

Keep the settings of your machine in `lab.conf.local`, which git ignores: an upgrade refuses to run over tracked files that were edited by hand. The project must contain the installed version (the upgrade only moves forward), so a change made elsewhere has to be pulled into the project first.

## Costs and safety

- Every agent is a full Claude Code session running nonstop. Start with 2–3 agents, watch the cost line in `lab status`, then scale. The cost figures are Claude Code's own estimates. On a subscription they show the equivalent API cost, not a bill.
- Agents run with permission prompts off, so the container is the safety boundary. Each one sees only its project's repo, its log folder and the pause flag, plus the internet. Never mount your home directory into the containers, and don't put secrets in specs.
- `test.sh` decides what "done" means. Agents optimize for passing it, so a weak test suite gives you a weak result. Look at the result yourself before you rely on it.
- The repo refuses force-pushes and branch deletions, so git history can always get you back to a good state.

## Troubleshooting

- `./lab doctor` checks the usual problems.
- **Remote Control won't start:** an API key in the environment takes priority over your login. `./lab control` unsets it, but check `~/.claude/settings.json` too. Also update Claude Code.
- **An agent is in backoff:** sessions are failing fast, usually because of usage limits or a bad token. `./lab logs <name> <agent>` shows the error.
- **No output for a long time:** usually a hung command. `docker restart lab-<name>-<N>` restarts that agent.
- **A task stays locked after a crash:** agents clear locks older than 6 hours. `./lab stop` clears all of them.
- **Projects need other tools** (Rust, Go, Playwright...): add them to `worker/Dockerfile`, run `./lab build`, then restart agents with `./lab stop <name> && ./lab start <name>`.

## License

Copyright (C) 2026 Andres Briones

Agent Lab is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It comes with no warranty. See [LICENSE](LICENSE).
