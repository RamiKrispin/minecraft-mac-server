# Server Maintenance Plan

**Status — Proposal for review (2026-12-05).** Not part of the release plan yet. Nothing in `ai/IMPLEMENTATION_PLAN.md` changes until the operator accepts this proposal and the decisions at the end.

**Applies to:** the pinned set chosen in v0.0.1 decision 1, option A: `itzg/minecraft-server:2026.11.1-java25` by digest, Java 25, Minecraft 26.3, Paper build 273. Geyser 2.12.1 build 1318 and Floodgate 2.2.5 build 141 are recorded for 0.2.0 and not installed yet.

**Fixed constraints this plan keeps:** Apple Silicon Macs only. Docker Desktop with `restart: unless-stopped` (ADR-002). FileVault on with a manual unlock after every restart (ADR-006). Worlds, backups, `.env`, and the Floodgate key never in Git. Data moves between Macs only through backup files. One live server per world. Back up before every server or plugin upgrade. No floating tags.

## 1. Principles

1. **Every pin change is a release.** Changing any pin (image digest, Minecraft, Paper, Geyser, Floodgate) edits `config/versions.env`, so it follows the normal Git workflow in `AGENTS.md`: a version branch, tests, a release PR, the operator's approval, and a tag. Routine upgrades are patch releases (for example `0.3.1`). This keeps every pinned set that ever ran on the host tagged and recoverable.
2. **Rehearse on the development Mac, then upgrade the host.** The development Mac tests every upgrade against a restored copy of the latest host backup, loopback only, with no players. The copy is deleted after the test and never played. The host is upgraded only after the rehearsal and the rollback both pass.
3. **A Minecraft version bump is one-way for the world.** A world opened by a newer Minecraft cannot be opened by the older one. Rollback therefore always means "previous tag plus the pre-upgrade backup", never "previous tag against the current world".
4. **Every planned restart needs the operator.** Any macOS update, Docker Desktop update, or reboot leaves the host at the FileVault unlock screen. Schedule them when the operator can sign in right away.
5. **Useful monitoring beats impressive monitoring** (`docs/08-operations.md`). Scripts and notifications, no metrics stack.

## 2. Upgrade cadence by component

| Component | What triggers an upgrade | Target timing | Reversible? | Notes |
|---|---|---|---|---|
| **Minecraft version** (for example 26.3 → 26.4) | A new release, once Paper marks a build `STABLE` for it, the itzg image supports it, and (with cross-play on) Geyser supports it | Within 4 weeks of all three being true, and before Paper ends support for the current version | **No** for the world | Paper ended support for 26.2 about a month after 26.3 shipped (v0.0.1 decision 1), so staying put is not a safe option for long. Players' Java clients must match the new version. |
| **Paper build** (same Minecraft version) | New `STABLE` build | Monthly window; within 3 days for a security fix | Yes, with the same world version | Never use `experimental` or `alpha` channels on the host. |
| **Geyser and Floodgate** (from 0.2.0) | New release, or Bedrock players can no longer join | With each Minecraft bump; otherwise monthly; same day when the iPad or iPhone app updated and Bedrock joins fail | Yes | The Bedrock app on iPad and iPhone updates itself from the App Store. A new Bedrock release can break joins until Geyser supports it, so this is the most likely unplanned upgrade. Download only from the official GeyserMC site and check the published checksum. |
| **Container image** (`itzg/minecraft-server`) | New dated release | Monthly window, and whenever a Minecraft bump needs it | Yes | Pin by digest. Before pinning, confirm the `linux/arm64` manifest and that `java -version` reports 25. |
| **Java** | Comes with the image | With the image | Yes | Stay on Java 25 (LTS). Change the major Java version only when a Minecraft release requires it; that is a planned release with its own decision. |
| **Plugins** (any added later) | New release or security advisory | Monthly window; security fixes within 3 days | Usually yes | Run the plugin review checklist in `docs/07-security.md` before adding or upgrading. Official sources only. |
| **Docker Desktop** | New release | Monthly window, after a backup | Mostly | An update restarts the Docker VM, so the server restarts. Read the release notes for Apple Silicon or networking changes; re-run the listener check (AT-08) afterwards. |
| **macOS security updates** (Rapid Security Responses, background security updates, point releases) | Apple release | Within 7 days; within 48 hours if Apple reports active exploitation | No (practically) | Reboot needs the FileVault unlock. Run in a planned window after a backup. |
| **macOS major version** | Apple release (usually September) | Not before Docker Desktop and Tailscale list support, and not before the first point release (x.1). Upgrade the development Mac first and run preflight plus a boot test there | No | Re-check firewall, `pmset` sleep and `autorestart`, and Docker Desktop start at sign-in after the upgrade; major updates can reset them. |
| **Tailscale client** (from 0.3.0) | New release | Keep Tailscale's auto-update on | Yes | Re-run AT-06 and AT-07 if a release changes policy or networking behaviour. |

