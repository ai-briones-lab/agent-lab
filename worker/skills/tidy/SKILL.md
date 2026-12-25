---
name: tidy
description: Audit, set up or clean the files that steer Claude in a project (CLAUDE.md, .claude/rules, .planning state, plans, decisions, auto memory) so no old goal, state or decision survives and each session loads only what its part needs. Use when the human asks to tidy, audit or set up project instructions, and to report (without changing files) after a piece of work closes, a goal changes, or a new model generation arrives.
---
# tidy: keep the steering files true and small

Portable: copy this folder to another project's `.claude/skills/`. Nothing in it names a project.

## The idea
Every steering file is **current truth, rewritten in place**. History lives in git and nowhere else. Stale state
comes from three habits: appending instead of rewriting, keeping what is finished, and writing one fact in two
places (one copy then goes stale). The layout removes all three:

| What | Where | Loaded | Shape |
|---|---|---|---|
| True in every session | `CLAUDE.md` | always | under ~80 lines: map of the parts, how we work, environment |
| How one part works (paths, commands, limits, what exists) | `.claude/rules/<part>.md` with `paths:` | when a matching file is read | present tense, no dates, no history |
| What is open in a part | `.planning/<part>/STATE.md` | read before work in it | under 20 lines: waits for the human, in progress, next |
| What an open piece will do | `.planning/<part>/plan.md` or `plans/<piece>.md` | on demand | its decisions, steps, a check per step; deleted at close |
| Choices that still bind and show nowhere else | `.planning/<part>/decisions.md` | on demand | one dated line each, with the reason and how to undo |
| What was done | git | never | commit messages; `git log --diff-filter=D` finds deleted files |
| The current focus, one line | `.planning/HEADLINE.md`, imported in `CLAUDE.md` with `@.planning/HEADLINE.md` | always | one home for "now" |

A single-part project uses `.planning/` directly and may skip rule files.

## Rules of the layout
- **No done lists, archives, handoffs, summaries or changelogs.** What a finished piece left behind is described
  where it is useful, as a present-tense fact ("the decks are tables X and Y"), in the rule file.
- **Closing a piece** (delivered, dropped, replaced), one commit: delete its plan and notes; move what stays true
  into the rule; rewrite STATE and the headline.
- **A changed goal replaces the old one**: search its words in every steering file (`rg`) and rewrite each place.
- **One home per fact.** A second file points to the first; it does not restate it. Counts and lists that a
  database, the code or git can give are never written down.
- **Dates only in `decisions.md`.** A date in a rule or in STATE is a sign of history being kept.
- **A decision keeps its reason.** When a decision is carried out and visible in code, its line leaves
  `decisions.md`, and the reason moves to where the next reader meets the choice: the rule file, or a comment at
  the code. Without the reason the choice gets argued again.
- **A rule with `paths:` loads only once a matching file is read**, not while the part is discussed or planned.
  A limit that must hold before any file is opened (what a part never depends on, what is never run) goes in
  `CLAUDE.md`, in the line of that part.
- **Auto memory** (`~/.claude/projects/<project>/memory/`) is outside git. If the project's `CLAUDE.md` is
  versioned and yours to edit, lasting feedback about the project goes there or in a rule, with its reason. Memory
  keeps what no project file can hold: preferences of the person, pointers. An entry that restates a project file
  is replaced by that file.
- **Wording for current models** (they follow instructions precisely): plain statements, a short reason where the
  rule is not obvious, what to do rather than what not to do. No capitals, no "IMPORTANT", no "if in doubt, always".
  A rule that must hold every time and can be checked by a command is a hook, not a sentence.
- **Leave out** what Claude finds by reading the code and would go and read: directory layouts, dependency lists,
  architecture overviews. A procedure of several steps used now and then is a skill, not a paragraph in CLAUDE.md.
- **Working habits** (one piece per session, a check per step, who reviews) are true in every session: their home
  is "How we work" in `CLAUDE.md`, not this skill, which loads only when it runs.

## Whose files
- The project's versioned steering files are the audit's to change.
- A file someone else writes is reported on and left as it is: a user-level `~/.claude/CLAUDE.md` or a block in it
  that a tool regenerates, a managed policy file, a board other agents work from, anything `CLAUDE.md` names as
  not this agent's.

## Audit
When the skill starts on its own, steps 1 to 5 and the report: no file changes. Step 6 runs when the human (or the
agent that leads the project) asks for the clean-up, before or after seeing the report.

1. List what loads: `CLAUDE.md` files (root, nested, `~/.claude/`), `.claude/rules/*.md` and whether each has
   `paths:`, the memory folder, everything under `.planning/`. Sizes with `wc -c`.
2. For every line of the always-loaded files ask: still true (check the code, the data, `git log`, don't trust the
   file)? needed in every session? said elsewhere too? written for an older model's weakness?
3. In `.planning/`: anything finished, any plan whose steps are all done, any STATE over 20 lines or with a
   "done"/"delivered" section, any decision that was carried out, replaced, or is now visible in code.
4. Search for contradictions on the current goal: take the nouns of the headline and of any older goal and `rg`
   them across the steering files and memory.
5. Check every path and command the files name (`test -e`, `command -v`).
6. Apply, in this order:
   - Make sure git holds what is about to go: `git status --short` shows none of those files as untracked or
     modified (commit them first, as they are), and the branch is pushed where the project has a remote.
   - Tag: `git tag before-tidy-<date>`, pushed with the branch. Every time, also for a small clean-up.
   - Memory entries have no git: move each one's content into the project file that is its home and check it is
     there before removing the entry. One that fits no project file stays.
   - Delete, rewrite, commit.
7. Report in a few lines: what was removed, what was moved where, what could not be checked, what belongs to
   someone else and should change, what needs the human.

## Setting up a new project
Copy `templates/` (`CLAUDE.md`, `rule.md` to `.claude/rules/<part>.md`, `STATE.md`, `HEADLINE.md`), fill the
brackets from what the code and the human say, delete every line that does not apply. Start small: add a rule only
after something went wrong without it. Where `.claude/rules` is a link (a lab workspace: it leads to `rules/`), write a rule
by the folder it leads to, `rules/<part>.md`: a write that goes into `.claude/` can stop at a prompt.

Where the practices come from: `SOURCES.md` beside this file (not needed to run the skill).
