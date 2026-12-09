# Agent Lab worker image: one container per agent.
# Add the toolchains your projects need (Rust, Go, browsers for end-to-end tests...)
# to the apt-get line or below it, then rebuild with ./lab build.
FROM node:22-bookworm

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git jq ripgrep python3 python3-pip python3-venv build-essential \
      curl ca-certificates procps less unzip \
 && rm -rf /var/lib/apt/lists/*

# Claude Code. The container never updates itself: rebuild the image to upgrade.
RUN npm install -g @anthropic-ai/claude-code && npm cache clean --force
ENV DISABLE_AUTOUPDATER=1 \
    DISABLE_UPDATES=1

COPY loop.sh /usr/local/bin/lab-loop
# Skills every chat agent gets in its home (loop.sh, lab_skills).
COPY skills /usr/local/share/lab/skills
RUN chmod 755 /usr/local/bin/lab-loop \
 && mkdir -p /work && chmod 1777 /work

WORKDIR /work
ENTRYPOINT ["/usr/local/bin/lab-loop"]
