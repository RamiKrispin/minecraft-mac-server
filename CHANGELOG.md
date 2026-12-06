# Changelog

Version numbers identify releases of this repository's server setup. See `ai/IMPLEMENTATION_PLAN.md` for the roadmap.

## 0.0.1 - unreleased

Host readiness: check whether an Apple Silicon Mac is ready and validate its configuration. This release does not start a Minecraft server.

### Added

- Pinned versions in `config/versions.env`: image `itzg/minecraft-server:2026.11.1-java25` (by digest), Java 25, Minecraft 26.3, Paper build 273.
- `compose.yaml` and `compose.minecraft.yaml`: Java port on loopback only, RCON never published, EULA not accepted by default, online mode and allowlist on.
- `.env.example` documenting the machine settings.
- `scripts/preflight.sh`: detects the Mac, Docker, firewall, power, Tailscale, and Docker Desktop start-at-sign-in settings; validates `.env`, memory, and the site profile. It changes no Mac setting.
- `make preflight`, `make profile`, `make config`, `make versions`, `make test`.
- `scripts/test-v0.0.1.sh`: the release checks, with results saved under the Git-ignored `tmp/`.
- Site profile template with the Mac's role (development or host).
- Geyser and Floodgate builds recorded for 0.2.0 in `config/bridge-versions.md` (not installed).
- Project rule: longer test runs are scripts that save their results under `tmp/`.

### Changed

- Copies of `.env` such as `.env.bak` are ignored by Git.
- The old Compose examples that opened the port on every interface and pre-accepted the EULA now point to the implemented files.
- The architecture and security documents describe RCON as used inside the container only.

### Known limits

- Nothing has started the server. Boot, the Paper install, the real listener, the allowlist, and clean shutdown are untested until 0.0.2.
- Nothing checks the published ports before a start. A local `compose.override.yaml` could publish more ports while `make config` still passes. 0.0.2 must gate the start on the resolved configuration and preflight.
- Preflight does not detect a version pin overridden in `.env` or the shell; `make config` does.
- A missing data folder is accepted and would be created, so a mistyped path or unplugged drive would give an empty world (0.0.2 or 0.0.3).
- The RCON password is readable through `docker inspect` and `docker compose config`, and the image is expected, but not verified, to write it into the data folder (0.0.2, and exclude it from 0.0.3 backups).
- No Compose project name is set, so it follows the folder name.
- The memory check tolerates up to about 6% more than the Docker engine reports.
- Preflight accepts any `127.x.x.x` bind address (only `127.0.0.1` works on macOS) and short RCON passwords, and does not check `.env` file permissions.
- The preflight target release is set by hand in each release.
- `make profile` keeps a new backup whenever free storage changed, with no retention.

### Not run

- A real host Mac, a Mac with less RAM, non-Apple-Silicon hardware, and `shellcheck`.
