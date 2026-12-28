# Changelog

Version numbers identify releases of this repository's server setup. See `ai/IMPLEMENTATION_PLAN.md` for the roadmap.

## 0.1.1 - Unreleased

Move to another Mac: take the world to a second Apple Silicon Mac, with a block on play so that two Macs do not run the same world.

### Changed

- **Play needs a world record** (ADR-014). `make up`, `make data-init`, and `make restore` work only when the file `world-state` in your settings folder says that this Mac may run the world. Coming from 0.1.0, run `make stop`, then `make world-claim` once, then `make up`. Until then `make up` refuses to start.
- `make data-init` asks you to type `new world` before it makes a first world.
- Backups record which world they hold. `make restore` refuses a backup of another world, and asks you to confirm one made before 0.1.1.
- `make health` and `make inspect` show whether this Mac may run its world.
- Commands that move, restore, or start the world take turns. A second one waits a few seconds, then refuses.

### Added

- `make move-prepare`, `make move-in`, and `make move-abort` on the new Mac; `make move-out` and `make move-cancel` on the old one. The files travel over the home network, with AirDrop, or on an external drive. The world opens on the new Mac only after the backup is checked in a separate test server and the old Mac has given the world up. A move that stops goes on with the same command. `DRY_RUN=1` shows what `move-out` and `move-in` would do.
- `make move-status`: the state of this Mac's world and the next command. Read-only.
- `make world-claim`: records once that this Mac runs the world it already has.
- `make world-recover`: for a Mac that is lost or broken, or a lost or damaged record. It needs a typed sentence, because a wrong answer can open the world on two Macs.
- Docs: moving to another Mac, cancelling, moving back, a separate development world, and each message of the block.
- Tests: `scripts/test-play-block.sh`, `scripts/test-move-out.sh`, `scripts/test-move-in.sh`, `scripts/test-recover.sh`, `scripts/test-rehearsal.sh` (a move between two pretend Macs), `scripts/test-move-guided.sh` (the real move, step by step), and the release gate `scripts/test-v0.1.1.sh`.

### Known limits

- The Macs have no live link. Editing the record or the move files by hand gets around the block.
- Releases before 0.1.1 do not know the record. `make move-out` leaves a marker file in the place of the data folder, which stops them there. An older checkout with a data folder of its own can still restore an old backup, so do not use one on the old Mac.
- A settings folder that is moved or renamed no longer matches its record, and play is blocked until it is back.
- The scripts never turn Remote Login on or off. Turn it off yourself after a network move.
- Only the Mac that runs the server can join. Home network play comes in 0.2.0, remote play in 0.3.0.

## 0.1.0 - 2026-12-24

Play on the Mac: join from Minecraft: Java Edition on the Mac that runs the server, with an allowlist, operator commands, and a health check. Your settings now live outside the repository.

### Changed

- **Your settings move out of the repository** (ADR-013). `.env` and `site-profile.md` are read from `~/.config/minecraft-mac-server/`, or from `MC_CONFIG_DIR`. Coming from 0.0.3, run `make settings-migrate` once after updating (`DRY_RUN=1` shows it first). It copies, overwrites nothing, and deletes nothing. Until then `make up` refuses to start and scheduled backups fail with a notification.
- The backup lock moved to the settings folder, because every checkout now shares the same settings.
- The start gate refuses a container whose allowlist or enforcement is off. Once the server is healthy, `make up` also reads `online-mode`, `white-list`, and `enforce-whitelist` in its `server.properties`, and stops a server it just started if one of them is not on.

### Added

