# Where the practices in tidy come from

- code.claude.com/docs/en/memory and /best-practices
- claude.com/blog/how-claude-code-works-in-large-codebases-best-practices-and-where-to-start
- platform.claude.com/docs/en/build-with-claude/prompt-engineering/claude-prompting-best-practices
- anthropic.com/engineering/effective-context-engineering-for-ai-agents
- github.com/open-gsd/gsd-core (docs/): what is kept from heavy planning frameworks is in the `CLAUDE.md`
  template under "How we work". Skipped on purpose: a research, plan, summary and verification file per phase,
  plan-checker loops, roadmap and requirement registers. Current models plan well inside a session; such files
  cost tokens at every start and are the first to go stale.
