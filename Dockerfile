# syntax=docker/dockerfile:1
#
# Self-contained Pi Web image: builds the production Next.js app against the
# versions pinned in package-lock.json (bump the lockfile + rebuild to pick
# up updates), and bundles the CLI tools the pi agent commonly shells out to
# so a fresh container works offline for local file/git/search tool calls.
#
# Optional build-time skill bundling:
#   docker build --build-arg PI_WEB_BUNDLED_SKILLS="skill-a,skill-b" -t pi-web .
# installs those skill packages (via the public `skills` CLI) into the
# image's default agent directory; entrypoint.sh seeds them into the
# persistent /data/agent volume on first container start.

ARG NODE_VERSION=22.19.0

# ---------------------------------------------------------------------------
# deps: full dependency graph (incl. devDependencies) needed to build
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS deps
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci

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
RUN npm ci --omit=dev

# ---------------------------------------------------------------------------
# skills-seed: optionally pre-install a curated set of skill packages into
# the image's default agent directory. No-op (and always succeeds) when
# PI_WEB_BUNDLED_SKILLS is left empty, so the default build never depends on
# specific package names or extra network calls.
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS skills-seed
ARG PI_WEB_BUNDLED_SKILLS=""
ENV PI_CODING_AGENT_DIR=/opt/pi-defaults/agent
RUN mkdir -p "$PI_CODING_AGENT_DIR" \
  && if [ -n "$PI_WEB_BUNDLED_SKILLS" ]; then \
       echo "$PI_WEB_BUNDLED_SKILLS" | tr ',' '\n' | while IFS= read -r pkg; do \
         pkg="$(echo "$pkg" | xargs)"; \
         if [ -n "$pkg" ]; then \
           echo "Bundling skill: $pkg"; \
           npx --yes skills add "$pkg" -y --agent pi -g; \
         fi; \
       done; \
     fi

# ---------------------------------------------------------------------------
# runner: minimal runtime image
# ---------------------------------------------------------------------------
FROM node:${NODE_VERSION}-bookworm-slim AS runner

# Pre-bundled toolset available to the pi agent's shell/file tools and to
# Pi Web's own git-backed features (diffs, worktrees) out of the box.
RUN apt-get update && apt-get install -y --no-install-recommends \
      git \
      ripgrep \
      curl \
      ca-certificates \
      less \
      jq \
    && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home --home-dir /home/pi --uid 1000 --shell /bin/bash pi

WORKDIR /app
ENV NODE_ENV=production \
    PI_WEB_HOSTNAME=0.0.0.0 \
    PI_WEB_NO_OPEN=1 \
    PI_CODING_AGENT_DIR=/data/agent \
    PI_WEB_WORKSPACE=/workspace

COPY --from=prod-deps /app/node_modules ./node_modules
COPY --from=builder /app/.next ./.next
COPY --from=skills-seed /opt/pi-defaults /opt/pi-defaults
COPY package.json next.config.ts ./
COPY bin ./bin
COPY public ./public
COPY docker/entrypoint.sh /usr/local/bin/docker-entrypoint.sh

RUN chmod +x /usr/local/bin/docker-entrypoint.sh \
  && mkdir -p /data/agent /workspace \
  && chown -R pi:pi /app /data /workspace /home/pi /opt/pi-defaults

USER pi

VOLUME ["/data/agent", "/workspace"]
EXPOSE 30141

HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-30141}/" || exit 1

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["node", "bin/pi-web.js"]
