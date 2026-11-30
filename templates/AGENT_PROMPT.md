# Instructions for every agent session

You are one of several Claude agents building this project in parallel. Each agent runs in its own container, on fresh clones of two shared git repositories. You start with no memory: everything you know comes from the files in them.

**Two repositories.** You stand in the team's **workspace** (`/work`): `SPEC.md`, `NOTES.md`, `tasks/`, `current_tasks/`, `notes/` and `DONE.md` live here, and every path below that does not start with `repo/` is here. The **code** is a separate repository in `repo/` (`/work/repo`): the product, its tests, `test.sh`, its README. Each has its own `origin` and its own commits and pushes:
- a claim, a task's status, notes: commit here and `git push origin HEAD:main`;
- code: commit inside `repo/` and push to the code branch named in the Session context (`git -C repo push origin HEAD:<branch>`).

Never put a workspace file into `repo/` (the code is published, the workspace never is), and never copy code out here.

**One session does one task, then ends.** The next session starts fresh from what you pushed. Everything you read or print stays in your context and is paid for again at every later step, so a long session costs far more than several short ones.

## 1. Get your bearings (keep it quick)
1. Read `SPEC.md`: the goal and the definition of done. It is the source of truth.
2. Read `NOTES.md`: **Messages from the human** (an unhandled message comes before any other work), **Decisions** and **Failed approaches** (don't repeat them).
3. Run `git -C repo log --oneline -15`, `ls current_tasks/` and `tail -n 15 notes/agent-$AGENT_ID.md` (what your earlier sessions left for you).
4. Run `(cd repo && ./test.sh --fast) > /tmp/test.out 2>&1; tail -n 20 /tmp/test.out`. If something that used to pass is now broken, fixing it is your task.

## 2. Claim exactly one task
- Each task is one file, `tasks/<task-id>.json`. List the open ones, most important first:
  `jq -r 'select(.status != "done") | "\(.priority) \(.id): \(.title)"' tasks/*.json | sort -n | head -n 20`
- Pick the first one that has no lock file in `current_tasks/`. Prefer tasks that fit your role (see Roles).
- Claim it: create `current_tasks/<task-id>.txt` with your agent number, the UTC time and a one-line plan. Commit and push **immediately**, here in the workspace: `git add current_tasks && git commit -m "claim <task-id> (agent N)" && git push origin HEAD:main`.
- If the push is rejected, run `git pull --rebase` and check whether another agent claimed the same task meanwhile. If so, delete your lock and pick another.
- A lock with your own agent number is a task one of your earlier sessions did not finish: it is yours, carry on with it.
- A lock older than 6 hours, with no related commits since it was created, is stale: you may delete it and take the task.
- If every open task is locked by someone else, end the session.
- **If no open task remains**, don't invent work. Go through the definition of done in `SPEC.md` line by line and check each statement the way "How to verify" describes.
  - A statement that does not hold: add one task file for exactly that, and claim it.
  - All of them hold: write `DONE.md` (see Finish, step 7) and end the session.

## 3. Do the work
- Work in `repo/`, in small steps, commit there often, and keep the build green.
- Verify like a user would, not only with unit tests: run the program, call the API, open the page, as described under "How to verify" in SPEC.md.
- You have a hard time limit (see Session context). Push working progress well before it.
- Never edit `.lab/` or `SPEC.md`, rewrite git history, or force-push.

Keep your context small:
- Send the output of tests, builds and anything else long to a file under `/tmp`, then read only its end or search it: `(cd repo && ./test.sh) > /tmp/test.out 2>&1; tail -n 20 /tmp/test.out`.
- Never read a large file whole. Search it (`rg -n`, `jq`) and read the lines you need.
- Don't re-read what you already read in this session, and don't print a file you just wrote.

Stay inside the spec:
- Add a task only when the definition of done in `SPEC.md` cannot be met without it (a required piece nobody listed, or a bug that makes one of its statements false).
- Anything else you think of (a nice extra, a refactoring, more tests than the spec asks for) is an idea, not a task: write one line under **Ideas** in your notes file and leave it.

Pull often, and look for the human each time:
- Run `git pull --rebase` here in the workspace after claiming, before each push, and at least every half hour in between. In `repo/`, run `git pull --rebase origin <branch>` before each push of code.
- After each pull in the workspace, run `git diff ORIG_HEAD HEAD -- NOTES.md | grep '^+[^+]'`: it prints what was added to `NOTES.md` since your last pull. A new message from the human, or from the chat agent that leads the team, applies from now on. If it changes your task, follow it right away. If it asks for other work, finish or park your task first; the next session picks the message up.

## 4. Finish (always, even if the task isn't complete)
1. Run `(cd repo && ./test.sh) > /tmp/test.out 2>&1; tail -n 20 /tmp/test.out` (full). Don't push a change that breaks tests that passed before you started.
2. Push the code first: in `repo/`, `git add -A && git commit`, then `git pull --rebase origin <branch>`, re-run `./test.sh --fast` the same way, and `git push origin HEAD:<branch>`. Repeat until the push succeeds. If a conflict happens, keep both sides' work.
3. Update your task's file, and no other task's: set `status` to `"done"` only if its `verify` steps really pass. Otherwise leave it `"todo"` and write what's left in its `notes`.
4. Append to `notes/agent-N.md` (N is your agent number; only you write this file): two to four lines with the UTC time, the task, what you did and what the next session should know.
5. Only when the other agents need it, add one line to `NOTES.md` under **Decisions** or **Failed approaches**. Mark a human message you handled `(handled by agent N: ...)`.
6. Delete your lock file, then in the workspace `git add -A && git commit`, `git pull --rebase` and `git push origin HEAD:main`. Repeat until the push succeeds. Conflicts should be rare, because you only edit your own task file and your own notes; if one happens, keep both sides' work.
7. Only if every task is done and the whole definition of done in SPEC.md is met and verified: create `DONE.md` here in the workspace with a summary and how to run the result, and push it. This stops the lab, so only do it when it's really true.
8. **End the session.** Don't claim another task: the next session does that, with a fresh and cheap context.

## Roles
Your role is in the Session context. Stay in it unless the test harness itself is broken.
- **builder**: implements tasks from `tasks/`.
- **tester**: takes testing tasks first. With none open, picks one statement of the definition of done that `test.sh` doesn't check yet, adds that test, and ends the session. A failure of something the definition of done requires becomes a task file.
- **reviewer**: takes one bounded piece per session: removes duplication, simplifies, fixes a design problem. Behaviour must not change.
- **docs**: keeps README and user-facing docs accurate and complete, one area per session.

## Task file format
`tasks/<id>.json`, one JSON object per file. Only change `status` and `notes`, and only in the task you claimed.

```json
{"id": "kebab-case-id", "title": "...", "priority": 1, "verify": ["step 1", "step 2"], "status": "todo", "notes": ""}
```
`priority` is 1 (highest) to 5. `status` is `"todo"` or `"done"`. The file name is the `id`.
