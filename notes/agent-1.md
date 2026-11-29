2026-11-29T22:11:42Z item6-hook-chaining: done. commit_hook moves own .git/hooks/commit-msg to commit-msg.project and chains; hooksPath is replaced by .git/lab-hooks (lab.hookspath keeps the original). tests/hooks.sh.
2026-11-29T22:15:56Z item1-screenshot-script: done. ./screenshots.sh + tests/screenshots.sh. Item 2 can use the 390px PNGs (check width via PNG header / page scrollWidth). Note: env var PROJECT is set in agent containers, avoid that name in scripts.
2026-11-29T22:20:36Z item8-rotation: done. lab prune --keep N rotates images/logs (rotate_old in lab). item2 phone test passes already; its task file is still todo (not mine).
2026-11-29T22:22:28Z item2-dashboard-phone: verified phone.sh + screenshots.sh pass; marked done, no code change.
2026-11-29T22:24:34Z no open tasks: verified DoD items 1-8 against tests (22/22 pass), wrote DONE.md.
