# 10. Maintenance

What to check, and when, to keep the server healthy. This page covers only what exists in release 0.1.1: one Mac at a time runs the world, Java Edition, and players on that Mac. Later releases add their own checks for cross-play and Tailscale. The commands are explained in [Operations](08-operations.md).

## Before play

- [ ] `make health` shows no `FAIL`. Read any `WARN`.
- [ ] The newest backup is recent. If not, run `make backup`.

## Every week

About 10 minutes.

- [ ] Run `make health`. There are no failures and no unexpected restarts.
- [ ] Run `make backup-schedule-status`. The schedule is installed and its last result is `OK`, or `skipped` because the server was stopped.
- [ ] Run `make backups`. The newest backup is from the last time the server ran, and its checksum is good.
- [ ] Run `make players`. You know every name on the allowlist and every operator.
- [ ] Look through `make logs` for refused logins you do not recognize and for "Can't keep up" lines, which mean the server is slow.
- [ ] Look for new versions of Paper, the container image, Docker Desktop, and macOS, and note any security fix. Do not change a pin by hand; see [Updates](#updates).

## Every month

About 30 minutes. Choose a time when nobody is playing and you can stay at the Mac.

- [ ] Do the weekly list.
- [ ] Run `make restore-test`. It loads the newest backup in a separate temporary server and does not touch your world.
- [ ] Check the size of the backup folder. Delete old `pre-upgrade` backups, but keep those of the last two upgrades.
- [ ] Delete `.before-restore-` and `.before-move-` folders you are sure you no longer need. They hold secrets, so do not share or keep them elsewhere.
- [ ] Remove players who no longer play with `make player-remove NAME=<name>`, and operator rights nobody needs with `make op-remove NAME=<name>`.
- [ ] Install macOS and Docker Desktop updates. Run `make backup` and `make stop` first, and `make up` and `make health` afterwards.
- [ ] Run `make preflight`. It checks the power, firewall, and Docker settings, free space, and your `.env` again, because an update can change them.
- [ ] Run `fdesetup status`. FileVault is on.
- [ ] Run `git status`. It should list no `.env`, world, backup, or player file.

## After a power outage or crash

- [ ] Unlock the Mac and wait for Docker Desktop. See [Recovery after a power outage or crash](08-operations.md#recovery-after-a-power-outage-or-crash).
- [ ] Run `make health`.
- [ ] Join and look at the places you built last.
- [ ] Run `make backup` before you play on. If the world looks damaged, do not: follow [Recover from a backup](08-operations.md#recover-from-a-backup).

## After a restore

- [ ] Run `make players`. The restore also brought back the allowlist and operators of that time. Remove anyone who should no longer have access.
- [ ] Run `make health`, then join and check the world.

## Moving to another Mac

The commands are in [Move to another Mac](08-operations.md#move-to-another-mac).

- [ ] The new Mac has the same release, its own `.env` and profile, and passes `make preflight`.
- [ ] The old Mac has run `make world-claim`, and you noted a sign's coordinates and words.
- [ ] `make move-prepare` (new), `make move-out` (old), `make move-in` (new), `make up` (new).
- [ ] Join once, find the sign, run `make players` and `make health`.
- [ ] Remote Login on the old Mac is off again.
- [ ] `make backup` and `make backup-schedule` on the new Mac.
- [ ] `make up` on the old Mac refuses.
- [ ] Delete the copies of the move files. Delete the `.moved-` folder later, when you are sure. Leave the small marker file in the place of the old data folder.

## Updates

The Minecraft, Paper, Java, and image versions are pinned as one tested set in `config/versions.env`. Changing any of them is a release of this repository, not a maintenance task. Wait for that release, then follow [Back up before every upgrade](08-operations.md#back-up-before-every-upgrade).

A new Minecraft release does not break the server. Players keep a game installation of the server's version; see [Install the matching version](05-player-clients.md#install-the-matching-version).

## Not covered yet

- A health check that runs by itself and notifies you: 0.2.0.
- Home network, iPhone, and iPad checks: 0.2.0. Tailscale checks: 0.3.0.
- An encrypted backup copy away from home: after 0.3.0. Until then, a loss of both the Mac and the backup disk loses the world.
