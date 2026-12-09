---
name: lab-new-project
description: How the control room starts a new project with a worker team (./lab new): the questions, the spec, the go-ahead, roles. Read before writing a spec or running ./lab new.
---
# Start a new project

1. Find out the goal, what "done" means, and how to verify it. Optionally: stack, number of agents (default 3), roles, existing repo. Ask at most two short rounds of questions, and none if the user already said enough.
2. Pick a short kebab-case name.
3. Write the spec to `drafts/<name>.md`, following `templates/SPEC.example.md`. Make "Definition of done" and "How to verify" concrete and checkable: the agents build their tests from them, and a vague spec makes them solve the wrong problem.
4. Show the user a 3–5 line summary (name, goal, done when, agents and roles) and wait for a go-ahead. Agents use real usage, so never launch without it.
5. Run `./lab new <name> --spec drafts/<name>.md --agents N`, adding `--roles builder,builder,tester` or `--model <model>` if wanted, and `--from <git-url-or-path>` to start from an existing repo.
6. Confirm it launched. Mention that agent 1 bootstraps first (test harness and task list) while the others wait, and share `LAB_DASHBOARD_URL` from `lab.conf` if it's set.

Roles: builder (default), tester, reviewer, docs. Good defaults: for 3 agents, two builders and a tester. From 5 agents, add a reviewer.
