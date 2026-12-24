# 8. Operations, Backups, and Maintenance

## Routine commands

Run every command from the repository root. The last column is the release that adds the command.

| Command | What it does | Since |
|---|---|---|
| `make settings` | Shows your settings folder and creates a missing `.env` in it. Never overwrites a file | 0.1.0 |
| `make settings-migrate` | Copies the settings an older release kept in the checkout. `DRY_RUN=1` only shows it | 0.1.0 |
| `make preflight` | Checks whether this Mac is ready. Read-only | 0.0.1 |
| `make config` | Validates the Compose configuration without starting anything | 0.0.1 |
| `make data-init` | First run only: creates the data folder and a new world, then stops the server | 0.0.2 |
| `make up` | Checks the setup, starts the server, waits until it is healthy, prints "ready" | 0.0.2 |
| `make stop` | Stops the server cleanly and confirms the world was saved | 0.0.2 |
| `make logs` | Follows the server log | 0.0.2 |
| `make inspect` | Read-only report on the data folder, the world, and the server | 0.0.2 |
| `make host-power` | Applies the host power settings on a host Mac | 0.0.2 |
| `make backup` | Takes a consistent backup, verifies it, then prunes old ones. `LABEL=<label>` names it | 0.0.3 |
| `make backups` | Lists the backups with their tier, size, pins, and checksum result. Read-only | 0.0.3 |
| `make backup-verify BACKUP=<file>` | Checks one backup and lists what it holds. Read-only | 0.0.3 |
| `make restore-test` | Loads the newest backup in a separate temporary server. `BACKUP=<file>` picks another | 0.0.3 |
| `make restore BACKUP=<file>` | Puts a backup back as the live world. Keeps the current data folder | 0.0.3 |
| `make backup-schedule`, `make backup-unschedule` | Installs or removes the backup every 6 hours | 0.0.3 |
| `make backup-schedule-status` | Shows whether the schedule is installed and the last scheduled result. Read-only | 0.0.3 |
| `make players` | Lists the allowlist, the operators, and who is online. Read-only | 0.1.0 |
| `make player-add NAME=<name>` | Adds a Java account to the allowlist and confirms it | 0.1.0 |
| `make player-remove NAME=<name>` | Removes an account from the allowlist, with its operator rights | 0.1.0 |
| `make op-add NAME=<name>`, `make op-remove NAME=<name>` | Grants or removes operator rights | 0.1.0 |
| `make health` | Checks the running server, one line per check. Read-only | 0.1.0 |
| `make update` | Upgrade with a backup first | later |

## Your settings folder

Everything that is yours lives outside the repository, so you can fork it or push to it without publishing your settings. The repository holds only examples with placeholders.

| What | Where |
|---|---|
| Machine settings | `~/.config/minecraft-mac-server/.env` (from `.env.example`) |
| Profile of this Mac | `~/.config/minecraft-mac-server/site-profile.md`, with earlier copies in `profile-backups/` |
| Allowlist and operators | The server's data folder (`MC_DATA_DIR`), because the server itself rewrites them ([ADR-012](../DECISIONS.md)) |
| World | The data folder (`MC_DATA_DIR`), which may be any folder on this Mac |

Every `make` command reads this folder. A `.env` in the repository is never read.

To use another folder, set `MC_CONFIG_DIR` to its absolute path in your shell profile, so that every command finds the same one:

```bash
export MC_CONFIG_DIR="$HOME/my-settings/minecraft"
```

After changing it, run `make backup-schedule` again if you use scheduled backups: the schedule remembers the folder it was installed with.

If you keep `~/.config` in a Git repository of your own, leave `minecraft-mac-server/` out of it, or keep that repository private.

### Move settings from 0.0.3 or older

Older releases kept `.env` and `config/site-profile.md` in the checkout. Nothing is moved by itself: `make up` stops and tells you to do this. See what would be copied, then copy it:

```bash
make settings-migrate DRY_RUN=1
```

```bash
make settings-migrate
```

It never overwrites a file, and it leaves the old files in place. A `./` folder in `MC_DATA_DIR` or `MC_BACKUP_DIR` is written as the full path of the same folder, so no world or backup moves. Run `make preflight` afterwards. Scheduled backups fail, with a notification, from the update to 0.1.0 until you have done this. Delete the old files yourself when every checkout is on 0.1.0 or later.

## From a fresh clone to the first join

