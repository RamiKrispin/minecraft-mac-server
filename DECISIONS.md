# Architecture Decision Record

## ADR-001 — Paper as the Java server

**Decision:** Use Paper rather than the vanilla server.

**Why:** Paper is a widely used server implementation with operational documentation, plugin support, and performance improvements. Vanilla remains a fallback for maximum behavioral purity.

**Consequence:** Plugins must be reviewed and kept compatible with the pinned Paper/Minecraft version.

## ADR-002 — Docker Compose on macOS

**Decision:** Package the server as a Compose application.

**Why:** Repeatable configuration, explicit volumes, constrained resources, and easier AI-assisted implementation.

**Consequence:** Docker Desktop adds a lightweight Linux VM and its own networking layer. Host port bindings must be reviewed carefully.

**Confirmed (2026-12-05):** Docker Desktop is the runtime, rather than a native LaunchDaemon. Docker Desktop starts only after a user signs in, so every restart of the host Mac, including planned macOS updates, needs a sign-in before the server returns. Docker Desktop is set to start at sign-in, and the server uses `restart: unless-stopped`.

## ADR-003 — Tailscale for remote access

**Decision:** Use Tailscale for the private external-access baseline.

**Why:** It avoids public router port forwarding and provides identity-based encrypted connectivity.

**Consequence:** Every remote player must run Tailscale on a supported device, and access policy becomes part of server security.

## ADR-004 — Optional Bedrock bridge

**Decision:** Use Geyser, with Floodgate when Bedrock-only identities should join, to bridge Bedrock clients to the Java server.

**Why:** iPad runs Bedrock Edition, not Java Edition. Geyser translates the protocols.

**Consequence:** Cross-edition behavior is not perfectly identical. The bridge adds UDP exposure, plugin compatibility work, and another update surface.

## ADR-005 — No public access initially

**Decision:** Do not publish the server directly to the Internet in phase one.

**Why:** Public exposure introduces bot scanning, denial-of-service risk, IP disclosure, account abuse, and substantially higher operational burden.

## ADR-006 — FileVault on, manual unlock after a power outage

**Decision:** Keep FileVault enabled on the host Mac and do not enable automatic login. After a power outage, crash, or restart, the operator unlocks the Mac by typing the password.

**Why:** Disk encryption protects the Mac's personal files and the world, backups staged locally, and the Floodgate key. Automatic login cannot be used with FileVault. The operator accepts that the server stays down until someone signs in.

**Consequence:** The host Mac restarts automatically after a power failure (`pmset autorestart 1`) and then waits at the unlock screen. Once the operator signs in, Docker Desktop starts and brings the server back without further steps. Recovery time depends on the operator being available. Revisit this if unattended recovery becomes a requirement.

## ADR-007 — Consistent backups through RCON while the server runs

**Decision (2026-12-20):** Take each backup with RCON inside the container: `save-off`, `save-all flush`, copy the data to a staging folder on the Mac's disk, `save-on`, then archive from staging. `save-on` always runs, through a trap.

**Why:** The server keeps running and players stay connected. Stopping the server would interrupt play at every scheduled backup, and a backup sidecar would add a second image to pin and a second container with access to the data.

**Consequence:** World saving is paused only during the local copy. The Mac's disk needs room for the staging copy, and the script must restore `save-on` after any failure.

## ADR-008 — Scheduled backups through a user LaunchAgent

**Decision (2026-12-20):** A user LaunchAgent runs every 6 hours. It runs `make backup` only when the server is running, logs to `runtime/logs/backup.log`, and shows a macOS notification on failure.

**Why:** It runs while the operator is signed in, the same condition as Docker Desktop (ADR-002, ADR-006), needs no `sudo`, and makes a failure visible on the Mac.

**Consequence:** No scheduled backup runs before sign-in. The operator installs and removes the agent explicitly with `make backup-schedule` and `make backup-unschedule`.

## ADR-009 — Live restore keeps the old data folder

**Decision (2026-12-20):** `make restore` refuses while the server runs, renames the current data folder to `<folder>.before-restore-<time>`, and unpacks the backup into a fresh folder. It never deletes the old folder. The operator then runs `make up`.

**Why:** Player world data comes first. A wrong or damaged backup can be undone, and a command leaves less room for mistakes than manual steps under pressure.

**Consequence:** Each restore needs disk space for a second copy of the data, and the operator removes old `.before-restore-` folders by hand.

## ADR-010 — Backup retention, log rotation, and no off-device copy yet

**Decision (2026-12-20):** Accept section 4 of `ai/MAINTENANCE_PLAN.md` for 0.0.3. Keep 48 scheduled, 14 daily, 8 weekly, and 6 monthly backups; the last 2 `pre-upgrade` backups are never pruned automatically. Rotate Docker logs (`json-file`, `max-size: 10m`, `max-file: 5`). Defer the off-device copy to after 0.3.0.

