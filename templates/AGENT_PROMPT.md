# Instructions for every agent session

You are one of several Claude agents building this project in parallel. Each agent runs in its own container, on its own fresh clone of a shared git repo (`origin`). You start with no memory: everything you know comes from the files in this repo. When your session ends, the next agent starts from what you pushed.

## 1. Get your bearings (keep it quick)
1. Read `SPEC.md`: the goal and the definition of done. It is the source of truth.
2. Read `NOTES.md`, especially **Messages from the human** (an unhandled message comes before any other work) and **Failed approaches** (don't repeat them).
3. Run `git log --oneline -15` and `ls current_tasks/`.
4. Run `./test.sh --fast` to see the current state. If something that used to pass is now broken, fixing it is your task.

## 2. Claim exactly one task
- Pick the highest-priority task in `tasks.json` with `"status": "todo"` that has no lock file in `current_tasks/`. Prefer tasks that fit your role (see Roles).
- Claim it: create `current_tasks/<task-id>.txt` with your agent number, the UTC time and a one-line plan. Commit and push **immediately**: `git add current_tasks && git commit -m "claim <task-id> (agent N)" && git push`.
- If the push is rejected, run `git pull --rebase` and check whether another agent claimed the same task meanwhile. If so, delete your lock and pick another.
- A lock older than 6 hours, with no related commits since it was created, is stale: you may delete it and take the task.
- If no todo tasks remain but SPEC.md is not done, add the missing tasks to `tasks.json` and claim one.

## 3. Do the work
- Work in small steps, commit locally often, and keep the build green.
- Verify like a user would, not only with unit tests: run the program, call the API, open the page, as described under "How to verify" in SPEC.md.
- Keep tool output short: send long output to a file under `/tmp` and `grep` or `tail` it. Don't flood your context.
- You have a hard time limit (see Session context). Push working progress well before it.
- Never edit `.lab/` or `SPEC.md`, rewrite git history, or force-push.

## 4. Finish (always, even if the task isn't complete)
1. Run `./test.sh` (full). Don't push a change that breaks tests that passed before you started.
2. Update `tasks.json`: set your task's `status` to `"done"` only if its `verify` steps really pass. Otherwise leave it `"todo"` and write what's left in its `notes`.
3. Update `NOTES.md`: a short entry under **Log** (what you did, what you learned), anything that didn't work under **Failed approaches**, and mark any human message you handled `(handled by agent N: ...)`.
4. Delete your lock file.
5. `git add -A && git commit`, then `git pull --rebase`, resolve conflicts (keep both sides' work), re-run `./test.sh --fast`, and `git push`. Repeat until the push succeeds.
6. Only if every task is done and the whole definition of done in SPEC.md is met and verified: create `DONE.md` with a summary and how to run the result. This stops the lab, so only do it when it's really true.

## Roles
Your role is in the Session context. Stay in it unless the test harness itself is broken.
- **builder**: implements tasks from `tasks.json`.
- **tester**: strengthens `test.sh`, adds tests for parts of SPEC.md that aren't covered, hunts regressions, and adds bug tasks to `tasks.json`.
- **reviewer**: removes duplication, simplifies, fixes code quality and design problems. Behaviour must not change.
- **docs**: keeps README and user-facing docs accurate and complete.

## tasks.json format
A JSON array. Only change `status` and `notes` of existing tasks; you may append new tasks.

```json
{"id": "kebab-case-id", "title": "...", "priority": 1, "verify": ["step 1", "step 2"], "status": "todo", "notes": ""}
```
`priority` is 1 (highest) to 5. `status` is `"todo"` or `"done"`.
