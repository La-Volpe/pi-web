# Running Pi Web in Docker

A self-contained image that builds Pi Web from this repository's pinned
dependencies and bundles the toolset the pi agent commonly reaches for when
it runs shell/file tool calls, so a fresh container is usable without extra
host setup:

- `git`, `ripgrep`, `curl`, `jq`, `less`, `ca-certificates`
- the **pi coding agent CLI** itself (`pi`), via the official
  `https://pi.dev/install.sh` installer
- **Homebrew** (`brew`), via the official Homebrew/install script
- **npm**/`npx` (ships with the Node.js base image)
- **Python toolchain**: `python3`, `pip`, `pipx`, and **uv**/`uvx` via the
  official Astral installer

Each of these is installed with its own official script/package manager at
image build time rather than vendored, so rebuilding the image (see
[Keeping Packages and Tools Updated](#keeping-packages-and-tools-updated))
picks up whatever that installer currently resolves to.

## Quick Start

Clone this repo and run Compose — all persistent directories live inside
the checkout, so there's nothing else to set up:

```bash
git clone https://github.com/La-Volpe/pi-web.git
cd pi-web
docker compose up --build
```

Open [http://127.0.0.1:30141](http://127.0.0.1:30141). Use `PI_WEB_PASSWORD`
(see below) whenever the container is reachable from outside your machine.

Equivalent plain `docker run`, if you'd rather not use Compose:

```bash
docker build -t pi-web .
docker run --rm --init -p 30141:30141 \
  -v "$PWD/.workspace/home:/home/pi" \
  -v "$PWD/.workspace/linuxbrew:/home/linuxbrew/.linuxbrew" \
  -v "$PWD/.workspace/projects:/workspace" \
  pi-web
```

`--init` (Compose: `init: true`, already set in `docker-compose.yml`) matters
here specifically: `bin/pi-web.js` spawns `next start` as a child process and
never registers a `SIGTERM` handler. As this container's PID 1 — which it
becomes purely as a side effect of how the entrypoint `exec`s into it, not
by any special container config — an unhandled `SIGTERM` is silently ignored
by the kernel's PID-1 default, so `docker stop` would otherwise hang for the
full grace period before Docker force-kills it. `--init` runs Docker's
built-in `tini` as the actual PID 1 instead, which forwards signals
correctly.

## Volumes

All persistent paths are bind mounts under a single `.workspace/` directory
at the repo root, so `git clone` + `docker compose up` is enough — nothing
to create outside the checkout, and nothing Docker-managed to hunt down
later:

| Host path | Container path | Purpose |
| --- | --- | --- |
| `./.workspace/home` | `/home/pi` | Pi's **entire home directory** — dotfiles (`.bashrc`, `.profile`), uv state, npm cache, and `~/.pi/agent` (sessions, auth/model config, and installed plugins/skills, via `PI_CODING_AGENT_DIR`'s default). Bind-mounting the whole home dir, not just the agent subdir, means anything the agent installs or configures at runtime — including skills, which are written by a helper CLI that always targets `~/.pi/agent/skills` regardless of `PI_CODING_AGENT_DIR` — survives container recreation, not just a restart. |
| `./.workspace/linuxbrew` | `/home/linuxbrew/.linuxbrew` | Homebrew's actual Linux prefix — every formula `brew install`ed, at build time or at runtime. Kept as a separate mount rather than folded into `/home/pi` because it's not under `/home/pi`: Homebrew only ships precompiled binaries ("bottles") for this exact path, so moving it would mean every formula rebuilding from source. |
| `./.workspace/projects` | `/workspace` | Project files Pi Web should be able to browse and run the agent against. Put (or symlink) the repositories you want to work on inside here. |

`.workspace/home`, `.workspace/linuxbrew`, and `.workspace/projects` are
tracked as empty directories (via `.gitkeep`) so they exist right after
cloning; their contents are gitignored. The container starts as root just
long enough to `chown` these mounts to its app user — host bind mounts
otherwise keep whatever UID created them, which won't generally match the
container's user — then drops to the unprivileged `pi` user via `setpriv`
before running anything else, including the app itself and any actual
`brew`/`uv` invocation. Root only ever touches ownership bits here; it never
runs `brew` itself, so Homebrew's "refuses to run as root" check is never
triggered by this. See `docker/entrypoint.sh`.

Pi Web's file browser only exposes session cwds, their resolved project
roots, and `~/pi-cwd-*` — put the projects you want to work on inside
`.workspace/projects` (or a parent directory containing several) rather than
mounting the whole filesystem.

## Environment Variables

| Variable | Purpose | Default in this image |
| --- | --- | --- |
| `PORT` | Server port | `30141` |
| `PI_WEB_HOSTNAME` | Bind hostname | `0.0.0.0` (container-wide default; still loopback-only from the host unless you publish the port) |
| `PI_WEB_PASSWORD` | Enables HTTP Basic Auth (username `pi`). **Set this** whenever the container's port is published beyond `127.0.0.1` on the host. | unset |
| `PI_WEB_ALLOWED_HOSTS` | Extra proxy/custom hostnames allowed to reach the server | unset |
| `PI_CODING_AGENT_DIR` | Agent data directory. Leave unset unless you need it elsewhere — the default (`~/.pi/agent`) is what keeps it inside the `/home/pi` bind mount; see the Volumes section above. | unset (resolves to `/home/pi/.pi/agent`) |
| `PI_WEB_WORKSPACE` | Documented default project mount point (informational; the entrypoint just ensures it exists) | `/workspace` |
| `PI_WEB_BOOTSTRAP_SKILLS` | Comma-separated skill packages to install the first time a container starts against an empty `/home/pi` volume (needs outbound network at startup) | unset |

Basic Auth does not encrypt traffic — put a TLS-terminating reverse proxy or
VPN in front of the container before exposing it beyond a trusted LAN, same
as the non-Docker deployment described in the main [README](../README.md).

## Bundling Tools and Plugins

Two independent, opt-in mechanisms bundle extra skills into the image or a
fresh volume; neither is required for the image to build or run:

- **Build-time**: `docker build --build-arg PI_WEB_BUNDLED_SKILLS="skill-a,skill-b" -t pi-web .`
  installs those packages (via the same public `skills` CLI Pi Web's own
  Skills panel uses) into the image's default agent directory at build
  time. The entrypoint copies that seed into `/home/pi` the first time it
  is empty, so every container started from the image already has them —
  without needing network access at container start. A misspelled or
  unpublished package name fails the `docker build` outright (rather than
  silently producing an image missing that skill), so a successful build
  means every listed package installed.
- **First-run (runtime)**: set `PI_WEB_BOOTSTRAP_SKILLS` on `docker run`/Compose
  to install packages the first time `/home/pi` is empty, instead
  of (or in addition to) build-time bundling. Requires the container to
  reach the registry at startup; runs once per volume (tracked by a marker
  file under `~/.pi/agent`) and is safe to leave set across restarts.

Additional plugin packages (extensions, prompts, themes) can be installed
any time after the container is running through Pi Web's own **Plugins**
panel — that always talks to the live npm registry, so it keeps working the
same way it does outside Docker.

## Pre-installed CLI Toolchain

`pi`, `brew`, and `uv`/`uvx` are installed via their official scripts while
building the `runner` stage, but not all as the same user — each runs as
whichever user actually needs to own the result:

- **`pi`** installs as **root**. Its official installer runs
  `npm install -g` under the hood (per its own docs — the curl installer
  and `npm install -g` are removed the same way), and the Node base image's
  global npm prefix (`/usr/local`) isn't writable by a non-root user. This
  lands `pi` at `/usr/local/bin/pi`, already on `PATH`, and it's fully
  usable by the non-root `pi` user at runtime — same as any apt-installed
  system binary.
- **`brew`** and **`uv`/`uvx`** install as the non-root **`pi`** user.
  Homebrew's Linux prefix has to be owned by whoever runs `brew install`
  later — the app's `pi` user, not root, since a root-owned prefix would be
  unusable once the container drops privileges — and Homebrew's installer
  refuses to run as root outside a few auto-detected CI/container cases
  anyway. uv's installer writes into the invoking user's own
  `$HOME/.local/bin`, so it needs to run as `pi` to land in `pi`'s home.

Their binaries are put on `PATH` via:

```
/home/pi/.local/bin:/home/linuxbrew/.linuxbrew/bin:/home/linuxbrew/.linuxbrew/sbin
```

(`/usr/local/bin`, where `pi` lands, is already on the base image's `PATH`.)
If a future installer version changes its install location, add the new
path to the `PATH` `ENV` in the `runner` stage of the `Dockerfile`. Verify
after building:

```bash
docker run --rm pi-web sh -c 'pi --version; brew --version; uv --version; python3 --version; npm --version'
```

Homebrew's Linux prefix (`/home/linuxbrew/.linuxbrew`) and its
`build-essential`/`procps`/`file` prerequisites add real weight to the
image — expect a noticeably larger build than a plain Next.js image in
exchange for `brew install`ing arbitrary packages inside the container.
That same weight applies to `.workspace/linuxbrew` once seeded on first
run — it's a real copy of Homebrew's base install, not a thin reference.

## Keeping Packages and Tools Updated

This image intentionally does not vendor frozen copies of the pi SDK,
Next.js, or the OS packages — rebuild it to pick up updates:

```bash
docker build --pull --no-cache -t pi-web .
```

- `--pull` refreshes the `node:22-bookworm-slim` base image (and therefore
  `apt` package versions available to `git`/`ripgrep`/etc.).
- Dependencies are installed from `package-lock.json` at build time
  (`npm ci`), so bumping the lockfile (`npm update` + commit, or a dependency
  PR) and rebuilding is how the bundled Node package versions move forward.
- Skills/plugins installed at runtime through the UI or
  `PI_WEB_BOOTSTRAP_SKILLS` always resolve against the live registry, so
  they aren't pinned by the image at all.
- `pi`, Homebrew, and `uv` are installed from their official install
  scripts, which resolve the latest release at build time — a plain
  `docker build` (Docker's layer cache lets an unrelated app-code change
  skip re-running them) or `--no-cache` rebuild picks up new versions the
  same way running the installer again on a host machine would.

## Notes

- The app runs as a non-root `pi` user. The container itself starts as root
  only to `chown` the bind-mounted volumes (as seen inside the container) to
  that user, then immediately drops privileges — see [Volumes](#volumes). If
  you point `PI_WEB_WORKSPACE` at a different bind mount, the same
  auto-chown applies to wherever it resolves to.
- The container's `HEALTHCHECK` polls `/manifest.webmanifest`, not `/` —
  see the comment above `HEALTHCHECK` in the Dockerfile for why (`/` is
  Basic-Auth-protected once `PI_WEB_PASSWORD` is set, which would otherwise
  make the container report itself unhealthy the moment an operator follows
  this doc's own advice to set one). Give the first boot a little time via
  `--start-period` if you're building on slow storage.