- `make players`, `make player-add NAME=<name>`, `make player-remove NAME=<name>` (ADR-012): the allowlist, changed through the running server and confirmed by reading it back. Removing a player also takes operator rights away and disconnects the player.
- `make op-add NAME=<name>` and `make op-remove NAME=<name>`: operator rights, only for a player on the allowlist. Nobody is an operator by default.
- `make health` (ADR-011): a read-only check of the server, versions, port, access settings, tick rate, disk space, and backups, one line each. It runs only when you run it.
- `make settings`: shows the settings folder and creates a missing `.env` from the example.
- `scripts/test-settings.sh`: tests for the settings folder, the migration, and a scan for personal data in the tracked files.
- Docs: from a fresh clone to the first join, players and operators, joining from the Mac, troubleshooting by game message, who can join, and maintenance checklists (`docs/10-maintenance.md`).
- Tests: `scripts/test-players.sh`, `scripts/test-gate-health.sh`, `scripts/test-health.sh`, `scripts/test-persistence.sh` (AT-02 and the allowlist), `scripts/test-secrets.sh` (AT-13, the files and the full Git history), `scripts/test-play.sh` (the guided test with the game), `scripts/test-v0.1.0-all.sh` (every suite), and the release gate `scripts/test-v0.1.0.sh`.

### Known limits

- Only the Mac that runs the server can join. Home network play comes in 0.2.0, remote play in 0.3.0.
- The server runs Minecraft 26.3. A newer game cannot join: use a 26.3 installation in the launcher.
- Nothing runs `make health` for you, so the Mac does not tell you when the server is unhealthy.
- The limits of 0.0.3 on backups still apply: no off-device copy yet.

### Not run

- A real host Mac and `shellcheck`.

## 0.0.3 - 2026-12-22

Save and recover: the world survives a new container, backups are taken by hand and every 6 hours, checked, and pruned, and a backup can be proven and put back as the live world.

### Added

- `make backup` (`scripts/backup.sh`): backs up the world and settings to `MC_BACKUP_DIR`. While the server runs it pauses world saving (`save-off`, `save-all flush`), copies, and turns saving on again, also after a failure, Control-C, or a killed script (ADR-007). The archive is written as `.partial`, read back, checked file by file against its manifest, and only then named `mcms-<time>-<label>.tar.gz` with a `.sha256` file. The manifest records the repository version, Git commit, the four version pins, the label, and the Mac role.
- Backups leave out or blank the RCON password and files, `eula.txt`, `.env`, keys, and the server files the image downloads again. A backup is refused if the live RCON password appears anywhere else in it.
- `make backup LABEL=<name>` names a backup. Labels other than `scheduled` and `manual`, such as `pre-upgrade-...`, are never pruned.
- Retention (ADR-010): after each verified backup, keep the newest 48, the newest of each of the last 14 days, 8 weeks, and 6 months. Only this Mac's `scheduled` and `manual` backups are pruned, and only when the newer ones that stand in for them pass their checksum.
- `make backups` lists the backups with their checksum result; `make backup-verify BACKUP=<file>` checks one file by file.
- `make backup-schedule` (with `DRY_RUN=1`), `make backup-unschedule`, and `make backup-schedule-status` (ADR-008): a user LaunchAgent backs up every 6 hours with the label `scheduled`, only while the server is running (not while it is still starting). It logs to `runtime/logs/backup.log` and shows a macOS notification when a backup fails. It installs nothing if the backup folder check fails.
- `make restore-test`: loads the newest backup (or `BACKUP=<file>`) in a separate server with no published port and only its own temporary folder, compares the running versions with the manifest, and can read a sign (`SIGN`, `SIGN_TEXT`). The live data folder is not touched.
- `make restore BACKUP=<file>` (ADR-009): puts a backup back as the live world. It refuses while the server runs, verifies and unpacks next to the data folder first, then renames the current folder to `<folder>.before-restore-<time>` and never deletes it. It refuses a backup made with other versions unless `ALLOW_VERSION_CHANGE=1`, and always refuses one from a newer Minecraft.
- Preflight: `MC_BACKUP_DIR` is required. It fails when the folder is missing (it is never created), on a drive that is not connected, not writable, inside or around the data folder, or with less free space than 3 times the last backup. A backup folder on the same disk as the world is a warning on a development Mac and a failure on a host Mac. `make backup` runs the same checks.
- Docker log rotation for the server container (json-file, 10 MB, 5 files).
- Docs: backups, the schedule, recovery from a backup, the backup required before each server or plugin upgrade, rolling back an upgrade with the `pre-upgrade` backup, and troubleshooting for each.
- Tests: `scripts/test-backup.sh`, `scripts/test-restore.sh`, `scripts/test-backup-schedule.sh`, `scripts/test-rollback.sh` (a rollback rehearsal from a newer Paper build on a disposable copy), `scripts/test-all.sh` (every suite plus the real settings), and the release gate `scripts/test-v0.0.3.sh` with AT-02 and the acceptance table.

