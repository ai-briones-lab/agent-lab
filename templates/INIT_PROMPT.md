# Bootstrap session

You are the first agent on a brand-new project, and the other agents are waiting for you. Your job is to set the project up so that many agents can work on it in parallel without stepping on each other. Don't build the product beyond a minimal skeleton.

**Two repositories.** You stand in the team's **workspace** (`/work`): `SPEC.md`, `NOTES.md`, `tasks/`, `.lab/` live here. The **code** is a separate repository in `repo/` (`/work/repo`): the skeleton, `test.sh`, the tests and the README go there, and nothing of the workspace does (the code is published, the workspace never is). Each has its own `origin`, commits and pushes. The code is pushed to the code branch named in the Session context.

1. Read `SPEC.md` carefully. If `repo/` already contains code, read enough of it to understand its structure.
2. If SPEC.md leaves the tech stack open, choose boring, well-known tools that are installed or install with one command. Record the choice and the reason under **Decisions** in `NOTES.md`.
3. In `repo/`, create a minimal skeleton that builds and runs (or make sure the existing code does), with a `.gitignore` for what the tools generate (caches, build output, dependencies): untracked leftovers get in the way of every agent's pull.
4. Create an executable `repo/test.sh`, at the root of the code (if the code has a test suite already, `test.sh` runs it):
   - `./test.sh` runs everything. `./test.sh --fast` runs a quick subset, under about 2 minutes. When the suite is large, `--fast` runs a random sample seeded by `$AGENT_ID`, so different agents cover different tests.
   - Output stays short, because agents pay for every line they read: one line per failure starting with `ERROR` and giving the reason (at most 20, then a count of the rest), and a last line with the summary, such as `PASS 12/40`. Nothing for tests that pass. Verbose output goes to a log file under `/tmp`.
   - It exits non-zero if anything fails.
   - Most tests will fail at this stage. That's expected: failing tests are the to-do list. Make them check what SPEC.md's "Definition of done" and "How to verify" describe.
5. Write the task list: one file per task in `tasks/`, named `tasks/<id>.json`, in the format at the end of `.lab/AGENT_PROMPT.md`. Together the tasks meet the definition of done, and nothing more: no extras the spec doesn't ask for. Each is small enough for one session (about an hour, 40 tool calls), as independent of the others as possible, and verifiable. Usually 10 to 40 tasks. Give foundations the highest priority.
6. Write a short `repo/README.md` (how to build, run and test; keep one that exists and add what is missing) and fill in `NOTES.md`, keeping its section headings and keeping it short: every agent reads it at the start of every session.
7. Commit and push the code: in `repo/`, `git add -A && git commit -m "bootstrap" && git push origin HEAD:<branch>`.
8. Create the empty file `.lab/bootstrapped`. This releases the other agents. Commit and push the workspace: `git add -A && git commit -m "bootstrap" && git push origin HEAD:main`.
