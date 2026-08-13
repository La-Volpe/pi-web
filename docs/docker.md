# Running Pi Web in Docker

A self-contained image that builds Pi Web from this repository's pinned
dependencies and bundles the CLI tools (`git`, `ripgrep`, `curl`, `jq`,
`less`) the pi agent commonly reaches for when it runs shell/file tool
calls, so a fresh container is usable without extra host setup.

## Quick Start

```bash
docker build -t pi-web .
docker run --rm -p 30141:30141 \
  -v pi-agent-data:/data/agent \
  -v "$PWD:/workspace" \
  pi-web
```

Open [http://127.0.0.1:30141](http://127.0.0.1:30141). Use `PI_WEB_PASSWORD`
(see below) whenever the container is reachable from outside your machine.

Or with Compose:

```bash
docker compose up --build
```

`docker-compose.yml` mounts a named volume for persistent agent data and
`./workspace` on the host as the container's `/workspace`; put the
project(s) you want Pi Web to browse there, or edit the bind mount to point
elsewhere.

## Volumes

| Path | Purpose |
| --- | --- |
| `/data/agent` | Pi's agent directory (`PI_CODING_AGENT_DIR`): sessions, auth/model config, and installed plugins/skills. Mount a named volume or bind mount so this survives container restarts and upgrades. |
| `/workspace` | Project files Pi Web should be able to browse and run the agent against. Mount your repositories (or a parent directory containing several) here. |

Pi Web's file browser only exposes session cwds, their resolved project
roots, and `~/pi-cwd-*` — mount the directories you actually want to work
in under `/workspace` (or another path) rather than the whole filesystem.

## Environment Variables

| Variable | Purpose | Default in this image |
| --- | --- | --- |
| `PORT` | Server port | `30141` |
| `PI_WEB_HOSTNAME` | Bind hostname | `0.0.0.0` (container-wide default; still loopback-only from the host unless you publish the port) |
| `PI_WEB_PASSWORD` | Enables HTTP Basic Auth (username `pi`). **Set this** whenever the container's port is published beyond `127.0.0.1` on the host. | unset |
| `PI_WEB_ALLOWED_HOSTS` | Extra proxy/custom hostnames allowed to reach the server | unset |
| `PI_CODING_AGENT_DIR` | Agent data directory | `/data/agent` |
| `PI_WEB_WORKSPACE` | Documented default project mount point (informational; the entrypoint just ensures it exists) | `/workspace` |
| `PI_WEB_BOOTSTRAP_SKILLS` | Comma-separated skill packages to install into `/data/agent` the first time a container starts against an empty volume (needs outbound network at startup) | unset |

Basic Auth does not encrypt traffic — put a TLS-terminating reverse proxy or
VPN in front of the container before exposing it beyond a trusted LAN, same
as the non-Docker deployment described in the main [README](../README.md).

## Bundling Tools and Plugins

Two independent, opt-in mechanisms bundle extra skills into the image or a
fresh volume; neither is required for the image to build or run:

- **Build-time**: `docker build --build-arg PI_WEB_BUNDLED_SKILLS="skill-a,skill-b" -t pi-web .`
  installs those packages (via the same public `skills` CLI Pi Web's own
  Skills panel uses) into the image's default agent directory at build
  time. The entrypoint copies that seed into `/data/agent` the first time it
  is empty, so every container started from the image already has them —
  without needing network access at container start.
- **First-run (runtime)**: set `PI_WEB_BOOTSTRAP_SKILLS` on `docker run`/Compose
  to install packages into `/data/agent` the first time it's empty, instead
  of (or in addition to) build-time bundling. Requires the container to
  reach the registry at startup; runs once per volume (tracked by a marker
  file) and is safe to leave set across restarts.

Additional plugin packages (extensions, prompts, themes) can be installed
any time after the container is running through Pi Web's own **Plugins**
panel — that always talks to the live npm registry, so it keeps working the
same way it does outside Docker.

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

## Notes

- The image runs as a non-root `pi` user; `/data/agent` and `/workspace`
  are `chown`-ed to that user at build time, but a bind-mounted host
  directory keeps its host ownership — adjust host-side permissions if the
  container reports permission errors writing to `/workspace`.
- The container's `HEALTHCHECK` polls `http://127.0.0.1:$PORT/` and expects
  the server to be listening; give the first boot a little time via
  `--start-period` if you're building on slow storage.
