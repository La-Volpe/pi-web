#!/usr/bin/env bash
# Container entrypoint: fixes ownership of bind-mounted volumes (as root),
# drops to the unprivileged app user, seeds pi's home dir and Homebrew's
# Linux prefix from the image's bundled defaults on first run, optionally
# bootstraps extra skill packages, then execs the real command (pi-web).
set -euo pipefail

APP_USER="pi"
HOME_DIR="/home/$APP_USER"
LINUXBREW_DIR="/home/linuxbrew/.linuxbrew"
# Defaults to ~/.pi/agent (nested inside the HOME_DIR mount below) unless
# explicitly overridden — see the Dockerfile's ENV block for why leaving
# this at its default matters.
AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME_DIR/.pi/agent}"
WORKSPACE_DIR="${PI_WEB_WORKSPACE:-/workspace}"

mkdir -p "$HOME_DIR" "$LINUXBREW_DIR" "$WORKSPACE_DIR"

# Bind-mounted host directories (e.g. ./.workspace/home, ./.workspace/projects)
# keep whatever ownership they have on the host, which rarely matches the
# container's app user UID. Fix that up once as root, then re-exec this same
# script as the unprivileged user for everything else — package installs
# (skills bootstrap, `brew install`, and anything else the running app
# shells out to) should never run as root; Homebrew in particular refuses
# to run as root outright. The chown here is a plain filesystem operation
# and never invokes `brew` itself, so that check never comes into play —
# root only ever touches ownership bits, then gets out of the way below.
if [ "$(id -u)" = "0" ]; then
  # Non-recursive on purpose: this only needs to let the app user create
  # entries in these directories, not rewrite ownership of whatever the
  # user already has checked out under ./.workspace/projects on the host.
  chown "$APP_USER:$APP_USER" "$HOME_DIR" "$LINUXBREW_DIR" "$WORKSPACE_DIR"
  export HOME="$HOME_DIR"
  # setpriv, not su/runuser: su-family tools go through a login/PAM-ish path
  # that, depending on distro and flags, can silently reset PATH and other
  # env vars on the way through — which would strand PI_CODING_AGENT_DIR,
  # the pi/brew/uv PATH entries, PI_WEB_HOSTNAME, etc. right before the app
  # starts. setpriv only ever changes uid/gid/groups and never touches the
  # environment, so every Dockerfile ENV survives this step unmodified.
  APP_UID="$(id -u "$APP_USER")"
  APP_GID="$(id -g "$APP_USER")"
  # Absolute path, not "$0" — Docker's exec-form ENTRYPOINT passes argv[0]
  # as a bare name that isn't guaranteed to resolve via PATH here.
  exec setpriv --reuid="$APP_UID" --regid="$APP_GID" --init-groups -- \
    /usr/local/bin/docker-entrypoint.sh "$@"
fi

SEED_DIR="/opt/pi-home-defaults"
LINUXBREW_SEED_DIR="/opt/pi-linuxbrew-defaults"

# Volumes mount empty on first run. Copy the image's fully-populated pi home
# dir (dotfiles, Homebrew/uv state, agent settings, and any skills baked in
# at build time via PI_WEB_BUNDLED_SKILLS) and Homebrew's own Linux prefix
# into their persistent volumes once, so later restarts — and packages
# installed at runtime via `brew install` — keep whatever the user changed
# instead of it being lost on every container recreation. These `cp -a`
# calls run as the unprivileged `pi` user (we're past the setpriv drop
# above), same as any real `brew install` would.
if [ -d "$SEED_DIR" ] && [ -z "$(ls -A "$HOME_DIR" 2>/dev/null)" ]; then
  echo "[entrypoint] seeding $HOME_DIR with bundled defaults"
  cp -a "$SEED_DIR/." "$HOME_DIR/"
fi
if [ -d "$LINUXBREW_SEED_DIR" ] && [ -z "$(ls -A "$LINUXBREW_DIR" 2>/dev/null)" ]; then
  echo "[entrypoint] seeding $LINUXBREW_DIR with bundled defaults"
  cp -a "$LINUXBREW_SEED_DIR/." "$LINUXBREW_DIR/"
fi

mkdir -p "$AGENT_DIR"

# Optional first-run bootstrap of additional skill packages from a running
# container, e.g. PI_WEB_BOOTSTRAP_SKILLS="skill-a,skill-b". Requires
# outbound network access at container start. Runs once per volume.
if [ -n "${PI_WEB_BOOTSTRAP_SKILLS:-}" ] && [ ! -f "$AGENT_DIR/.bootstrap-skills-done" ]; then
  IFS=',' read -ra PKGS <<< "${PI_WEB_BOOTSTRAP_SKILLS}"
  for pkg in "${PKGS[@]}"; do
    # Trim via pure parameter expansion, not `xargs` — under `set -e`, xargs
    # exiting non-zero (e.g. an unmatched quote character in a package name)
    # would abort this whole script, taking down pi-web's startup over one
    # malformed list entry. Parameter expansion can't fail.
    pkg="${pkg#"${pkg%%[![:space:]]*}"}"
    pkg="${pkg%"${pkg##*[![:space:]]}"}"
    [ -z "$pkg" ] && continue
    echo "[entrypoint] installing bootstrap skill: $pkg"
    if ! npx --yes skills add "$pkg" -y --agent pi -g; then
      echo "[entrypoint] warning: failed to install skill '$pkg', continuing" >&2
    fi
  done
  touch "$AGENT_DIR/.bootstrap-skills-done"
fi

exec "$@"