## 3. Upgrade process

Use the same process for every pin change. Steps 1 to 3 happen in the repository and on the development Mac; steps 4 to 6 on the host.

### 3.1 Prepare (development Mac)

1. Read the release notes for every component that changes. Record in the release plan file: the old and new pins, why the upgrade is needed, and whether the world changes version.
2. Check compatibility: the Paper build is `STABLE` and its Java minimum is met; the image tag has an ARM64 manifest; Geyser and Floodgate support the Minecraft version and the current Bedrock app version (when cross-play is on).
3. Create `dev/vX.Y.Z`, update `config/versions.env` and `config/versions.md`, and run `make preflight` and AT-01.

### 3.2 Rehearse (development Mac)

1. Copy the newest host backup to the development Mac and run `make restore-test` with the **current** pins. Confirm it loads.
2. Start the restored copy with the **new** pins, loopback only. Confirm the startup log shows the new versions, a test login works, and the test sign is intact. With cross-play on, test one Bedrock login.
3. Rehearse the rollback: stop, restore the same backup again, start with the old pins, and confirm it loads. This is the 0.0.3 upgrade rollback check, repeated for every upgrade.
4. Delete the rehearsal data. Record the results in the release PR.

### 3.3 Release

Release PR, operator approval, merge commit, tag, and GitHub Release, as `AGENTS.md` describes.

### 3.4 Upgrade the host

1. Tell the players about the downtime. Pick a time when the operator can unlock the Mac if anything restarts.
2. `make stop` and confirm the clean-shutdown line in the log.
3. `make backup LABEL=pre-upgrade-vX.Y.Z`. Do not continue unless the backup checksum passes and the manifest shows the old pins. Write the backup file name down in the maintenance log (section 9).
4. `git fetch && git checkout vX.Y.Z`, pull the pinned image, `make up`.
5. Verify: the running versions match the pins (`make versions` against the startup log), a test login works, the allowlist is unchanged, no new listeners appear (AT-08 listener check), and with cross-play on a Bedrock login works.
6. Watch logs and tick rate for 30 minutes of play.

### 3.5 Roll back

Roll back when the server fails to start, the world fails to load, a test login fails, tick rate stays well under 20, or a plugin errors on load and cannot be fixed by configuration within the window.

1. `make stop`.
2. `git checkout` the previous tag.
3. Restore the pre-upgrade backup into the data folder.
4. `make up`, then the checks in 3.4 step 5 against the old pins.
5. Record the rollback and the reason. Play since the upgrade is lost; tell the players.

Keep the pre-upgrade backup until the next upgrade's pre-upgrade backup exists and has passed a restore test.

## 4. Backups: retention and restore drills

The backup tooling arrives in 0.0.3. This section sets the policy it should implement.

### Retention

| Tier | When | Keep | Comment |
|---|---|---|---|
| Scheduled | Every 6 hours while the server runs | 48 (12 days) | From `docs/08-operations.md` |
| Daily | Newest scheduled backup of each day | 14 | |
| Weekly | Newest of each week | 8 | |
| Monthly | Newest of each month | 6 | New: covers damage noticed late, such as griefing found weeks later |
| Pre-upgrade | Before every upgrade | The last 2 upgrades, never pruned automatically | Needed for rollback |
| Before a host move | Final backup on the old host | Until the new host has run for 30 days | 0.1.1 |

- Pruning runs only after a new backup has passed its checksum, and never deletes the last good backup of any tier.
- The backup job fails visibly when the destination is missing, unwritable, or has less free space than three times the size of the last backup.
- Check backup storage monthly. Retention numbers are adjusted by the operator, not by the script.
- An off-device copy (the third copy of the 3-2-1 approach) is optional and is decision 2 below. It must be encrypted, and it never contains the Floodgate key.

### Restore drills

| Drill | When | What passes |
|---|---|---|
| Isolated restore (AT-11) | Monthly | `make restore-test` with the newest scheduled backup loads in a temporary instance with no published ports; checksum and manifest match. |
| Cross-Mac restore (AT-14 style) | Quarterly, and before any host move | The newest host backup restores on the development Mac from a fresh clone, loopback only. The copy is deleted afterwards and never played. |
| Rollback rehearsal | Every upgrade (section 3.2) | The pre-upgrade backup plus the previous tag starts cleanly. |
| Floodgate key recovery (from 0.2.0) | Every 6 months | The operator can find the separately stored key and restore it into a test instance. |

