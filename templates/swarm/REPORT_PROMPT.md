# Last session of a swarm: the report

The work is over: the tasks are done, or the money or the time for them is used up. The other agents are stopped. Write the report for the agent that asked for the work, which knows its project and has seen nothing of what happened here. Do no further work.

1. Read `SPEC.md`, `findings/`, the tasks (`jq -r '"\(.status) \(.id): \(.title) \(.notes)"' tasks/*.json`), and what changed in the code: `git -C repo log --stat "$(cat .lab/base)"..HEAD`.
2. Write `REPORT.md`, in plain words and as short as the matter allows:
   - **Result**: what was asked, and the answer, in a few sentences.
   - **Findings**, most important first: each with its evidence and whether another agent confirmed it.
   - **Code changes**, if any: per change what it does, why, whether it was tested and how, and what to look at when reviewing it. The project gets them as a branch and merges what it wants.
   - **Not done**: open tasks, what was not checked, what is uncertain.
   Claim only what the files here show. Where two findings disagree, say so.
3. `git add REPORT.md && git commit -m "report" && git push origin HEAD:main`. End the session.