**Why:** The monthly tier covers damage noticed late, the `pre-upgrade` backups make rollback possible, and log rotation keeps container logs from filling the disk. An off-device copy would add a tool, an encryption key to manage, and a second destination.

**Consequence:** Known limit until the off-device copy exists: losing both the Mac and the backup destination loses the world.

## ADR-011 — Health check on demand first

**Decision (2026-12-22):** 0.1.0 adds `make health`, run by the operator. The 15-minute LaunchAgent with notifications moves to 0.2.0.

**Why:** In 0.1.0 the only player sits at the Mac, and a failed scheduled backup already shows a notification. A second background job is worth its upkeep once other people depend on the server.

**Consequence:** Until 0.2.0, nobody is told by the Mac when the server itself is unhealthy.

## ADR-012 — The allowlist lives in the server's data folder

**Decision (2026-12-22):** The allowlist and the operator list are the server's own `whitelist.json` and `ops.json`, changed only through the `make player-*` and `make op-*` commands, which use RCON inside the container.

**Why:** Both files are already in every backup and move with the world. Player names stay out of Git and `.env`, and there is one source of truth.

**Consequence:** Changing the list needs a running server. Never set `WHITELIST` or `OPS` for the image, because it would then change the same files at start.

## ADR-013 — Personal settings live in ~/.config, outside the repository

**Decision (2026-12-24):** `.env` and `site-profile.md` live in `~/.config/minecraft-mac-server/`. `MC_CONFIG_DIR` names another folder. A `.env` in the repository is never read. The repository ships only examples with placeholders.

**Why:** The operator keeps the settings of every application under `~/.config`, and the repository is public: anyone can fork it, and no commit can carry someone's settings.

**Consequence:** All checkouts and worktrees on a Mac share one set of settings, so the backup lock lives in that folder too. Settings of 0.0.3 or older are copied only by `make settings-migrate`, never silently, and the old files stay. The allowlist and operator list stay in the data folder (ADR-012), also outside Git, because the server rewrites them.

## ADR-014 — Play is blocked unless this Mac's record allows it

**Decision (2026-12-26):** Each settings folder holds one record, `world-state`. The server starts only when that record says that this Mac may run the world. `make up`, `make data-init`, and `make restore` read it first, and the start gate reads it again just before the container starts. A record that is missing, empty, cut off, unreadable, unknown, or written on another Mac or for another settings folder blocks play.

- **The record** holds the state, a random ID of the world, the ID of the move, and a hashed identifier of this Mac. It replaces the "active host" row planned for the profile, because the operator edits the profile by hand.
- **A move is proven by files, not by trust.** The old Mac writes a handoff file as its last step, after it has retired its world. The new Mac cannot open the world without it. Cancelling after that needs a release file from the new Mac.
- **Backups carry the ID of their world**, and `make restore` accepts only backups of this Mac's own world. A backup from before 0.1.1 has no ID and needs a typed confirmation.
- **Existing setups run `make world-claim` once**, with a typed confirmation that no other Mac runs the world.
- **One deliberate way past the block** (decided 2026-12-26): `make world-recover`, for a Mac that is lost or broken, or for a lost or damaged record. The operator types "the other Mac will never run this world again". The record keeps the date and the reason, and `make health` warns about it. It is never offered as a retry or as a way to cancel.

**Added by the final review (2026-12-26):**

- **A marker file takes the place of the data folder** on the Mac that gave its world away. Releases before 0.1.1 do not know the record: `make restore` of 0.0.3 and 0.1.0 creates a missing data folder, and `make up` would then run the old copy. They refuse a file in that place, and Docker cannot mount it. Only `make move-cancel`, `make move-in`, and `make world-recover` remove it, each just before a world goes there.
- **The record belongs to its settings folder**, by a hash of the folder's path. A copy of the folder on the same Mac would otherwise stay "active" after the world has moved. A folder that was moved or renamed is blocked too, until it is back or `make world-recover` is run.
- **One lock for each settings folder** (`.world-lock`, a kernel lock) covers every command that moves, restores, or starts the world. It ends with its process, so nothing is left behind after a crash or a power cut.
- **The world is compared with its backup once more** after the rename and before the handoff file, when nothing can start a server on it any more.

The formats of the record, the handoff file, the release file, and the marker are fixed in the header of `scripts/lib/world-state.sh`.

**Why:** At most one Mac may be able to open the world, also after a failure or a restart. Two copies that were both played on cannot be merged. The scripts cannot tell an old setup from a lost record, so "missing" has to block.

**Consequence:** The first `make up` after an upgrade from 0.1.0 is refused until `make world-claim`. There is no live link between the Macs: someone who edits these files by hand, or starts a renamed data folder with their own Docker commands, can get around the block. A release before 0.1.1 can also still restore a backup into a data folder of its own, where no marker is. The checksums in the files catch damage, not forgery. `make world-recover` cannot reach the other Mac: a wrong confirmation can open the world twice.
