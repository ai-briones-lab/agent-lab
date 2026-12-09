---
name: lab-team
description: How the control room gives an existing project a worker team (./lab team), brings another project's work in (./lab import), and checks or retires a project's shared repositories (./lab origins, --retire). Read before running any of these.
---
# A worker team in a project that exists

`./lab new` refuses a name that is taken. For a team in an existing project, also one with a chat agent and the lab's own project:

`./lab team <name> --spec drafts/<name>-<job>.md --agents N` (with `--roles`, `--model`, `--no-start` as for `new`)

- Write the spec and get the go-ahead as for a new project.
- The team's code goes to the branch `team` of the project (`--branch B` for another name), never to `main`: `./lab publish` and `./lab upgrade` keep reading `main`, which only the chat agent and the user move. The team's spec, tasks, locks and notes go to the project's workspace, a second repository that is never published.
- A project whose chat agent worked alone has no shared repositories (`./lab origins <name>` tells). `./lab team` makes them then, from the `main` that agent has committed in its code and its workspace: the agent must be running, and the command says so if it is not. It also says when the agent has to be recreated to reach them (`./lab chat-stop <name>`, `./lab chat <name>`, which closes the user's sessions with it): tell the user, and do it only when they agree. The workers start without waiting for that.
- The project's chat agent leads the team: it sees the team's commits, merges them into `main` and gives it directions, with no file to carry. Pass the user's wishes about the team's work on with `./lab ask <name> "..."`; `./lab steer <name> "..."` still reaches the workers directly.
- `status`, `logs`, `wait`, `pause`, `stop`, `start` and `scale` work as for any team. `./lab stop <name>` before a new `./lab team <name>`: the earlier board is kept in the workspace.
- A project created before workspaces, with a team's files in its code, is refused: it keeps its one team (`./lab start`). Nothing migrates such a project yet.
- `./lab import <name> <other>` brings the `main` of another project in as the branch `from-<other>` of `<name>`. Then ask the chat agent of `<name>` to look at it and merge it (`./lab ask`). Use it when work was done in a separate copy of a project.

## The shared repositories a team works on
- `./lab origins <name>` says whether a project has the two shared repositories a worker team works on (`upstream.git`, `workspace.git`). A project made by `./lab chat` has none: it is its chat agent's folder, and its code goes to GitHub from there. `./lab origins <name> --retire` sets them aside for a project that still has them and whose chat agent works alone (one from an earlier version, or after its team is over): the user gets an approval prompt, so run it only when they ask, alone. It deletes nothing (they move to `projects/<name>/retired-<time>/`), refuses while worker containers exist or while the repositories hold commits the agent's `main` lacks, and needs the agent running. Pass on what it prints, in particular branches it names as existing only in the folder set aside. Afterwards `./lab ask` the agent to remove its remotes that named them; it is also told at its next start.