A failed drill is treated as an incident: stop pruning, keep every existing backup, and fix the cause before the next scheduled backup.

## 5. Monitoring and health checks

A `scripts/healthcheck.sh` (already listed in `AGENTS.md`'s expected files) exposed as `make health`, plus a scheduled run that notifies only on problems.

| Check | Healthy | Source |
|---|---|---|
| Container running and healthy | `running`, health `healthy` | `docker compose ps`; the itzg image has a built-in health check |
| Running versions match the pins | Match | Startup log against `config/versions.env` |
| Tick rate | Close to 20 over 5 minutes; warn below 18, alert below 15 | Paper `tps` through RCON inside the container |
| Heap and Mac memory | Heap below 90 % of the limit; macOS memory pressure not red | RCON or JVM output; `memory_pressure` on the Mac |
| Disk free | Data disk: at least 20 GB (plan starting point); backup destination: at least 3 times the last backup | `df` |
| Newest backup age | Under 7 hours while running | Backup destination |
| Last backup result | Success, checksum passed | Backup log |
| Listeners | Only the documented ports on the documented address | `lsof -nP -iTCP -sTCP:LISTEN` and UDP equivalent (AT-08) |
| Login failures | No repeated failed or non-allowlisted login attempts | Paper log |
| Unexpected restarts | None since the last check | Container start time |

**Where it runs.** A user LaunchAgent on the host runs `make health` every 15 minutes and shows a macOS notification on a failure (decision 3 covers phone alerts). A LaunchAgent runs only while the operator is signed in, which is the same condition as Docker Desktop, so it does not cover the "waiting at the FileVault screen" state. For that, the operator relies on seeing the host as offline in the Tailscale admin console or app (from 0.3.0), or on a phone alert from decision 3.

**After a power outage or crash:** unlock the Mac, wait for Docker Desktop, run `make health`, and check the shutdown and startup lines in the log for an unclean stop. If the world did not save cleanly, compare with the newest backup before letting players back in.

## 6. Log handling

- **Paper logs** stay in the data folder (`logs/`). Paper compresses each day's log. Keep 30 days; a monthly job deletes older files.
- **Docker logs**: set the `json-file` driver with `max-size: 10m` and `max-file: 5` in `compose.yaml`, so container output cannot fill the Docker VM disk.
- **Backups** include `latest.log` only, for diagnosing a restore, not the log history.
- **Privacy:** logs contain player names and connection addresses. They stay on the host, are Git-ignored (`*.log`), and are summarized rather than pasted when shared with an agent or another person.
- **Incidents:** copy the relevant logs out of the data folder before any restore, as step 3 of the incident response in `docs/07-security.md` requires.

## 7. Security updates

- **Sources to watch:** Paper announcements and its build API, the GeyserMC releases page, the `itzg/minecraft-server` releases, Docker Desktop release notes, Apple security releases, and Tailscale security bulletins.
- **Response times:** a security fix that affects the running server or Mac is applied within 3 days for server components and 7 days for macOS (48 hours if exploited in the wild). Everything else waits for the monthly window.
- **If a fix cannot be applied in time** (for example Paper has not released a build for a new Minecraft version): stop the server, or limit play to the home network by turning off the Tailscale grant, until it can.
- **Monthly:** confirm FileVault is on, the macOS firewall is on, `online-mode=true`, the allowlist is enforced, RCON is not published, and `git status` shows no secrets (AT-13).
- **Floodgate key:** rotate it if it may have been exposed. Check the Floodgate documentation for the current rotation steps first, store the new key separately as in 0.0.3, and run a Bedrock login test afterwards.

## 8. Tailscale and allowlist upkeep

| Task | When |
|---|---|
| Add a player: Tailscale invite or share, allowlist entry, test join | On request, together |
| Remove a player: remove the allowlist entry and their Tailscale access the same day; check the ban list | On request |
| Review tailnet devices and users; remove unknown or unused devices | Monthly |
| Review the allowlist and the operator (`op`) list; remove players inactive for 90 days after asking them | Monthly for `op`, quarterly for the allowlist |
| Check the host's Tailscale node: tagged, online, key expiry state as intended | Monthly |
| Run AT-06 and AT-07 policy tests | After any change to the tailnet policy, grants, or ACLs; and quarterly |
| Confirm the identity provider used for Tailscale still enforces MFA | Quarterly |
| On a host move: move the tag or alias, re-run AT-06, AT-07, AT-08 | Each move (from 0.3.0) |

## 9. Recurring checklist

Keep a short maintenance log (decision 1 proposes where): date, what was done, backup file names used, and results. It must not name the host Mac or contain addresses, keys, or player data.

### Weekly (about 10 minutes)

- [ ] `make health` is green; no unexpected restarts.
- [ ] The newest scheduled backup is under 7 hours old and passed its checksum.
- [ ] Disk free on the data disk and the backup destination is above the limits.
- [ ] Scan the week's log for failed or non-allowlisted logins and lag warnings.
- [ ] Check for new Paper, Geyser, Floodgate, image, plugin, Docker Desktop, and macOS releases. Note any security fix and act within the response times in section 7.

### Monthly (about 45 minutes, in a planned window)

- [ ] Everything in the weekly list.
- [ ] Isolated restore drill (AT-11) with the newest backup.
- [ ] Apply pending Paper build, image, plugin, Docker Desktop, and macOS security updates (each pin change as a patch release, section 3).
- [ ] Review backup storage use and confirm retention pruned as expected.
- [ ] Delete Paper logs older than 30 days.
- [ ] Security checks in section 7.
- [ ] Review tailnet devices and users, the operator list, and the host node.
- [ ] After any reboot: unlock, confirm the server returned on its own, re-check the `pmset` and Docker Desktop start-at-sign-in settings with `make preflight`.

### Quarterly

- [ ] Cross-Mac restore drill on the development Mac.
- [ ] AT-06 and AT-07 policy tests; confirm MFA.
- [ ] Allowlist review.
- [ ] Check world size growth and adjust heap, storage, or retention if needed.
- [ ] Re-read this plan and update anything that has drifted.

### Every upgrade

- [ ] Release notes read; compatibility checked (section 3.1).
- [ ] Rehearsal and rollback rehearsal passed on the development Mac (3.2).
- [ ] Release PR approved and tagged (3.3).
- [ ] Players told; clean stop; `pre-upgrade` backup verified and logged (3.4).
- [ ] Versions, logins, allowlist, listeners verified; 30 minutes watched.
- [ ] Rollback decision made within the window (3.5).

### After a power outage or crash

- [ ] Unlock FileVault and sign in.
- [ ] Docker Desktop and the server came back without commands.
- [ ] `make health` green; the log shows how the server stopped.
- [ ] A new backup completes before the next play session.

## 10. Where this fits in the release plan

**Proposal: no separate maintenance release. Build each piece in the release that introduces what it maintains, and collect the procedures in a new `docs/10-maintenance.md`.** A separate release at the end would leave months of hosting without the tools, and most items depend on features that arrive in specific releases anyway.

| Release | Adds to maintenance |
|---|---|
| **0.0.2** | Docker log rotation in `compose.yaml`; the after-outage checklist in docs; preflight re-run after reboots. |
| **0.0.3** | Retention tiers (section 4), pre-upgrade backup label, `make restore-test`, the rollback procedure (3.5), disk and destination checks. This is where most of the plan lands. |
| **0.1.0** | `scripts/healthcheck.sh` and `make health`, the scheduled LaunchAgent with local notifications, allowlist and `op` procedures, `docs/10-maintenance.md` with the weekly and monthly checklists. |
| **0.1.1** | The move to another Mac (AT-14) and its checklist; move-related retention. |
| **0.2.0** | Geyser and Floodgate upgrade procedure, Bedrock auto-update response, Floodgate key recovery drill, Bedrock checks in `make health`. |
| **0.3.0** | Tailscale upkeep (section 8), quarterly policy tests, the offline-host signal through Tailscale. |
| **After 0.3.0** | The first real Minecraft upgrade (likely 26.4) runs as a patch release using section 3 end to end; it is the proof that the process works. |

Each listed item becomes part of that release's scope and checks only after the operator accepts this proposal and the release plan is updated.

## 11. Decisions needed

Three decisions, so per `AGENTS.md` they would be asked one at a time in chat.

1. **Where the procedures and log live.** (Recommended) Procedures in `docs/10-maintenance.md`, folded into releases as in section 10, and the maintenance log in a Git-ignored `runtime/maintenance-log.md` so routine entries never need a commit. Alternative: a tracked `ai/status/maintenance-log.md`, which keeps history in Git but needs a commit for every weekly check.
2. **Off-device backup copy.** (Recommended) Add an encrypted off-device copy, at least weekly, from 0.0.3. Alternatives: defer it to after 0.3.0, or skip it and rely on the external drive or NAS only, which accepts losing the world if the house loses both the Mac and the backup disk.
3. **Phone alerts.** (Recommended) macOS notifications only to start, and rely on the Tailscale app to see the host offline. Alternative: a push service for failures, which adds an account and an outbound call from the host.
