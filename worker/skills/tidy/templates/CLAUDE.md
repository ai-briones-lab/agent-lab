# [Project]

[One or two sentences: what this is.] This file holds what is true in every session. Under 80 lines; a line that
stops being true is removed the same day.

## Now
@.planning/HEADLINE.md

## The parts
| Name | Path | What it is for |
|---|---|---|
| `[part]` | `[path]` | [purpose; limits that hold before any file is opened: what it never depends on] |

- Each has `.claude/rules/<name>.md` (loads when its files are touched) and `.planning/<name>/`. Read its `STATE.md`
  before work in it.

## Where a fact lives (one home each)
| What | Where | How it stays true |
|---|---|---|
| True in every session | this file | short; rewritten, not added to |
| How one part works | `.claude/rules/<name>.md` | present tense, no dates, no history |
| What is open | `.planning/<name>/STATE.md` | under 20 lines; nothing finished |
| What an open piece will do | `.planning/<name>/plan.md` | own decisions, a check per step; deleted at close |
| A choice that still binds and shows nowhere else | `.planning/<name>/decisions.md` | one dated line, how to undo |
| What was done | git | never a file |

- Closing a piece, one commit: delete its plan, move what stays true into the rule, rewrite STATE and the headline.
- A changed goal replaces the old one everywhere (`rg` its words).
- Lasting feedback from the human becomes a line here or in a rule, with its reason; auto memory keeps only what
  no project file can hold (preferences of the person, pointers).
- A decision that is carried out leaves `decisions.md`; its reason moves to the rule or to a comment at the code.
- `/tidy` checks all of this.

## How we work
- [When the human discusses: answer and check facts first; no state change unless they decide something.]
- [When building: the default pace, when to ask, which tests to run.]
- State is in files, not in the conversation: what a later session needs is written before this one ends.
- One piece per session. A long session that drifts is restarted from STATE.
- A plan for anything over a session: goal, what is out of scope, steps, and for each step the check that proves
  it (a test, a command, a page looked at). Decisions taken with the human go in the plan.
- The one who checks did not write it: a reviewer subagent reads the diff and runs the checks.
- Subagents for independent pieces and for searches whose dump is not needed; small tasks directly. Everything a
  subagent needs is in its brief or on disk.
- Small commits per step; the commit message is the done list.

## Environment
- [Tools that exist and are not obvious; services; what must not be run locally.]
