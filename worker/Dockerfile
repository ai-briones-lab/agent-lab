# Agent Lab worker image: one container per agent.
# Add the toolchains your projects need (Rust, Go, browsers for end-to-end tests...)
# to the apt-get line or below it, then rebuild with ./lab build.
FROM node:22-bookworm

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git jq ripgrep python3 python3-pip python3-venv build-essential \
      curl ca-certificates procps less unzip \
 && rm -rf /var/lib/apt/lists/*

# Claude Code. The container never updates itself: ./lab update-claude builds the image
# again when there is a newer version, and names it here, so that docker's cache cannot
# answer with an older install. Other builds name the version the image already has.
ARG CLAUDE_CODE_VERSION=latest
RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" && npm cache clean --force
ENV DISABLE_AUTOUPDATER=1 \
    DISABLE_UPDATES=1

COPY loop.sh /usr/local/bin/lab-loop
# Skills every chat agent gets in its home (loop.sh, lab_skills).
COPY skills /usr/local/share/lab/skills
RUN chmod 755 /usr/local/bin/lab-loop \
 && mkdir -p /work && chmod 1777 /work

WORKDIR /work
ENTRYPOINT ["/usr/local/bin/lab-loop"]
