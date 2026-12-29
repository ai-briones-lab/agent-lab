# Agent Lab

Run teams of Claude agents on your home server, and start, watch and steer them from your phone or computer.

It copies the setup Anthropic described in [Building a C compiler with a team of parallel Claudes](https://www.anthropic.com/engineering/building-c-compiler): each agent is Claude Code in a loop inside its own Docker container, agents coordinate through a shared git repo and lock files, and there is no orchestrator. It adds the session hand-off ideas from [Effective harnesses for long-running agents](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents): a bootstrap session, a JSON task list, shared notes, and a test script that defines "done".

```
 phone / laptop                         home server
┌──────────────────┐        ┌─────────────────────────────────────────────┐
│ Claude app       │◄──────►│ control room: claude remote-control (tmux)  │
│ → Code tab       │ Remote │   reads CLAUDE.md, runs ./lab               │
│                  │ Control│                                             │
│ browser          │◄──────►│ dashboard: ./lab dashboard                  │
│ (via Tailscale)  │        │                                             │
└──────────────────┘        │ project "foo"                               │
                            │   upstream.git ◄─push/pull─┬ agent 1 (docker)│
                            │   logs/, control/PAUSE     ├ agent 2 (docker)│
                            │                            └ agent 3 (docker)│
                            └─────────────────────────────────────────────┘
```

## What it looks like

The pictures show a lab with made-up projects (`tests/fixtures.py`), not a real one.

**The dashboard.** What needs your attention comes first, then every project's open chats: which one works, which one has ended its turn and is yours, a link that opens it in the Claude app, and under each chat the subagents it started, with those that finished in the last hour. A chat whose turn ended is not counted as yours while nothing was said in it, while a command it started still runs ("background work"), or when it is a thread that answered you, unless the last thing it posted seems to ask you something: that is read from its words (a question mark, "please", "your yes"), so it is a guess. Your answer in the thread, or one that the project's chat passes on to it, settles it; one you gave in another thread cannot be seen. Chats on the server itself are there too. A thread of a Claude project whose process the app ended for being silent is folded under "paused", apart from those that are open, unless it seems to have asked you something: then it counts as your turn. A message in the thread starts it again, and one you closed in the app can stay in that list for a day. Worker teams follow, with their progress and what each agent is doing.

![The dashboard's overview: how many chats work and how many are yours, what needs attention, and each project's open chats with their subagents](docs/img/overview.png)

**One project.** Progress and pace, tasks done over time, each agent's last 24 hours of sessions and commits, the task list, your messages and the latest commits.

![A project's page with its progress, a chart of tasks done over time, a timeline per agent, tasks, agents and commits](docs/img/project.png)

**An agent's log**, following along while it works, with filters for messages, tools and errors.

![An agent's log: what it said and the tools it called, line by line](docs/img/log.png)

**On a phone**, the same pages in one column.

<img src="docs/img/phones.png" width="640" alt="The overview and a project's page at phone width">

**In the terminal**, and through the control room from the Claude app, `./lab status` tells the same story.

![Output of ./lab status: per project its state, tasks, commits and cost, and per agent what it is doing](docs/img/status.png)

**A chat, to read.** What was said, each tool call with its result, and every code change as a diff, also those a shell command made; the subagents one tap away. See "Reading the chats".

<img src="docs/img/chat.png" width="640" alt="A chat at phone width: messages, tool calls and a diff; and the same chat's code changes by file">

**Themes.** The dashboard looks like a terminal. `mono` is the default and follows your system's light or dark setting; the links at the foot of every page switch to `paper`, `tokyo`, `ember`, `sand` or `phosphor`, and your browser remembers the choice.

![The same project page in the six themes](docs/img/themes.png)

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
   This checks the tools, creates the folders, builds the worker image and makes `lab` a command (a link in `~/.local/bin`, or in `LAB_BIN_DIR`): in a new terminal you can type `lab status` in any directory instead of `./lab status` in this one. On a lab set up before this existed, run `./lab link` once. This page keeps writing `./lab`, which always works from the lab's folder.

3. **Give the workers a credential.** Each command asks for it at a prompt and stores it in `secrets/worker.env`:
   - `./lab auth set plan`: the token printed by `claude setup-token`. Workers then run on your subscription: all agents share your plan's usage limits, and they'll hit them quickly. When they do, the agents back off and retry on their own.
   - `./lab auth set api`: an API key from the Claude Console. This is pay-as-you-go: set a spend limit in the Console, and optionally `LAB_MAX_BUDGET_USD` in `lab.conf` to cap each session.

   You can store both and switch with `./lab auth plan` or `./lab auth api` (see [Who pays for the workers](#who-pays-for-the-workers)).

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
   Put the URL in `LAB_DASHBOARD_URL` in `lab.conf` so the control room can hand it to you. The dashboard changes nothing in a project (its one page that acts is `logins`, see "When a Claude login ends") and updates live: what needs your attention, the open chats with their subagents, progress and pace per worker team, each agent's last day of sessions and commits, the task list, and a log that follows along. It comes in six themes, chosen at the foot of each page and kept in a cookie of your browser. To try it without agents: `python3 tests/fixtures.py /tmp/fakelab && LAB_ROOT=/tmp/fakelab LAB_DOCKER=/tmp/fakelab/docker LAB_PROC=/tmp/fakelab/proc python3 labstat.py serve`.

7. **Optional: start at boot.** `./setup.sh --systemd` installs user services for the control room and the dashboard. Then run `sudo loginctl enable-linger $USER` so they keep running when you're logged out. Agent containers restart by themselves (`--restart unless-stopped`).

## Using it from your phone

Open the Claude app, tap **Code**, and open the **Control room** session or start a new session on your server (the app lists the server under the name of the lab's folder; sessions started there are titled `control-room-...`). Then just talk to it:

- *"New project: a CLI that converts my bank's CSV exports into a monthly budget report. 3 agents."* It asks a couple of questions, writes a spec, shows you a summary, and launches after you say go.
- *"How are my projects doing?"*
- *"Tell the agents to use SQLite instead of JSON files."* (`lab steer`)
- *"Pause the budget project."* / *"Add a reviewer agent."* / *"Stop it."*
- *"Ping me when it's done or if it gets stuck."* You'll get a push notification.
- *"Ask the budget project's agent to add a --quiet flag to the report."* (`lab ask`: the project's chat agent does it and reports back)
- *"Switch the workers to my plan."* (`lab auth plan`, after you approve the prompt)
- `/lab-status` or `/lab-logs budget 2`: the raw output of `lab status` and `lab logs`, run by a plugin on the server. The model is not called, so these use no usage.

From your computer, use the same session at https://claude.ai/code, the dashboard, or `./lab` over SSH.

## How a project runs

A project is two git repositories. The **code** is what you asked for and the only thing that is ever published. The **workspace** is where the agents stand and keep what is theirs: their `CLAUDE.md`, `.claude/`, plans in `.planning/`, and a worker team's spec, task list, locks and notes. In a container the workspace is `/work` and the code is the repository inside it, `/work/repo`. Nothing of the lab is added to the code.

Where the two live depends on who works in the project. A **worker team** shares them: `projects/<name>/upstream.git` (the code) and `projects/<name>/workspace.git`, which every container clones and pushes to. A **chat agent alone** needs neither: its project is its own folder, `projects/<name>/work`, with the workspace and the code in it, and the code goes from there to GitHub (see "Talking to a project's agent"). The lab does not look into that folder; when it needs the code (`./lab view`, `./lab publish`, `./lab upgrade`), it asks git inside the agent's container for the `main` branch the agent has committed. The shared repositories are made the moment a team arrives (`./lab new`, or `./lab team` in a project that exists, from what its chat agent has committed), and `./lab origins <name>` says whether a project has them.

1. `lab new` creates both, puts your `SPEC.md`, the agent prompts in `.lab/`, `NOTES.md`, `notes/` and `current_tasks/` into the workspace, then starts the containers.
2. **Agent 1 bootstraps** (`.lab/INIT_PROMPT.md`): in the code, a skeleton and `test.sh` (with a `--fast` sample mode); in the workspace, the task list, one file per task in `tasks/`. The other agents wait for `.lab/bootstrapped`.
3. **Every session after that** (`.lab/AGENT_PROMPT.md`), each agent clones both afresh, reads the spec, notes and git log, claims one task with a lock file (the push to the workspace decides who has it), works on it in the code, tests, pushes the code, updates its task file and its own notes, and releases the lock. Then the session ends and the loop starts a new one.
4. When everything in the definition of done is verified, an agent writes `DONE.md` and all agents go idle.

### A worker team in a project you already have

`./lab team <name> --spec FILE` gives an existing project a worker team, beside its chat agent if it has one (this is how a team works on the lab itself). The team's board goes into the workspace and its code to a branch of its own, `team` (`--branch` names another), so `main` stays what you publish and upgrade from. The project's chat agent leads the team from its own clones, with nothing to carry: it fetches the branch and merges what is good into `main`, and it gives directions by committing a message or a task to the workspace. The code repository refuses a `main` that carries a team's files (`.lab/`, `current_tasks/`). A later `lab team` starts on a fresh board and keeps the earlier one under `.planning/teams/`.

`./lab import <name> <other>` brings the `main` of another project of the lab into this one as the branch `from-<other>`, for its chat agent to look at and merge (in a project without shared repositories the branch is handed straight to the agent's clone).

`./lab origins <name> --retire` is for a project made by an earlier version, or one whose team is over: when its chat agent works alone, it sets `upstream.git` and `workspace.git` aside in `projects/<name>/retired-<time>/` (nothing is deleted) and the lab reads the project from the agent's folder from then on. It first checks, inside the agent's container, that the agent's own `main` contains what the repositories' `main` holds, in the code and in the workspace, and refuses otherwise; it names the branches that exist only in the folder set aside. A later `./lab team` makes new repositories from the agent's `main`.

Projects created before workspaces keep their layout (a team's files in the code) and go on working; nothing migrates them yet. A chat-only one whose code is clean gets its workspace when its chat container is next created.

You can edit `.lab/AGENT_PROMPT.md` in a project's workspace to change how its agents behave, or `templates/` to change it for future projects. A project keeps the prompts it was created with: a change to `templates/` (also one that comes with an upgrade) only reaches new projects.

### A swarm: a team that a project's own agent asks for

`./lab swarm <name> on` lets a project's chat agent ask for a worker team by itself, within limits you set. It gets no `./lab` command, no Docker and no key: its command `lab-swarm` writes a request file (a task, a number of agents, a budget), and a timer on the server (`./lab swarm tick`, every minute, a systemd user timer that `on` installs) does the rest. No container is restarted for it.

- **The limits** (`./lab swarm limits`): $20 per swarm, $100 per calendar month, 7 agents, 4 hours of work, 2 GB of memory per agent, one swarm at a time on the whole server. A request over a limit is refused with the reason; one that has to wait for memory or for another swarm keeps its place for 24 hours.
- **The work** happens in a project of its own (`<name>-swarm-N`) on a copy of what the project has committed on `main`, so `./lab status`, `logs` and `steer` work on it. Agent 1 splits the task, the others work through it and check each other, and at the end agent 1 writes the report.
- **The result** goes to the project's agent: a report, the findings, and the code as a branch (`swarm/<key>`) that it reviews and merges. The project's files are never changed. The copy is then removed.
- **The money**: always the API key, never your plan. 15% is kept for the report and the rest is divided evenly; a session can spend at most what is left of its agent's share, and one that was killed counts as its whole allowance. Claude Code goes by its own estimate and can pass the cap a little, and a worker holds the key, so the hard stop is a spend limit or prepaid credits in the Claude Console. Teams you start by hand don't count towards the month.
- **The data**: `./lab swarm <name> data on` also lets its swarms read the project's whole `/work` folder, read-only, with what git ignores. Files named `.env*` (down to four folders deep) and what you name with `--hide` are covered. Everything else in there can be read by agents with Internet access: look for stored keys first (`~/.local/bin/lab-swarm check-secrets` in the project's container lists names of files, never their content).
- `./lab swarm` shows the month and the last requests, `./lab swarm stop <id>` ends one with a report (`--now`: without), `./lab swarm <name> off` takes the command away. The timer needs `sudo loginctl enable-linger $USER` to run while you are logged out.

### Keeping sessions cheap

A session pays for its whole context again at every step, so cost grows with the square of a session's length: a session of 40 steps costs a dollar or two, one that chains several tasks and reaches 150k tokens costs several times that. The prompts and the loop are built around this:

- **One task per session.** After its task is pushed, an agent ends the session; the next one starts with a small context.
- **Small tool output.** Tests and builds write to a file and agents read its last lines. The loop also caps what one command or one file read can return (`BASH_MAX_OUTPUT_LENGTH`, `CLAUDE_CODE_FILE_READ_MAX_OUTPUT_TOKENS`).
- **No shared files to fight over.** Each task is its own file, each agent writes its own `notes/agent-N.md`, and the shared `NOTES.md` is merged by union, so agents don't spend turns resolving conflicts.
- **No invented work.** Agents add a task only when the definition of done needs it, and write `DONE.md` when it is met. While every open task is claimed by another agent, the loop waits instead of starting a session that would find nothing to do.
- **Steering in mid-session.** Agents look for new messages from you (`lab steer`) each time they pull, not only when a session starts.

`./lab status` and the dashboard show each session's turns and how far its context grew (`context 19k→87k`), and the dashboard flags sessions beyond 120k tokens.

### Files on the server

```
agent-lab/
  lab, labstat.py, lab.conf     CLI, status, settings
  lab.conf.local                optional: settings of this machine, not tracked by git
  labdash.py                    the web dashboard (./lab dashboard)
  labchat.py                    the chats on the dashboard: reading them, hiding secrets
  docs/img/                     the pictures in this README
  CLAUDE.md, .claude/           instructions and permissions for the control room
  .claude/lab-local/            plugin: slash commands that run without a model call (/lab-status, /lab-logs)
  worker/                       Dockerfile and loop.sh for agent containers
  templates/                    prompts, NOTES.md, the workspace's CLAUDE.md and the SPEC template for new projects
  drafts/                       specs the control room writes before launching
  secrets/worker.env            worker credentials: plan token and/or API key (chmod 600)
  secrets/worker.mode           which of the two workers get: plan or api (./lab auth)
  secrets/github.env            optional GitHub token for ./lab publish (chmod 600)
  secrets/chat-login/           claude.ai login shared by all chat agents (./lab chat-login, once)
  secrets/services/<name>/      host, port, user and password of a project's services (./lab service)
  projects/<name>/
    upstream.git                the code, shared by a worker team (only in a project that has, or had, one)
    workspace.git               the agents' workspace, shared likewise: their CLAUDE.md, plans, a team's board and locks
    retired-<time>/             the two repositories of a project that gave them up (./lab origins --retire)
    tools                       Debian packages its agents get on top of the worker image (./lab tools)
    files/                      documents you give the agents outside git (./lab files), read-only in /files
    services/<service>/data/    the data of a service beside the chat agent (./lab service): a database's files
    view/                       a copy of the code's main for you to read (./lab view)
    workspace/                  a copy of the workspace to read; ./lab steer pushes from here
    logs/agent-N/               session logs (stream-json), sessions.tsv, state.json
    logs/chat/                  the chat agent's state and log; asks/ holds ./lab ask messages and answers
    chat-home/                  the chat agent's home: its settings, memory and session transcripts
    work/                       the chat agent's folder (/work): the workspace and, in repo/, the code, as it left them
    control/PAUSE               present = paused
    project.env                 agent count, roles, model, where it was published, its own cores and memory
```

### Who pays for the workers

Worker agents run on one of two credentials, both kept in `secrets/worker.env`:

- **plan**: the token from `claude setup-token`. Sessions count against your subscription's usage limits and nothing is billed per token. The costs the lab shows for such sessions are what they would have cost at API prices, not a bill.
- **api**: an API key. Every session is billed to the API account.

`./lab auth status` shows which one is in use and which are stored, never the credentials themselves; `./lab status` and `./lab doctor` show it too, and the dashboard labels plan usage as such and warns about agents still running on the other credential. `./lab auth plan` and `./lab auth api` switch. A container only ever receives the chosen credential, and a running agent keeps the one it was started with: the switch applies to agents started afterwards, or to all of them right away with `--restart` (which cuts their current sessions short). The control room asks for your approval before switching, because it changes who pays.

Store or replace a credential with `./lab auth set plan` or `./lab auth set api`, in a terminal on the server: it is typed at a prompt and never appears on a command line. The command refuses to run inside a Claude session, and the control room is not allowed to run it, so a credential never has to pass through a chat. Storing one does not change the mode in use. Chat agents are not concerned: they always run on the claude.ai login.

### Talking to a project's agent

`./lab chat <name>` starts one agent in the project that you talk to from the Claude app (Code tab), on the claude.ai login you give it once with `./lab chat-login`. When that login ends, every chat agent shows `needs-login`: `./lab chat-login --all` (a link, then `--code`) signs in once and brings each of them back, recreating those started before the last upgrade or still signed out, except one in which a `./lab ask` is at work. `./lab status` shows such a project as `chat` with the number of sessions you have open. `./lab chat <name> --new --title "..." --prompt "..."` opens one more session with that agent from the server, beside the ones you opened in the app, and prints its link; this is how the control room opens a side session for you. The agent works in a folder of the project that stays, `projects/<name>/work` (in its container `/work`): its two repositories with their uncommitted changes, branches and stashes, and whatever else it keeps there. `./lab chat-stop <name>` ends the agent and the sessions open with it: its container is removed, and the folder, the login, the settings and the memory stay as they are. `./lab chat <name>` brings it back on the current worker image, in the same folder. `./lab stop <name>` and `./lab start <name>` are for the worker team only: neither stops, removes or starts the chat agent's container, which only `./lab chat` starts and only `./lab chat-stop` ends. `./lab status` and `./lab chat-stop` tell a chat container that is stopped (`./lab chat` starts it again as it is) from a project that has none (`./lab chat` creates one). The lab makes that folder once, for a new project (the workspace, and the code as an unchanged copy of `--from` or one empty commit), and from then on neither reads nor changes it from outside: what it needs to know it reads from the status file the container writes, or asks git inside the container. Only `./lab rm` deletes it. A project created this way has no `upstream.git` and no `workspace.git` (see "How a project runs"); one from an earlier version keeps them until `./lab origins <name> --retire`. A chat container created before this kept the folder inside itself: the first `./lab chat-stop` copies it out to `projects/<name>/work` before removing the container, and leaves the container alone if it cannot. Every session in a chat container works without permission prompts, whoever opened it (only edits under `.claude/` still ask).

Each agent is told how things stand around it, so that it does not have to ask: workers in the header of every session (their remote, that GitHub is out of reach, the tools of the image and of the project), a chat agent in a block that the lab keeps at the top of its memory file `~/.claude/CLAUDE.md` (what survives its container, where to commit, its commit identity, what `./lab publish` does, how sessions share the one working tree, how to get a tool through `./lab tools`). The block is written again at each start of the container; the rest of the file belongs to the agent and to you. What every session needs is a short block at the top of the agent's own `CLAUDE.md`; what is needed now and then (leading a worker team, GitHub keys, further repositories, the commit hook's edge cases, the container) is in skills named `lab-...` that the lab writes into the agent's home with this project's facts, and that the agent loads when the topic comes up. A chat agent also gets the lab's skills in its home (`worker/skills/` in the kit, copied to `~/.claude/skills/` at each start of its container): today `tidy`, which audits the files that steer the agent in its project (`CLAUDE.md`, rules, state, plans, memory) so that nothing finished or outdated stays in them, and changes them only when asked.

**Something that runs when the container starts.** A project may need a process up whenever its container is (a watcher, a scheduler), also right after the container was recreated and before anyone opens a session. The agent keeps an executable script at `/work/scripts/on-start` in its folder, and the loop in the container runs it, by the path `/work/.claude/scripts/on-start` that links there, once at each start: as the container's user, in the background, with no arguments, and ended if it still runs after 120 seconds. A missing, slow or failing script changes nothing about the start. Its output goes to `projects/<name>/logs/chat/on-start.log`; `./lab status` says when it last ran, and gives a line that starts with `WARNING start script:` when it failed, was ended, or never finished. The lab itself never runs the script: it runs inside the container, like everything of the agent's. Chat agents only; worker containers run none.

`./lab ask <name> "message"` lets the control room hand that agent a message without you relaying it. The message starts a separate headless session in the chat agent's container: same clone, same login (plan usage, never the workers' API key), same project instructions and memory, beside whatever session you have open. It does the work and its answer is printed. If it takes longer than `--wait` seconds (100 by default), the command returns a request id and `./lab ask <name> --result [id]` prints the answer later; `LAB_ASK_TIMEOUT` (30 minutes) bounds one request. Two things to know: the session you have open does not see the message or the answer, and both sessions work in the same files, so don't have them edit the same thing at once.

### Documents that are not in git

`./lab files <name>` prints the folder of a project where you put documents for its agents that do not belong in the repository (papers, exports, data), and lists what is there. Copy files into it on the server. Every container of the project sees the folder read-only at `/files`: worker sessions are told when it holds something, a chat agent has a note in its memory. The documents are never committed, published or run by the lab. Containers created before a project had the folder don't see it until they are recreated; the command says so.

### Reading the chats

A thread in a Claude project shows what the agent posts, not what it does. On the dashboard, "read the chat" under an open chat shows all of it: messages, each tool call with its input and result, code changes as diffs, and each subagent's own chat. "All chats" on a project lists closed ones too, for as long as Claude Code keeps them, and "Chats on the lab server" the control room and other sessions of this machine's user. A page follows a chat at work while you stay at its end. "Code changes" lists every change of a chat by file. Nothing can be written to a chat from there.

- **Who can open them.** Whoever reaches the dashboard: there is no sign-in, so let only your own devices reach it (VPN, Tailscale, SSH tunnel). As with `logins`, the chats open only while the dashboard listens on `127.0.0.1`, where project containers cannot reach it, and under `localhost`, an IP address, a `*.ts.net` name or the name in `LAB_DASHBOARD_URL`. Otherwise an agent could read the chats of every project. What forwards the dashboard to your devices must not offer it to the containers either.
- **Likely secrets are hidden.** Known forms of keys and tokens, private keys, passwords in addresses, values named `password`, `token`, `secret` and the like, and the values in the lab's own `secrets/*.env` and `secrets/services/` are shown as `••••••`. This is a guess by form: a secret that looks like ordinary text is shown.
- **Where it comes from.** The transcripts Claude Code writes in the agent's home (`projects/<name>/chat-home`), read on this machine. No container has to be recreated for it, and an agent's `/work` is still never opened. A change that a command made is a diff only when Claude Code recorded it (recent versions do). Projects outside the lab have no transcripts here.

### Status files: what the dashboard shows of a place it does not look into

The dashboard and `./lab status` only observe. Of a chat agent's folder they see nothing directly: that folder is the agent's, and its code may go straight to GitHub. Which chats are open the dashboard reads by itself, from the files Claude Code keeps in the agent's home and the machine's list of processes, so it does not matter how old the chat container is. For the rest the agent's container writes, every minute, a small file about its own place, and the lab shows what the file says. The same file format serves projects that live outside the lab altogether (another machine, another VM): put `<name>.json` into the folder `status/` of the lab, by whatever means you have, and the project appears on the dashboard under "Outside the lab" and in `./lab status`, read-only. Nothing in the lab can act on it.

```json
{"format": 1, "name": "ankivm", "written": 1796216742,
 "headline": "Deck export works, cleaning up tags",
 "sessions": 2,
 "commits": [{"sha": "4e9e667", "time": 1796216463, "author": "someone", "subject": "Export decks"}],
 "branch": "main", "commit_count": 100, "unpushed": 0, "dirty": 2,
 "agents": [{"role": "tester", "task": "Run the export suite"}],
 "repos": [{"name": "api", "branch": "main", "commit_count": 40, "unpushed": 1, "dirty": 0,
            "commits": [{"sha": "9a1c2f0", "time": 1796216000, "author": "someone", "subject": "Read the shared database"}]}]}
```

- `format` is `1`, `name` the project's name (lowercase letters, digits and dashes, as the file is named), `written` the time the file was made, in seconds since 1970.
- `headline` is one line for a person; `sessions` the number of sessions open; `commits` the last ones, newest first, at most ten.
- `oom_kills` and `oom_at` are optional: how many processes the kernel ended for lack of memory since the container started, and when the count last moved (seconds since 1970).
- `on_start` is optional: how the project's start script went at the last start of the container, with `state` (`running`, `ok`, `failed` or `timeout`), `at` (when it was started, seconds since 1970), `code` (its exit code) and `seconds` (how long it took).
- `steering_bytes` and `state_lines` are optional: the size of what every session of the agent reads at its start beyond the lab's own block (the workspace's `CLAUDE.md`, rules without `paths:`, the index of its memory folder), and the length of `.planning/STATE.md`. Past 12000 bytes or 40 lines, `./lab status` and the dashboard say so: these files only grow unless the agent tidies them (its skill `tidy`), and old lines in them mislead it.
- `branch`, `commit_count`, `unpushed`, `dirty` and `agents` are optional. `dirty` is the number of files changed and not committed. `agents` lists the subagents at work right now, each with a `role` and a short `task`.
- `chats` is optional: the chats open right now, at most twenty, each with an `id`, a `title`, its `state` (`busy`, `idle` or `waiting`), `started`, `since` (when the state changed) and `active` (when it last wrote; all in seconds since 1970), a `link` (its id in the Claude app, `session_...`) and its own `agents`: `role`, `task`, `finished`, `started` and `moved` (when it last wrote). For a project of the lab the dashboard uses it only when it cannot read the chats itself. Where neither tells, it says how many chats are open and not which, and names the project under the totals, which leave it out. A chat's title and its subagents' short tasks are shown; what was said in it is never in the file, because it would then reach every page of the dashboard, `/api/status` and `./lab status`.
- `repos` is optional: the project's further repositories (see "Several repositories in one project"), at most twenty, each with a `name` (letters, digits, dots, dashes and underscores) and the same `branch`, `commit_count`, `unpushed`, `dirty` and `commits` as the code's. A project that has any is shown with one line per repository, the code's first.
- A file older than five minutes (`LAB_STATUS_STALE`, in seconds, in the dashboard's environment) is shown as stale, with its age and what it last said: that is not an error. A file that is not valid, larger than 256 kB or a link is ignored, and every field is checked and shown as text.
- A file named like a project of the lab is ignored: the lab's own projects are not replaced from outside.

For a chat agent the file is `projects/<name>/logs/chat/status.json`. Its headline is the first line of `.planning/HEADLINE.md` in the agent's workspace, which the agent keeps; its subagents are those the sessions in the container have started and not finished.

### When a Claude login ends

A claude.ai login has a fixed last date, about a month after the sign-in. Using it or renewing it does not move that date; only signing in again does, and it can end at any time in the three days before. The lab has two: this machine's own (`~/.claude`, the control room's) and the one all chat agents share (`secrets/chat-login/`).

- `./lab login` shows when each ends. `./lab status` and the dashboard warn from `LAB_LOGIN_WARN` days (7) before the last date.
- **A notification on your phone:** `./lab notify on` makes a private topic at [ntfy.sh](https://ntfy.sh); subscribe to it in the app "ntfy", then `./lab notify test`. The dashboard, while it runs, sends one message per login when the warning starts, one when the login can end any day, and one when it has ended. They pass through that service, whoever knows the topic can read them, and they say only which login and which dates. `./lab notify on https://your.server/topic` uses a server of your own, `off` stops them. Nothing is sent until you turn it on.
- **Signing in again from the dashboard:** the line `Claude logins` at the foot of every page, which also says how long the login is good. It gives a sign-in link and takes the code claude.ai shows. No Claude has to be signed in for it, nor any container running, and the old login stays in use until the new one is complete, so do it before the end. The same page can restart the control room. In a terminal: `./lab login agents` or `./lab login lab`.

This page has no password: whoever can open the dashboard can use it and put the lab on another Claude account. It therefore works only while the dashboard listens on `127.0.0.1` (reached through `tailscale serve` or an SSH tunnel), under `localhost`, an IP address, a `*.ts.net` name, or the name in `LAB_DASHBOARD_URL`.

### Deploy keys: the agent pushes to GitHub itself

`./lab key <name>` gives a project a deploy key, an SSH key that GitHub attaches to one repository. From then on the project's chat agent pushes its code to that repository itself, whenever it decides, and nothing has to be published for it.

- The command makes the key pair, keeps it in `secrets/keys/<name>/`, and prints the public key with the steps on GitHub: create the repository if it does not exist, open its settings, Deploy keys, add the key and tick "Allow write access". Run the command again to see the key and the steps again; the private key is never printed.
- `./lab key <name> --add` does those steps for you, with the token in `secrets/github.env` (the one `./lab publish` uses, see below): it adds each key of the project that is not on its repository yet, the write key and a `--write` key with write access and a `--read` key read-only, and creates a repository the project pushes to (its code's, or one given with `--write`) when it does not exist, private unless you add `--public`. Since this gives an agent write access to a repository, the control room cannot run it without your approval on the phone (`.claude/settings.json`, "ask"), and the token is read by `./lab` alone. A repository is created only under `LAB_GITHUB_OWNER`; a repository that is only read is never created. Only the repository the command is about is created: the code's with `./lab key <name> --add`, the one named with `--write OWNER/REPO --add` or `./lab repo <name> add OWNER/REPO --add`. Another repository of the project that is missing (deleted on GitHub, say) is left missing, with a note that names the command that would create it again. Running it again changes nothing: a key that is there is reported as such. The token needs "Administration: read and write" on the repository (a classic token: the scope `repo`); without it the command says so and adds nothing, and the steps by hand remain. A key found with the wrong access, or in use on another repository, is reported with what to delete on GitHub: GitHub does not change a key's access.
- The repository is `LAB_GITHUB_OWNER/<name>`. A project copied from a repository of that account goes back to it, the lab's own project goes back to where the lab is installed from, and `--repo OWNER/REPO` names another. A project's code goes to one repository.
- `./lab key <name> --write OWNER/REPO` makes a second key, for one other repository the agent should push to: shared data kept outside the code (a folder the code's repository ignores, which the agent makes a repository of its own), or a second code repository. It is a key of its own, since GitHub attaches a deploy key to one repository; add it there with write access, by hand or with `--add` (`./lab key <name> --write OWNER/REPO --add` makes the key and adds every key of the project that is missing on GitHub, in one approval). The code's repository stays the one of `--repo`: publishing and upgrading follow that one only. Repeat it for a further repository. The agent's instructions name each repository and the ssh host that carries its key (`lab-key-OWNER--REPO`), and git picks the key by the repository's address.
- `./lab key <name> --read OWNER/REPO` makes a second key, for a repository the agent should only read. Add it there without write access. Giving `--write` to a repository that had `--read` (or the reverse) makes a new key and says to delete the old one on GitHub.
- The key folder is mounted read-only into that project's chat container, and into no other container. A key made while the container runs is taken up within a minute, and the agent's instructions then say what it can push to; a container created before this version has to be recreated once (`./lab chat-stop <name>`, `./lab chat <name>`).
- What the key can do is decided by GitHub: each reaches its one repository, and nothing else of the organization or of your own account.
- `./lab publish` refuses a project that has a key. Worker containers get no key: a team's code reaches GitHub when the chat agent merges and pushes it.
- Inside containers, `ssh` runs as your uid. The worker image knows the user with uid 1000 only, and `ssh` refuses to run for a user it cannot name: if your lab user has another uid, add a line for it to `/etc/passwd` in `worker/Dockerfile` and rebuild.

### Several repositories in one project

Some projects are more than one repository: two services and a library, say, each with its own history and its own repository on GitHub, developed together against the same databases. They stay one project in the lab, with one chat agent, one workspace and one folder, so that everything they share is in one place.

- `./lab repo <name> add OWNER/REPO` gives the project a further repository. It is `./lab key <name> --write OWNER/REPO` under another name: a deploy key of its own, added on GitHub by hand or with `--add` (which also creates the repository, private, when it does not exist; `--public` as for `./lab key`). Two repositories of one project need two names, whoever owns them.
- The agent keeps the code in `/work/repo`, as before, and each further repository in `/work/repos/<REPO>`, named as on GitHub. It is told so, with the address and the key of each, within a minute.
- Data that the repositories share, such as SQLite databases, lives in `/work/data`: outside every code repository, at one path for all of them. The agent's workspace, the private repository at `/work`, tracks it: the agent commits the databases there at each state worth keeping, which gives them a history to go back to without publishing anything. That history is on the server only (the workspace of a project without a worker team has no remote), so it is not a backup: data that must exist elsewhere gets a repository of its own on GitHub, or a backup of the server.
- `./lab repo <name>` lists the repositories a project has a key for. `./lab status <name>` and the project's page on the dashboard show where each stands, from the agent's status file: branch, number of commits, the last one, commits not pushed and files not committed. The agent's line names the repositories with commits that are not pushed.
- `./lab repo <name> rm OWNER/REPO` takes the key away again. The agent's folder stays, and so do the repository and the key on GitHub, which you delete there.
- A workspace made by an earlier version ignores only `/repo/`: its agent is told to add `/repos/` to the workspace's `.gitignore`.
- Not built: a worker team works on the code's repository only, and `./lab view` shows the control room that one and the workspace.

### A database beside the agent

An agent's container has no Docker, so it cannot start a database server itself. `./lab service <name> add sqlserver` has the lab run one beside it:

- **What runs:** Microsoft SQL Server (`mcr.microsoft.com/mssql/server:2022-latest`; another tag with `LAB_SQLSERVER_IMAGE` in `lab.conf.local`), Developer edition. Starting it accepts Microsoft's license terms for you; that edition is for development and testing, not for production data. It may use up to 2 cores and 3 GB of memory, and SQL Server is told to stay under 2 GB.
- **Who reaches it:** the project's chat agent, as `sqlserver:1433`, and nobody else. Each project gets a Docker network of its own without Internet and without a way to the machine, the service is on that network only, no port is published, and no other project is connected. Worker agents are not connected either.
- **The password** is generated, kept in `secrets/services/<name>/sqlserver.env` with host, port and user, and read by the agent as `/services/sqlserver.env`. The agent is meant to know it: it is `sa`, the administrator, so it creates, drops and resets databases itself.
- **The data** is the folder `projects/<name>/services/sqlserver/data`, not a Docker volume under `/var/lib/docker`: whatever backs up the lab's folder backs it up, and the server runs as your user so that the files are yours. A copy taken while the server is writing may not open cleanly; for a copy to rely on, have the agent write a backup with SQL into that same folder (`BACKUP DATABASE ... TO DISK = '/var/opt/mssql/backup/...'`).
- `./lab service <name>` lists a project's services with their state and data folder, and `./lab status` and the dashboard show a line for each: running, stopped, killed for using more than its memory, started again by Docker after it ended by itself.
- `./lab service <name> restart sqlserver` restarts it. `./lab service <name> rm sqlserver` removes the container and keeps data and password, so that `add` comes back to them; `rm sqlserver --purge` deletes both.
- `./lab stop`, `start`, `chat-stop` and an upgrade leave a service alone, it comes back after a reboot, and `./lab rm` removes it with the project. A chat agent that was running when the service was added is connected at once; one created before the lab knew services gets the password with its next container.

The mechanism is a preset in `lab` (`service_preset`): an image, a port, where its data lies and what it is told. Another database is another preset.

### Cores and memory

The lab is made for one or two projects at work at a time, so a container is not kept to a small slice of the machine:

- **Cores:** no limit. When containers want more cores than there are, the kernel shares them out, equally among agents and with twice an agent's weight for a service.
- **Memory:** each agent container may use the machine's memory less a reserve (`LAB_MEMORY_RESERVE`, 5 GB: about 2 for the machine itself, the dashboard and the control room, 3 for a service). The machine's memory is read when a container is created, so the limit follows a VM whose memory changes; `./lab limits --apply` brings containers that already exist along. A process that takes its container past that limit is killed by the kernel, and what it was doing is lost, unless the container has swap (below).
- **Swap:** a machine has swap only when someone made it, and that takes root. `./lab swap` shows what the machine has; without any it prints the command to run once in a terminal, `sudo ./swapfile.sh 10g` (it proposes half the machine's memory): the script writes `/swapfile`, turns it on and adds it to `/etc/fstab`, and changes nothing else. From then on each agent container may use the machine's swap on top of its memory (`LAB_SWAP=auto`), so a job that needs more than its memory for a while gets slow instead of being killed; a process is killed only when memory and swap are both used up. Containers that already exist get it with `./lab limits --apply`. The price: a process that runs away fills the swap before it is ended, and the machine is slow meanwhile; `LAB_SWAP=none`, or `--swap none` for one project, goes back. A service (a database) never swaps. To undo the file: `swapoff /swapfile`, delete it and its line in `/etc/fstab`.
- **Two heavy projects at once:** limits are ceilings, nothing is set aside, and together they exceed the machine. If the containers do fill it, the kernel chooses a process to end, and agent containers are marked as the first to go, before a service, Docker and the lab's own processes. So the machine stays up and an agent loses a build or a job. `./lab limits` says when the running containers' limits add up to more than the machine has. When a process was killed for memory, in a chat agent's container, a worker's or a service, `./lab status` says so on a line of its own that starts with `WARNING memory:` (how many since the container started and, for a chat agent, how long ago the last one), and the dashboard lists it under what needs attention.
- `./lab limits` shows what the machine has, what is free right now and what every container may use; `./lab limits <name>` the same for one project.
- `./lab limits <name> --cpus 8 --memory 12g --swap 4g` gives one project its own values (`--cpus all` for no limit, `--swap none` or `auto`, `--default` to go back). They apply to its running containers at once, without a restart, and to every container it gets later. This is also how to keep a second project small while another one works.
- **Chats at once:** a project's chat agent may have four chats open at the same time from the Claude app. `./lab limits <name> --chats 10` gives one project another number, 1 to 32 (the four of the others is untouched, and so are its cores and memory). The number is taken when the project's connection to the Claude app starts. Add `--now` to start only that connection again: the open chats close, and with them what they run in the foreground or as background tasks of Claude Code; the container stays, and so does every job in it that was started detached (`setsid`, `nohup ... &`, the start script). The chats share the container's cores and memory and one working tree, and each uses your Claude plan.
- For the whole lab, set `LAB_CPUS` (a number, empty for no limit), `LAB_MEMORY` (`auto`, or a size such as `8g`), `LAB_MEMORY_RESERVE` and `LAB_SWAP` (`auto`, a size, or `none`) in `lab.conf.local`.

### Publishing a project to GitHub

For a project without a deploy key, the lab pushes for the agent:


`./lab publish <name>` creates a repository named after the project under `LAB_GITHUB_OWNER` (set it in `lab.conf`) and pushes the project's `main` branch to it. The repository is private unless you add `--public`. Running it again pushes the new commits; it never changes the visibility of a repository that already exists. If the project has no license file, the one named by `LAB_PUBLISH_LICENSE` is added first (by default the lab's own, GPL v3).

For a project started with `--from`, the lab keeps the address it was copied from (`./lab source <name>` shows it, without a user name or token it may have carried; for a project copied before the lab kept addresses, record it with `./lab source <name> <address>`, or it is published like one of the lab's own). Publishing still goes to `LAB_GITHUB_OWNER/<project name>`. If that is the repository the copy came from, the new commits are pushed to it, provided the token may write there. If it is not, and no such repository exists yet, `./lab publish` stops and says so instead of creating one: `./lab publish <name> --create` makes the new private repository when that is what you want. The push never overwrites: it fails when the repository on GitHub has commits the project lacks, and nothing in the lab fetches them (the project's agent can, from a public repository). Only `main` is pushed, no other branch and no tag. A copied project never gets the lab's license: it keeps its own terms, or none.

Commits are published as the agents made them. The author is the agent, named with its project: `<project>/agent-N <agent-N@lab.local>` for workers, `<project>/agent-0` for a chat agent, `human <human@lab.local>` for what the lab commits for you (steering, the license). These addresses belong to no GitHub account. A hook that the lab puts into every clone ends each commit message with `Assisted-by: <model>`, so the history says which model did which work; it takes the name from the attribution line Claude Code adds by itself, and removes that line and the session link. If you set `LAB_GIT_COAUTHOR="Your Name <address>"` in `lab.conf.local`, with an address of your GitHub account, every commit also ends with `Co-authored-by:` naming you, and GitHub counts it as your contribution (on the default branch; in a private repository only if your profile includes private contributions). The setting reaches containers when they are created, and commits made before it stay as they are: `./lab publish` says how many commits lack the line. The hook runs on `git commit` and on merges, not on `git revert`, `git cherry-pick` or a rebase (agents are told to amend after those), and a project whose clone has a `commit-msg` hook of its own, or its own `core.hooksPath`, keeps it and gets neither line. If the setting is malformed, `./lab` says so at every command and goes on without it.

It needs a GitHub token in `secrets/github.env`, as a single line `GITHUB_TOKEN=...`, with `chmod 600`. Use a fine-grained token limited to that organization, with Administration and Contents set to read and write: a dedicated organization keeps the token away from your personal repositories. The token is used by `./lab` on the server only. Agent containers never see it.

### Visibility and deleting, without a login at GitHub

Two commands do on GitHub what otherwise needs a login there, with the token in `secrets/github.env`:

- `./lab github visibility OWNER/REPO public|private` makes a repository public or private (`PATCH /repos/OWNER/REPO`), and says what it was. The token needs "Administration: read and write" on the repository (a classic token: the scope `repo`).
- `./lab github delete OWNER/REPO` deletes a repository on GitHub (`DELETE /repos/OWNER/REPO`). The token needs the classic scope `delete_repo`, or as a fine-grained token "Administration: read and write" on the repository, and its owner must be an admin there.

Both work only on repositories under `LAB_GITHUB_OWNER`, and the control room cannot run either without your approval on the phone (`.claude/settings.json`, "ask"). They change GitHub and nothing in the lab: a project whose agent pushed to a deleted repository keeps its folder and its key, and the command names it. The repository the lab itself is upgraded from is not deleted here. When GitHub refuses, nothing was changed, and the message says what the token lacks and where to do it by hand. Typed in a terminal they ask no question: the command is the confirmation.

### Letting the lab upgrade itself

The lab can be developed like any of its projects. `./lab chat <name> --from <git URL of this repository>` creates a project that is an unchanged copy of the lab and starts a chat agent in it. The name is the one in `LAB_UPGRADE_PROJECT`: `agent-lab` as shipped in `lab.conf`, or another that you set in `lab.conf.local` (for example `agent-lab-dev`, so that the project is not mixed up with the installed folder or the GitHub repository). That agent works in its container, where nothing asks for permission, and pushes to the project's `main` branch. Nothing it does reaches the running lab by itself.

- `./lab upgrade` shows what the project has that the running lab does not: the commits, the files, and a note when the control room's instructions or permissions change. It runs none of the new code.
- `./lab upgrade --apply <commit>` takes exactly the commit that was shown, runs every script in its `tests/` on a separate copy, and builds the worker image from it. If anything fails, the running lab is left as it was. Otherwise the lab's files move to that commit, the dashboard service restarts, and the commit is pushed to the remote named by `LAB_UPGRADE_PUSH` if you set one (with the token from `secrets/github.env`).
- Once that project has a deploy key (`./lab key <name>`), its agent pushes to GitHub itself, and the upgrade changes sides: `./lab upgrade` shows and installs what is on `main` of that GitHub repository, reads nothing from the project, and pushes nothing. A commit the agent has not pushed to GitHub does not exist for the upgrade. Reading a private repository uses the token in `secrets/github.env`.
- `./lab upgrade --rollback` returns to the version and worker image from before the last upgrade. It does not rewrite what was pushed.

The control room asks you before the last two (`.claude/settings.json`). That approval matters: the tests and the new version run as your lab user, outside any container, so read what `./lab upgrade` shows before you agree. Agents that are already running keep the previous worker image until their project is stopped and started again (a chat agent: `./lab chat-stop <name>`, then `./lab chat <name>`). Control-room sessions that are already open keep the instructions they started with: open a new one, or run `./lab control --restart`, which closes them all and starts the control room afresh.

Keep the settings of your machine in `lab.conf.local`, which git ignores: an upgrade refuses to run over tracked files that were edited by hand. The project must contain the installed version (the upgrade only moves forward), so a change made elsewhere has to be pulled into the project first.

### Keeping Claude Code current

The worker image holds the Claude Code that was the newest when it was built, and the containers never update themselves, so that an agent does not change under a running session. A new version therefore arrives only when you ask:

- `./lab update-claude` asks the image which version it has and npm which is the newest, and builds the image again only when there is a newer one. The build names that version, so Docker's cache cannot answer with an older install; the base image and the Debian packages stay as they were. The result becomes the worker image only if it built and `claude --version` in it says that version. Otherwise the command fails, says why, and the image is untouched. The image it replaced stays as `lab-worker:claude-previous`.
- `./lab update-claude --all` then recreates the chat agents that run another version than the image and are idle (as `./lab chat-stop` and `./lab chat` do, with each project's own model): no `./lab ask` at work, and no session that wrote anything in the last `LAB_UPDATE_IDLE` minutes (30). An agent whose container runs something besides the lab's loop and Claude Code (a trader, a download, a server you asked it to keep up) is never recreated by `--all`. It ends with one line per project, and the ones it left alone say why.
- `./lab update-claude <name>` does the same for one project. Naming the project is how you say that its own jobs may end with the container; an ask at work or a recent session still keeps it.
- `--check` changes nothing and says what would be built and recreated. `./lab doctor` shows the image's version and every running agent on another one. Worker teams are named and never touched: `./lab stop <name>` and `./lab start <name>` recreate them.
- `./lab update-claude --rollback` puts the earlier image back. The version it left is noted in `projects/.claude-skip` and not built again; the version after it is. Agents that were already recreated follow with `./lab update-claude <name>` or `--all`. `./lab upgrade` builds the image from the new lab and drops the kept one.

`./lab build` and `./lab upgrade` keep the version the image has. The command asks no question, takes no terminal, refuses to run beside itself and exits non-zero when something failed, so a timer can run it; the lab installs none. For example, with a systemd user timer, `ExecStart=/path/to/lab update-claude --all` and `OnCalendar=Mon 05:00`; or the same line in your crontab.

## Costs and safety

- Every agent is a full Claude Code session running nonstop. Start with 2–3 agents, watch the cost line in `lab status`, then scale. The cost figures are Claude Code's own estimates. For sessions run on the plan they show the equivalent API cost, not a bill, and are labelled as plan usage.
- Agents run with permission prompts off, so the container is the safety boundary. Each one sees only its project's repo, its log folder and the pause flag, plus the internet. Never mount your home directory into the containers, and don't put secrets in specs.
- `test.sh` decides what "done" means. Agents optimize for passing it, so a weak test suite gives you a weak result. Look at the result yourself before you rely on it.
- While a worker team shares a project's repositories, they refuse force-pushes and branch deletions, so git history can always get you back to a good state. A chat agent alone in its project owns its git: it branches, merges, rewrites and pushes as it decides, and the lab refuses nothing.
- A project you give rootless Podman (`./lab podman <name> on`) has a chat container that is confined less than the others: Docker's seccomp and AppArmor profiles are off for it and `/proc` is unmasked, because making user namespaces and mounting in them is what those refuse; it also gets `/dev/fuse` and `/dev/net/tun`. The agent stays an ordinary user without capabilities, and the mounts are the same, but a kernel bug that the profiles would have kept out of reach is in reach there. Turn it on for a project that needs it, not for all.

## Troubleshooting

- `./lab doctor` checks the usual problems.
- **Remote Control won't start:** an API key in the environment takes priority over your login. `./lab control` unsets it, but check `~/.claude/settings.json` too. Also update Claude Code.
- **An agent is in backoff:** sessions are failing fast, usually because of usage limits or a bad token. `./lab logs <name> <agent>` shows the error, `./lab auth status` which credential the workers use.
- **Agents wait with "every open task is claimed by another agent":** normal near the end of a project, when fewer tasks are left than there are agents. `./lab scale <name> <N>` saves the idle containers.
- **No output for a long time:** usually a hung command. `docker restart lab-<name>-<N>` restarts that agent.
- **A task stays locked after a crash:** agents clear locks older than 6 hours. `./lab stop` clears all of them.
- **A project has to run containers itself:** `./lab podman <name> on` sets its chat container up for rootless Podman (see "Costs and safety" for what that loosens); the packages come from `./lab tools <name> add podman uidmap slirp4netns passt fuse-overlayfs`.
- **A project needs other tools:** `./lab tools <name> add ffmpeg graphviz` gives that project's agents Debian packages on top of the worker image and recreates its worker containers; `./lab tools <name>` lists them, `remove` takes them away. For what no package provides, or for every project at once (Rust, Go, Playwright...), add it to `worker/Dockerfile` in the lab's own project and upgrade.

## License

Copyright (C) 2026 Andres Briones

Agent Lab is free software: you can redistribute it and/or modify it under the terms of the GNU General Public License as published by the Free Software Foundation, either version 3 of the License, or (at your option) any later version. It comes with no warranty. See [LICENSE](LICENSE).
