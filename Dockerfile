# syntax=docker/dockerfile:1
#
# Self-contained Pi Web image: builds the production Next.js app against the
# versions pinned in package-lock.json (bump the lockfile + rebuild to pick
# up updates), and bundles the CLI tools the pi agent commonly shells out to
# so a fresh container works offline for local file/git/search tool calls —
# including the pi coding agent itself, Homebrew, npm, and uv/uvx/python/pip/
# pipx, each installed via its own official install script/package so it
# stays current with upstream rather than being pinned by this Dockerfile.
#
# Optional build-time skill bundling:
#   docker build --build-arg PI_WEB_BUNDLED_SKILLS="skill-a,skill-b" -t pi-web .
# installs those skill packages (via the public `skills` CLI) into the
# image's default agent directory; entrypoint.sh seeds them into the
# persistent /home/pi volume on first container start.

ARG NODE_VERSION=22.19.0

# ---------------------------------------------------------------------------
# deps: full dependency graph (incl. devDependencies) needed to build
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund

# ---------------------------------------------------------------------------
# builder: production Next.js build
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS builder
WORKDIR /app
COPY --from=deps /app/node_modules ./node_modules
COPY . .
RUN npm run build \
  && rm -rf .next/cache .next/dev \
  && find .next -name '*.js.map' -delete

# ---------------------------------------------------------------------------
# prod-deps: production-only dependency graph (mirrors what a global
# `npm install -g @agegr/pi-web` pulls in, since only "dependencies" ship)
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS prod-deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --no-audit --no-fund

