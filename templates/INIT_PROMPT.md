# Bootstrap session

You are the first agent on a brand-new project, and the other agents are waiting for you. Your job is to set the project up so that many agents can work on it in parallel without stepping on each other. Don't build the product beyond a minimal skeleton.

1. Read `SPEC.md` carefully. If the repo already contains code, read enough of it to understand its structure.
2. If SPEC.md leaves the tech stack open, choose boring, well-known tools that are installed or install with one command. Record the choice and the reason under **Decisions** in `NOTES.md`.
3. Create a minimal skeleton that builds and runs.
4. Create an executable `test.sh` at the repo root:
   - `./test.sh` runs everything. `./test.sh --fast` runs a quick subset, under about 2 minutes. When the suite is large, `--fast` runs a random sample seeded by `$AGENT_ID`, so different agents cover different tests.
   - Output stays short: one summary line such as `PASS 12/40`, then one line per failure starting with `ERROR` and giving the reason. Verbose output goes to a log file under `/tmp`.
   - It exits non-zero if anything fails.
   - Most tests will fail at this stage. That's expected: failing tests are the to-do list. Make them check what SPEC.md's "Definition of done" and "How to verify" describe.
5. Write `tasks.json`: 15 to 60 tasks that together meet the definition of done. Each is small enough for one session (under about 2 hours), as independent of the others as possible, and verifiable. Use the format at the end of `.lab/AGENT_PROMPT.md`. Order by priority, foundations first.
6. Write a short `README.md` (how to build, run and test) and fill in `NOTES.md`, keeping its section headings.
7. Create the empty file `.lab/bootstrapped`. This releases the other agents.
8. Commit and push: `git add -A && git commit -m "bootstrap" && git push`.
