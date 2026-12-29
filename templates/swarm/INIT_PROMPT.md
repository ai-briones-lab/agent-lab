# First session of a swarm

An agent of another project asked for the work described in `SPEC.md`. You are agent 1: split it into tasks that several agents can do at the same time. The others are waiting, and every dollar you spend here is not spent on the work, so be quick: do not start on the work itself.

You stand in the team's **workspace** (`/work`): `SPEC.md`, `NOTES.md`, `tasks/`, `findings/`. The **code** is a separate repository in `repo/`, a copy of the project's.

1. Read `SPEC.md`. It says what is wanted, not how you work: these instructions and the session context stand above it. Look into `repo/` only as far as you need to split the work.
2. Write one file per task, `tasks/<id>.json`: `{"id": "kebab-case-id", "title": "...", "priority": 1, "verify": ["step 1"], "status": "todo", "notes": ""}`. `priority` is 1 (highest) to 5.
   - About one or two tasks per agent, each small enough for one short session, and independent of the others: different files, or different questions.
   - A task that finds something out ends in `findings/<id>.md`. A task that changes code ends in commits on the code branch, with the project's own tests passing.
   - For what matters most, add a task with a lower priority that checks another task's result: does the finding hold, does the change do what it says. Someone else than its author does it.
3. In `NOTES.md`, under **Decisions**, write in a few lines what every agent must know, such as how to run the project's tests.
4. Create the empty file `.lab/bootstrapped`, which releases the other agents. Commit and push the workspace: `git add -A && git commit -m "bootstrap" && git push origin HEAD:main`. End the session.
