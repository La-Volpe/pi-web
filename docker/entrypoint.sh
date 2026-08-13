#!/usr/bin/env bash
# Container entrypoint: prepares the persistent agent/workspace directories,
# seeds them from the image's bundled defaults on first run, optionally
# bootstraps extra skill packages, then execs the real command (pi-web).
set -euo pipefail

AGENT_DIR="${PI_CODING_AGENT_DIR:-/data/agent}"
WORKSPACE_DIR="${PI_WEB_WORKSPACE:-/workspace}"
SEED_DIR="/opt/pi-defaults/agent"

mkdir -p "$AGENT_DIR" "$WORKSPACE_DIR"

# Volumes mount empty on first run. Copy the image's bundled agent defaults
# (settings + any skills baked in at build time via PI_WEB_BUNDLED_SKILLS)
# into the persistent volume once, so later restarts keep whatever the user
# changed at runtime instead of clobbering it on every start.
if [ -d "$SEED_DIR" ] && [ -z "$(ls -A "$AGENT_DIR" 2>/dev/null)" ]; then
  echo "[entrypoint] seeding $AGENT_DIR with bundled defaults"
  cp -a "$SEED_DIR/." "$AGENT_DIR/"
fi

# Optional first-run bootstrap of additional skill packages from a running
# container, e.g. PI_WEB_BOOTSTRAP_SKILLS="skill-a,skill-b". Requires
# outbound network access at container start. Runs once per volume.
if [ -n "${PI_WEB_BOOTSTRAP_SKILLS:-}" ] && [ ! -f "$AGENT_DIR/.bootstrap-skills-done" ]; then
  IFS=',' read -ra PKGS <<< "${PI_WEB_BOOTSTRAP_SKILLS}"
  for pkg in "${PKGS[@]}"; do
    pkg="$(echo -n "$pkg" | xargs)"
    [ -z "$pkg" ] && continue
    echo "[entrypoint] installing bootstrap skill: $pkg"
    if ! npx --yes skills add "$pkg" -y --agent pi -g; then
      echo "[entrypoint] warning: failed to install skill '$pkg', continuing" >&2
    fi
  done
  touch "$AGENT_DIR/.bootstrap-skills-done"
fi

exec "$@"
