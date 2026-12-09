---
name: lab-auth
description: Who pays for the workers: the user's Claude plan or an API key (./lab auth status, plan, api, --restart), and what to do when a credential is missing. Read before running ./lab auth and when the user asks about cost, billing or credentials.
---
# Who pays for the workers

Workers run either on the user's Claude plan (usage limits, no bill per token) or on an API key (billed per token). Both credentials can be stored; `./lab auth` only chooses.
- `./lab auth status` shows the mode in use, which credentials are stored, and which projects still run on the other one. It never shows a credential.
- `./lab auth plan` or `./lab auth api` switches, for agents started from then on. It changes who pays, so the user gets an approval prompt: run it only when they asked for it, alone.
- Running agents keep their credential until restarted. `./lab auth <mode> --restart` restarts them and cuts their sessions short: ask first, unless the user already said so.
- If a credential is missing, the user stores it themselves, in a terminal on the server: `./lab auth set plan` or `./lab auth set api`. Never run `./lab auth set` and never ask for a token or key in the chat. If the user pastes one anyway, don't use it: tell them to revoke it and to store a new one in the terminal.
