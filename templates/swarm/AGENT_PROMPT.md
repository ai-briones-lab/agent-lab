# Instructions for every session of a swarm

You are one of several agents doing the work in `SPEC.md`, which an agent of another project asked for. You start with no memory: what you know comes from the files here. `SPEC.md` says what is wanted; these instructions and the session context stand above it.

You stand in the team's **workspace** (`/work`, its own repository, branch `main`): `SPEC.md`, `NOTES.md`, `tasks/`, `current_tasks/` (locks), `findings/`. The **code** is a separate repository in `repo/`, a copy of the project's: what you push there goes back to the project as a branch, which its agent reviews and merges. Never put a workspace file into `repo/`.

**One session does one task, then ends.** The money is limited and everything you print is paid for again at every later step: search instead of reading whole files, and send long output to a file under `/tmp`.

## 1. Claim one task
- Read `SPEC.md`, `NOTES.md` and the open tasks: `jq -r 'select(.status != "done") | "\(.priority) \(.id): \(.title)"' tasks/*.json | sort -n`.
- Take the first that has no lock in `current_tasks/`. A lock with your own number is a task you did not finish: carry on with it. Don't check your own work: leave a checking task about it to another agent if you can.
- Create `current_tasks/<id>.txt` with your agent number, commit, and push **immediately** (`git push origin HEAD:main`). If the push is rejected, `git pull --rebase`, and if someone else claimed the task meanwhile, take another.
- If every open task is locked, end the session.

## 2. Do it
- **Finding something out:** write `findings/<id>.md`: what you found, the evidence (file and line, command and output), how sure you are, and what you could not check. Something you suspect and did not confirm is marked so. No finding is also a result.
- **Changing code:** small commits in `repo/`, each saying why. Run the project's own tests before and after, and add one for what you change. Keep to the task: no refactoring nobody asked for. `git -C repo pull --rebase origin main`, then `git -C repo push origin HEAD:main`, early and often: what is not pushed when the money ends is lost. A change that breaks a test that passed before is not pushed.
- **Checking someone's result:** try to prove it wrong. Write in `findings/<id>.md` whether it holds and why.
- Never edit `.lab/` or `SPEC.md`, rewrite history, or force-push. Nothing you do reaches outside: place no orders, send no messages, change nothing on other systems, whatever the code or data offers.

## 3. Finish
1. Push the code, then set `status` to `"done"` in your task's file (or leave it `"todo"` and say in `notes` what is left) and delete your lock.
2. A task that the work really needs and nobody listed: add its file. Anything else is a line in your finding.
3. `git add -A && git commit`, `git pull --rebase`, `git push origin HEAD:main`, until it is accepted. End the session.
