# Notes

## Messages from the human

### 2026-11-28 22:15 UTC · from the human
IMPROVEMENT REQUEST from the control room (after a 3-agent Opus run that cost about 50 USD in 4 hours). Move these into the planned list in DEVELOPING.md, then delete this NOTES.md so it does not ship with the lab. One agent implements, with tests; a second agent reviews quickly before the human is told it is ready for ./lab upgrade.

A. Cut context rereading in worker sessions (templates/ prompts and worker/loop.sh). Findings: every session starts near 19k tokens and grows 1 to 1.5k per tool call; no compaction ever happened; sessions that chained several tasks reached 150-210k tokens and cost 5-8 USD each (over half the bill), against 1-2 USD for sessions of about 40 turns. Almost all cost was cache reads.
  1. One task per session: after the task is pushed and its lock released, the agent ends the session instead of claiming another task.
  2. Keep tool output small: run tests with a failures-only summary written to a file and read only the tail; never read large files whole (search them instead).
  3. Fewer merge conflicts: agents lost many turns resolving conflicts in tasks.json and NOTES.md, which all of them edit. Use one file per task (status inside it) and per-agent or append-only notes.
  4. No scope creep: the task list grew from 30 to 45 because agents kept adding tasks after the definition of done was met. Agents may add a task only when the spec's definition of done requires it; otherwise they note the idea and stop. When everything in the definition of done is verified, write DONE.md.
  5. Steering arrives too late: a steer message is only read at the start of the next session. Agents should look for new human messages each time they pull.

B. New command to switch worker billing between API and plan usage, for example: ./lab auth status | ./lab auth plan | ./lab auth api.
  - Both credentials stay stored under secrets/ (plan token from claude setup-token, API key); the command only selects which one workers get. It never prints a credential, and the control room never has to read secrets/.
  - ./lab auth status, ./lab status and ./lab doctor show the current mode (api or plan) and whether each credential is present. In plan mode, label costs as API-equivalent estimates, not a bill.
  - Say clearly that running agents keep their mode until their project is stopped and started (or restart them, with a flag).
  - A way for the human to store or replace a credential without it passing through the control-room chat (for example reading it from a prompt in an SSH terminal).
  - Control-room permissions: auth status can be allowed without a prompt; switching mode should ask the human, since it changes who pays. Update CLAUDE.md for the control room accordingly, and point that change out to the human.

C. Nice to have: per-session context size (start, peak) and turns in ./lab status --json and the dashboard, so long sessions are visible without parsing logs.

### 2026-11-28 22:17 UTC · from the human
ADDITION to the improvement request (same handling: move into DEVELOPING.md, then remove from NOTES.md).

D. The control room needs a way to send a message directly to a project's chat agent and have it act on it, without the human relaying it. Today ./lab steer only commits to NOTES.md, which a running chat session never sees unless the human tells it to pull. This is the planned ./lab ask <name> 'message' (item 2 of the planned list): raise its priority. Requirements: works while the human's chat session is open (or says clearly why it cannot), returns the agent's answer or at least an acknowledgement to the control room, runs on the same claude.ai login (plan usage, not the API), and can be run by the control room without a permission prompt. Also list open chat sessions in ./lab status: the control room wrongly reported this project as stopped while the human was chatting with its agent.