Do these steps in order on a new Mac. To bring an existing world, stop after step 6 and follow [Recover from a backup](#recover-from-a-backup) instead of creating a new world. Keep any other server that runs that world stopped.

1. Install [Docker Desktop](https://www.docker.com/products/docker-desktop/) and start it. In its Settings, under Resources, set the memory limit you will record as `DOCKER_VM_MEMORY` (8 GB is the starting value).
2. Clone the repository and open its folder:

   ```bash
   git clone <repository-url> minecraft-mac-server
   ```

   ```bash
   cd minecraft-mac-server
   ```

3. Create your settings file. It goes in your own settings folder, outside the repository; see [Your settings folder](#your-settings-folder):

   ```bash
   make settings
   ```

4. Edit `~/.config/minecraft-mac-server/.env`. Each setting is explained in the file. Keep `MC_BIND_ADDRESS=127.0.0.1`. Set `MC_BACKUP_DIR` and create that folder; see [Choose where backups go](#choose-where-backups-go). Read the [Minecraft EULA](https://www.minecraft.net/eula) and set `MINECRAFT_EULA=TRUE` only if you accept it.
5. Create the profile of this Mac, then enter `development` or `host` in its "Mac role" row, in `~/.config/minecraft-mac-server/site-profile.md`:

   ```bash
   make profile
   ```

6. Check the Mac and the settings, and fix every failure it reports:

   ```bash
   make preflight
   ```

7. Create the world, once. See [First run](#first-run) for what this does:

   ```bash
   make data-init
   ```

8. Start the server and wait for "ready":

   ```bash
   make up
   ```

9. Add your own Java account to the allowlist. Nobody can join before this step, not even you:

   ```bash
   make player-add NAME=<your-java-name>
   ```

10. Check the server:

    ```bash
    make health
    ```

11. Join from the game on this Mac. See [Join from Java Edition on this Mac](05-player-clients.md#join-from-java-edition-on-this-mac).
12. Take a first backup, then turn on the [scheduled backups](#scheduled-backups):

    ```bash
    make backup
    ```

## First run

Do this once per Mac, and only on a Mac that has no world yet.

1. Read the Minecraft EULA at https://www.minecraft.net/eula. If you accept it, set `MINECRAFT_EULA=TRUE` in `.env` yourself. Nothing in this repository sets it for you.
2. Run `make preflight` and fix every failure it reports.
3. Run `make data-init`. It creates the folder named by `MC_DATA_DIR` if needed, starts Paper through the same checks as `make up`, waits for the world to be saved, and stops the server. Expect the first run to take a few minutes while Paper generates the world.
4. Run `make up` and wait for "ready".

`make data-init` never overwrites a world. If the folder already holds the saved world (`<MC_DATA_DIR>/world/level.dat`), it does nothing. If the folder holds other files but no world, it refuses, because the image changes the owner of every file in the folder it mounts. Check the path in `.env`, or move the files away.

## Start, stop, logs, and inspect

### Start

```bash
make up
```

`make up` starts only when the saved world is present. It refuses, and prints the path and the fix, when the folder is missing or unreadable (for example an unplugged drive) or holds no world. This is deliberate: a wrong path must never become a new, empty world that players then build in. Run `make data-init` only when you really want a new world.

Before it starts anything, `make up` runs the start gate (see [Docker deployment](06-docker-deployment.md#start-gate)). A refusal names the problem. Fix it and run `make up` again.

### Knowing the server is ready

`make up` waits for the container health check and then prints "ready" with the Java, Minecraft, and Paper versions that are running. Until that line appears, the server is still starting and players cannot join. To watch it yourself, run `make logs` and look for the line `Done (...)! For help, type "help"`.

### Stop

```bash
make stop
```

The image sends `stop` to the server, and Paper saves the world before it exits. `make stop` then reads the log lines of this stop only and confirms the world-save lines. Never use `docker kill` or force-quit Docker Desktop while the server runs. See [Graceful shutdown](#graceful-shutdown).

### Logs

```bash
make logs
```

Follows the server log. Press Control-C to stop following; the server keeps running.

### Inspect

```bash
make inspect
```

Reports the configured data folder and world name, whether the folder is missing or unreadable, whether the saved world is present, and whether the server is running and healthy, and on which address. It changes no file and starts nothing, so it is safe to run at any time, including when `make up` has refused.

## Players and the allowlist

Only accounts on the allowlist can join. The list starts empty. It is kept in the server's data folder, not in `.env` or Git, so every backup includes it ([ADR-012](../DECISIONS.md)).

Changing the list needs a running server. Use the commands below and do not edit `whitelist.json` or `ops.json` by hand.

### See who can join

```bash
make players
```

Lists the allowlist, the operators, and who is online. When the server is stopped, it still shows both lists, without who is online.

### Add a player

Use the player's Minecraft: Java Edition name, not their email address or Xbox gamertag. For yourself, it is the name the launcher shows for your account.

```bash
make player-add NAME=<name>
```

The command adds the account and reads the list back to confirm. It fails when no Java account has that name or when the server is stopped. A Java name has 3 to 16 letters, digits, or underscores. Anything else is refused.

The list stores the account's ID next to the name, so a player who later changes their name stays on the list.

### Remove a player

```bash
make player-remove NAME=<name>
```

The command removes the account and confirms it. It also removes operator rights if the player had them, and disconnects the player if they are online. Run `make players` afterwards if you want to see the result yourself.

Restoring a backup also restores the allowlist and the operators from that time. After `make restore` and `make up`, run `make players` and remove anyone who should no longer have access.

### Operators

Nobody is an operator by default, and you do not need to be one to play. All the commands in this repository work without it. An operator can, from inside the game:

- Change the world, the game mode, and the rules, and give items to anyone.
- Kick and ban players, and change the allowlist.
- Make other players operators.
- Stop the server.

Grant it only to someone you would trust with the whole world, and remove it when it is no longer needed. The player must already be on the allowlist.

```bash
make op-add NAME=<name>
```

```bash
make op-remove NAME=<name>
```

`make op-remove` keeps the player on the allowlist.

## Check the server's health

```bash
make health
```

Prints one line per check with `PASS`, `WARN`, or `FAIL`. It changes nothing, so run it at any time, for example before play. It exits with an error if any check fails.

| Check | What a problem means |
|---|---|
| Container running and healthy | The server is stopped, still starting, or stuck. Run `make up`, or read `make logs` |
| Running versions match the pins | The server is not the tested set of versions |
| Ports | The game port must be published on `127.0.0.1` only, and RCON (25575) not at all. On a failure, run `make stop` first, then find the cause |
| Online mode and allowlist | One of them is off, so the wrong people could join. Run `make stop` first, then find the cause |
| Tick rate | 20 is normal. Below 18 is a warning and below 15 a failure: the server is too slow |
| Free disk space | The disk is filling up |
| Newest backup: age and checksum | With the schedule installed, more than 7 hours old is a warning |
| Last scheduled backup | The last run failed. See [A scheduled backup failed](09-troubleshooting.md#a-scheduled-backup-failed) |
| Unexpected restarts | The server crashed and came back. Read `make logs` |

In 0.1.0 nothing runs this check for you ([ADR-011](../DECISIONS.md)). A scheduled run with notifications comes in 0.2.0. The [maintenance checklists](10-maintenance.md) say when to run it.

## Host power settings

A Mac that hosts the server must not sleep and must restart by itself after a power failure. Preflight reports both settings on every Mac. On a Mac the profile marks as `host`, wrong settings fail preflight. On a development Mac they are only a warning.

To apply them on a host Mac:

```bash
make host-power DRY_RUN=1
make host-power
```

The dry run shows the current and the new settings and changes nothing. The second command runs `sudo pmset -c sleep 0` and `sudo pmset -c autorestart 1`, so it asks for your password, then reads the settings back. It changes only the settings used on AC power, and it refuses to run on a Mac that is not marked as a host. To check by hand: `pmset -g custom` shows `sleep` and `autorestart` under "AC Power".

Also set Docker Desktop to start at sign-in (Settings, General, "Start Docker Desktop when you sign in to your computer"). Preflight reports it.

## Recovery after a power outage or crash

The Mac keeps FileVault on and does not sign in by itself ([ADR-006](../DECISIONS.md)). After a power outage, a crash, or a restart, the server stays down until you unlock the Mac.

1. Power returns. With `autorestart` on, the Mac starts by itself and waits at the unlock screen.
2. Unlock the Mac: type the password and sign in.
3. Docker Desktop starts at sign-in, and the container comes back by itself because the server uses `restart: unless-stopped`. Type nothing else.
4. After a minute or two, run `make inspect`. It should show the world present and the server running and healthy. Run `make logs` if it does not. Then run `make health`.

What to check afterwards:

- Paper may log that the server did not stop cleanly. Players may lose the last minutes of building. This is expected after a power cut.
- If the server does not come back, make sure Docker Desktop is running, then run `make up`. If `make up` refuses, read its message before changing anything.
- If the world looks damaged, run `make stop` and do not start the server again. Follow [Recover from a backup](#recover-from-a-backup), which keeps the damaged folder.

A server you stopped with `make stop` stays stopped after a restart, because `restart: unless-stopped` honors an explicit stop. Run `make up` to start it again.

## Backup strategy

Aim for three copies of the world:

- **Live data** on the Mac's SSD (`MC_DATA_DIR`).
- **Versioned backups** on a separate disk or NAS (`MC_BACKUP_DIR`).
- **An encrypted off-device copy.** This is not built yet and is deferred to after 0.3.0 ([ADR-010](../DECISIONS.md)). Until then, losing both the Mac and the backup disk loses the world.

A backup is not proven until it has been restored, so run `make restore-test` every month and before you rely on a backup.

## Choose where backups go

The backup folder is a setting. Change it at any time in the `.env` of [your settings folder](#your-settings-folder):

```text
MC_BACKUP_DIR=./runtime/backups
```

| Mac | Use | Why |
|---|---|---|
| Development Mac | `./runtime/backups`, a temporary choice | No extra disk needed, and Git ignores it. It is on the same disk as the world, so preflight warns |
| Host Mac | A folder on an external drive or NAS, such as `/Volumes/<drive>/minecraft-backups` | A failure of the Mac's own disk must not take the backups too. Preflight fails if the folder is on the same disk as the world |

Rules for the folder:

- It must exist before the first backup. Create it yourself, for example with `mkdir -p ./runtime/backups`.
- A relative path starts with `./` and is relative to the repository root.
- Keep it outside the data folder. Inside the repository, only a folder under `./runtime/` is accepted.
- It needs free space of at least three times the last backup, or three times the world before the first one.

After a change, run `make preflight`, then `make backup`. Existing backups are not moved, and `make backups` lists only the folder that is set now. Copy old backups over yourself, each with its `.sha256` file, if you want to keep them together.

`./runtime/backups` is inside this checkout. Deleting the checkout, or running `git clean` with `-x`, deletes those backups.

## Back up

```bash
make backup
```

The server can keep running. The command checks the backup folder, pauses world saving, flushes the world to disk, copies it to a staging folder on the Mac's disk, and turns saving back on. It then builds the archive from that copy, verifies it, and removes old backups by the [retention](#retention) rules. Players stay connected ([ADR-007](../DECISIONS.md)). Never copy the data folder by hand while the server runs: files change during the copy and the result can be damaged.

Each backup is two files. Keep them together:

```text
mcms-<YYYYMMDD-HHMMSS>-<label>.tar.gz
mcms-<YYYYMMDD-HHMMSS>-<label>.tar.gz.sha256
```

The archive holds the world, the server configuration, the allowlist, operator and ban lists, the plugins, the latest log, and a manifest with the pinned versions and a checksum for every file. It does not hold secrets; see [what backups leave out](07-security.md#what-backups-leave-out).

If anything fails, the command exits with an error and the reason. A file ending in `.partial` is an unfinished backup. Never restore from one.

### List and verify

```bash
make backups
```

```bash
make backup-verify BACKUP=<file>
```

Both are read-only. The first lists every backup. The second checks one backup's checksum and manifest and lists what it holds.

### Prove that a backup works

```bash
make restore-test
```

This unpacks the newest backup into a temporary folder under `tmp/`, starts a separate server there with the pinned versions and no published port, and waits until it is healthy. It reports whether the world loaded and whether the versions match the manifest, then removes the test server and its folder. It never touches the live world. Add `BACKUP=<file>` to test an older backup.

## Scheduled backups

See what would be installed, then install it:

```bash
make backup-schedule DRY_RUN=1
```

```bash
make backup-schedule
```

This installs a LaunchAgent for your Mac user, without `sudo` ([ADR-008](../DECISIONS.md)). Every 6 hours it runs `make backup` with the label `scheduled`, but only when the server is running. It first checks the backup folder the way `make backup` does, and installs nothing if that check fails.

- **Log:** `runtime/logs/backup.log`. Each run ends with one `scheduled backup:` line: `OK`, `skipped` (the server is stopped or still starting, or Docker Desktop is not running), or `FAILED` with the reason.
- **Check it:** `make backup-schedule-status` shows whether it is installed and the last result.
- **Failure:** a macOS notification. See [A scheduled backup failed](09-troubleshooting.md#a-scheduled-backup-failed).
- **Not covered:** nothing runs while you are signed out, for example when the Mac waits at the unlock screen after a power outage.

To remove the schedule and keep the backups, run `make backup-unschedule`.

## Retention

Pruning runs only after a new backup has been verified ([ADR-010](../DECISIONS.md)).

| Tier | What is kept |
|---|---|
| Scheduled | The last 48, which is 12 days at one every 6 hours |
| Daily | The newest of each day, for 14 days |
| Weekly | The newest of each week, for 8 weeks |
| Monthly | The newest of each month, for 6 months |
| `pre-upgrade` | Never pruned automatically |

The newest verified backup of every tier always stays. Delete old `pre-upgrade` backups by hand, and always keep those of the last two upgrades. To keep any other backup for good, copy it and its `.sha256` file to another folder.

## Recover from a backup

Use this when the world is damaged, or to go back to an earlier point. Play since that backup is lost from the live world, so tell the players first.

1. Stop the server:

   ```bash
   make stop
   ```

2. If you suspect an attack, copy the logs out of the data folder first. See [Incident response](07-security.md#incident-response).
3. Choose a backup from before the damage:

   ```bash
   make backups
   ```

4. Prove that it loads:

   ```bash
   make restore-test BACKUP=<file>
   ```

5. Put it back:

   ```bash
   make restore BACKUP=<file>
   ```

   The command refuses while the server runs. It renames the current data folder to `<folder>.before-restore-<time>` and unpacks the backup into a fresh folder. It never deletes the old folder ([ADR-009](../DECISIONS.md)).
6. Start the server:

   ```bash
   make up
   ```

   The first start after a restore takes longer, because the image downloads the server files again. The EULA is not in the backup, so `MINECRAFT_EULA=TRUE` must be set in this Mac's `.env`.
7. Join and check the world, the allowlist, and the operators.

**To undo a restore:** run `make stop`, rename the restored data folder to another name, rename the `.before-restore-<time>` folder back to its original name, and run `make up`.

Each restore leaves a full copy of the old data on the disk. Delete the `.before-restore-` folder by hand once you are sure you do not need it. Do not share it: unlike a backup, it holds secrets.

## Back up before every upgrade

Do this before any change to the server, image, or plugins. A world opened by a newer Minecraft version cannot be opened by the older one, so this backup is the only way back.

1. Tell the players, then run `make stop` and wait for it to confirm the save.
2. Take a labelled backup. Replace `vX.Y.Z` with the release you are upgrading to:

   ```bash
   make backup LABEL=pre-upgrade-vX.Y.Z
   ```

3. Run `make backup-verify BACKUP=<file>` on it. The checksum must pass and the manifest must show the versions you are running now.
4. Run `make restore-test BACKUP=<file>` while the old versions are still checked out.
5. Write down the backup file name and the current release tag. Do not upgrade if any step failed.

After the upgrade, compare the versions that `make up` prints with `make versions`, join once, and check the allowlist.

## Roll back an upgrade

Roll back when the server does not start, the world does not load, players cannot log in, the server stays slow, or a plugin fails and configuration does not fix it. A rollback always needs both the previous release and the `pre-upgrade` backup. Never start the old version on the upgraded world.

1. Run `make stop`.
2. Check out the previous release:

   ```bash
   git checkout <previous-tag>
   ```

3. Put the `pre-upgrade` backup back:

   ```bash
   make restore BACKUP=<file>
   ```

4. Run `make up`, then compare the versions it prints with `make versions`, join once, and check the allowlist.
5. Write down what failed. Play since the upgrade is lost from the live world; tell the players.

`make backup` and `make restore` exist from release 0.0.3, so a rollback goes back to release 0.0.3 or later. Check out the previous release before `make restore`: with the newer pins still in place, `make restore` refuses the older backup.

Keep the `pre-upgrade` backup until the next upgrade has its own and that one has passed `make restore-test`.

## Maintenance checklists

The checks before play, every week, and every month are in [Maintenance](10-maintenance.md).

## Graceful shutdown

Never force-kill the container during normal operation. Allow enough stop grace time for Paper to save the world. Confirm logs show a clean shutdown.