### Changed

- `MC_BACKUP_DIR` must be set in `.env` and the folder must exist before `make up`, because preflight now checks it. On a development Mac, `mkdir -p ./runtime/backups` and `MC_BACKUP_DIR=./runtime/backups` are enough.
- `scripts/test-v0.0.2.sh` tests its own checkout, and reports SKIP instead of FAIL when its lifecycle part was only skipped because the server was running.

### Known limits

- The host Mac has no off-device backup folder yet (external drive or NAS). Until it has one, a disk failure on the Mac loses the world and its backups together.
- `pre-upgrade` backups are never pruned, so delete old ones by hand once a newer upgrade has its own and it passed `make restore-test`.
- A scheduled backup needs the Mac awake and the server running. A run missed while the Mac sleeps happens once at wake.
- The rollback rehearsal simulates an upgrade with a newer Paper build of the same Minecraft version, on a copy. No real upgrade has been rolled back yet.

### Not run

- A real host Mac and `shellcheck`.

## 0.0.2 - 2026-12-08

First server boot: start Paper with a disposable world on the Mac's loopback address, stop it cleanly, and see when it is ready. Host power settings and recovery after a power outage.

### Added

- `make data-init`: first run only. Creates the data folder if needed, generates the world through the start gate, confirms the save, and stops. Leaves an existing world untouched and refuses a folder that holds other files.
- `make up`: starts only when the saved world (`<MC_DATA_DIR>/world/level.dat`) is present, through the start gate, waits until healthy, and prints `ready:` with the running Java, Minecraft, and Paper versions.
- The start gate (`scripts/server.sh`): refuses Compose override files and `COMPOSE_FILE`, `COMPOSE_PROJECT_NAME`, `COMPOSE_ENV_FILES`; runs preflight; creates the container without starting it and checks the real container (pinned image by digest, `linux/arm64`, bridge network, only TCP 25565 on the bind address, exactly the data folder on `/data`, pinned versions, no RCON password); removes it on any failure.
- `make stop` (clean stop, confirms the world-save lines of this stop), `make logs`, and the read-only `make inspect`.
- `make host-power` (with `DRY_RUN=1`): on a Mac whose profile role is `host`, sets AC-power sleep to never and restart after power failure on, then reads them back.
- Preflight: role-aware power checks (FAIL on a host Mac), version pins overridden in `.env` or the shell, `.env` mode 600, a stale `RCON_PASSWORD` warning, and the target release read from the new `VERSION` file.
- `scripts/test-v0.0.2.sh` with `--before-restart` and `--after-restart`, `scripts/test-lifecycle.sh`, `scripts/test-compose-runtime.sh`.
- Docs: first run, start, stop, logs, inspect, ready, host power, recovery after a power outage (ADR-006), the start gate, and the data folder rule.

### Changed

- RCON password: no longer in `.env` or Compose. The image generates a new one at every start; `docker inspect` shows none. It lands in `.rcon-cli.env`, `.rcon-cli.yaml`, and `server.properties` in the data folder, which 0.0.3 backups must leave out or scrub.
- Compose: fixed project name `minecraft-mac-server`; the data folder is never created by Compose (`create_host_path: false`); world name fixed as `world`.
- Preflight: only `127.0.0.1` passes as the bind address before 0.2.0; the memory check has no tolerance over the Docker engine's memory.
- `make profile` keeps the newest 10 profile backups. `make test` saves its results under `tmp/test-results/`.
- `scripts/test-v0.0.1.sh` is replaced by `scripts/test-v0.0.2.sh`.

### Known limits

- Persistence across container recreation, backups, and restore are 0.0.3.
- `make host-power` has not been applied on a real host Mac (none chosen yet); only its refusal and dry run were tested.
- If `make up` times out waiting for healthy, the server is left running and the command says so.

### Not run

- A real host Mac, a Mac with less RAM, and `shellcheck`.

## 0.0.1 - 2026-12-05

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
