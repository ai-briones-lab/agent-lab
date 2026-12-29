#!/usr/bin/env bash
# One-time setup for Agent Lab. Safe to re-run.
#   ./setup.sh             check tools, create folders, build the worker image
#   ./setup.sh --systemd   also install user services so the control room and dashboard start at boot
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"
ROOT="$(pwd)"

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1 ($2)"; exit 1; }; }
need docker "https://docs.docker.com/engine/install/"
need git "install with your package manager"
need python3 "install with your package manager"
need tmux "install with your package manager"
docker info >/dev/null 2>&1 || { echo "Docker isn't reachable. Add yourself to the docker group: sudo usermod -aG docker \$USER, then log in again."; exit 1; }
if ! command -v claude >/dev/null 2>&1 && [ ! -x "$HOME/.local/bin/claude" ]; then
  echo "Claude Code isn't installed on this host yet. Install it (https://code.claude.com/docs/en/setup),"
  echo "run 'claude', sign in with /login using your claude.ai account, then re-run ./setup.sh."
  exit 1
fi

chmod +x lab labstat.py labdash.py lablogin.py labchat.py labswarm.py worker/loop.sh
mkdir -p projects drafts secrets
chmod 700 secrets
if [ ! -f secrets/worker.env ]; then
  cat > secrets/worker.env <<'EOF'
# Credentials for the worker containers. Store them with "./lab auth set plan" or
# "./lab auth set api" (typed at a prompt), and choose with "./lab auth plan" or "./lab auth api".
# Both can be stored: a worker only ever receives the chosen one.
# Subscription: the token printed by "claude setup-token".
CLAUDE_CODE_OAUTH_TOKEN=
# Pay-as-you-go: an API key from https://platform.claude.com (set a spend limit there).
ANTHROPIC_API_KEY=
EOF
fi
chmod 600 secrets/worker.env

./lab link || echo "'lab' was not installed as a command; ./lab in $ROOT works all the same."

echo "Building the worker image (a few minutes the first time)..."
./lab build

if [ "${1:-}" = "--systemd" ]; then
  unit_dir="$HOME/.config/systemd/user"
  mkdir -p "$unit_dir"
  tmux_bin="$(command -v tmux)"
  cat > "$unit_dir/agent-lab-control.service" <<EOF
[Unit]
Description=Agent Lab control room (Claude Code Remote Control in tmux)
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=$ROOT
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=$ROOT/lab control
ExecStop=$tmux_bin kill-session -t lab-control

[Install]
WantedBy=default.target
EOF
  cat > "$unit_dir/agent-lab-dashboard.service" <<EOF
[Unit]
Description=Agent Lab dashboard
After=network-online.target

[Service]
WorkingDirectory=$ROOT
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=$ROOT/lab dashboard
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable --now agent-lab-dashboard.service
  systemctl --user enable agent-lab-control.service
  echo "Installed user services. To keep them running when you're logged out: sudo loginctl enable-linger $USER"
fi

cat <<EOF

Setup done. Next:
  1. Give the workers a credential: ./lab auth set plan (your subscription) or ./lab auth set api
  2. ./lab control, then: tmux attach -t lab-control
     Answer the one-time prompts, press space for the QR code, scan it with your phone, Ctrl+B D to detach.
  3. ./lab doctor
"lab" is now a command: in a new terminal, type it in any directory (lab status, lab help).
EOF