# ---------------------------------------------------------------------------
# skills-seed: optionally pre-install a curated set of skill packages into
# the image's default agent directory. No-op (and always succeeds) when
# PI_WEB_BUNDLED_SKILLS is left empty, so the default build never depends on
# specific package names or extra network calls. A bad/unpublished package
# name fails the build loudly (`|| exit 1` on both the install and the loop's
# pipeline) rather than silently producing an image missing that skill —
# RUN's default /bin/sh doesn't have `set -e`, so without this a failure
# partway through the list would otherwise be swallowed entirely.
#
# HOME (not PI_CODING_AGENT_DIR) is pointed at the seed root here so the
# `skills` CLI's own default path resolution (~/.pi/agent/skills, which it
# uses unconditionally — it doesn't read PI_CODING_AGENT_DIR at all) lands
# bundled skills in exactly the spot the runner stage later snapshots into
# /opt/pi-home-defaults/.pi/agent, alongside the rest of pi's home dir.
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS skills-seed
ARG PI_WEB_BUNDLED_SKILLS=""
ENV HOME=/opt/pi-home-defaults
RUN PI_CODING_AGENT_DIR="$HOME/.pi/agent" \
  && mkdir -p "$PI_CODING_AGENT_DIR" \
  && if [ -n "$PI_WEB_BUNDLED_SKILLS" ]; then \
       echo "$PI_WEB_BUNDLED_SKILLS" | tr ',' '\n' | while IFS= read -r pkg; do \
         pkg="${pkg#"${pkg%%[![:space:]]*}"}"; \
         pkg="${pkg%"${pkg##*[![:space:]]}"}"; \
         [ -z "$pkg" ] && continue; \
         echo "Bundling skill: $pkg"; \
         npx --yes skills add "$pkg" -y --agent pi -g || exit 1; \
       done || exit 1; \
     fi

# ---------------------------------------------------------------------------
# runner: minimal runtime image
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS runner

# Pre-bundled toolset available to the pi agent's shell/file tools and to
# Pi Web's own git-backed features (diffs, worktrees) out of the box.
# build-essential/procps/file are Homebrew's documented Linux prerequisites
# (its installer otherwise tells the user to `apt-get install build-essential`
# and aborts). sudo is included so Homebrew's non-interactive `sudo -n` probe
# fails fast instead of erroring on a missing command — NONINTERACTIVE=1
# below makes that probe never block on a password prompt either way.
# python3/pip/venv/pipx back the uv/uvx/python toolchain.
RUN apt-get update && apt-get install -y --no-install-recommends \
      git \
      ripgrep \
      curl \
      ca-certificates \
      less \
      jq \
      python3 \
      python3-pip \
      python3-venv \
      pipx \
      build-essential \
      procps \
      file \
      sudo \
      util-linux \
    && rm -rf /var/lib/apt/lists/*

# Homebrew's Linux prefix must be owned by the (non-root) user that installs
# and runs it, and Homebrew refuses to run as root. A fixed, uncommon UID
# avoids colliding with the "node" user some Node base images ship at 1000,
# and keeps agent-volume file ownership stable across image rebuilds.
RUN useradd --create-home --home-dir /home/pi --shell /bin/bash --uid 10001 pi \
  && mkdir -p /home/linuxbrew/.linuxbrew \
  && chown -R pi:pi /home/linuxbrew/.linuxbrew

ENV NODE_ENV=production \
    PI_WEB_HOSTNAME=0.0.0.0 \
    PI_WEB_NO_OPEN=1 \
    PI_WEB_WORKSPACE=/workspace \
    HOMEBREW_NO_ANALYTICS=1 \
    HOMEBREW_NO_AUTO_UPDATE=1 \
    HOMEBREW_NO_ENV_HINTS=1 \
    HOMEBREW_NO_INSTALL_CLEANUP=1 \
    PATH="/home/pi/.local/bin:/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin:${PATH}"

# PI_CODING_AGENT_DIR is intentionally left unset: the pi-coding-agent
# package's own default (no override) resolves it to ~/.pi/agent, and
# leaving it at that default means it lives inside the /home/pi bind mount
# below instead of a second, separate one — which matters because a few
# tools the agent shells out to (the `skills` CLI in particular) hardcode
# ~/.pi/agent/skills and never look at this env var, so pointing it
# elsewhere silently splits agent state across two directories that persist
# on different schedules.
# pi's official installer installs it via `npm install -g` under the hood
# (per its own SDK docs: "the curl installer uses npm globally"). Run it as
# root so it lands in this image's npm global prefix (/usr/local, already on
# PATH) — the Node base image's global prefix isn't writable by non-root
# users, same reason a plain `npm install -g` would fail as `pi`. The
# installed CLI itself stays fully usable by the non-root `pi` user at
# runtime, same as any apt-installed system binary.
RUN curl -fsSL https://pi.dev/install.sh | sh

# Homebrew and uv, unlike pi, must be installed as the actual non-root user
# that will use them at runtime: Homebrew's Linux prefix has to be owned by
# whoever runs `brew install` later (the app's `pi` user, not root — a
# root-owned prefix would make brew unusable once the container drops
# privileges), and uv's official installer writes into the invoking user's
# own home directory ($HOME/.local/bin), not a shared system location.
USER pi
RUN NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
RUN curl -LsSf https://astral.sh/uv/install.sh | sh

USER root
WORKDIR /app

COPY --from=prod-deps /app/node_modules ./node_modules
COPY --from=builder /app/.next ./.next
COPY --chown=pi:pi --from=skills-seed /opt/pi-home-defaults/.pi /home/pi/.pi
COPY package.json next.config.ts ./
COPY bin ./bin
COPY public ./public
COPY docker/entrypoint.sh /usr/local/bin/docker-entrypoint.sh

# /opt/pi-home-defaults and /opt/pi-linuxbrew-defaults are full snapshots of
# pi's home dir and Homebrew's Linux prefix as build steps left them —
# useradd's skeleton dotfiles (.bashrc etc.), Homebrew/uv state, any
# build-time bundled skills merged in by the COPY above, and every formula
# `brew` itself pulled in while installing — taken *before* both become bind
# mounts at runtime (below). Empty bind mounts would otherwise shadow all of
# that; the entrypoint seeds fresh mounts from these snapshots on first run
# instead of losing it. `cp -a` as root preserves the pi:pi ownership the
# preceding chown just set, so neither snapshot needs its own separate
# chown — and note this is `cp`, not `brew`: root only ever copies files
# here, it never invokes the `brew` binary itself, so Homebrew's "refuses to
# run as root" check (which only fires when `brew` actually runs) never
# comes into play at build time or in the entrypoint below.
RUN chmod +x /usr/local/bin/docker-entrypoint.sh \
  && mkdir -p /workspace \
  && chown -R pi:pi /app /home/pi /home/linuxbrew/.linuxbrew /workspace \
  && cp -a /home/pi /opt/pi-home-defaults \
  && cp -a /home/linuxbrew/.linuxbrew /opt/pi-linuxbrew-defaults

# Stay root here on purpose: /home/pi, /home/linuxbrew/.linuxbrew, and
# /workspace are usually bind mounts from the host (see docker-compose.yml's
# ./.workspace/* mounts) and keep whatever UID owns them there, which won't
# generally match the `pi` user's UID inside the container. The entrypoint
# chowns those paths as root — a plain filesystem chown, never a `brew`
# invocation, so Homebrew's root check is never triggered — then drops to
# `pi` via `setpriv` before running anything else, including any actual
# `brew`/`uv`/app command. Untrusted code (skill/plugin installs, the app
# itself) never runs as root.
VOLUME ["/home/pi", "/home/linuxbrew/.linuxbrew", "/workspace"]
EXPOSE 30141

# /manifest.webmanifest, not "/": proxy.ts's auth middleware only matches
# "/" and "/api/:path*" (PWA manifest/service-worker requests must stay
# unauthenticated by design), so it's reachable without credentials even
# when PI_WEB_PASSWORD is set — unlike "/", which would make this
# healthcheck report unhealthy the moment Basic Auth is enabled.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-30141}/manifest.webmanifest" || exit 1

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["node", "bin/pi-web.js"]
