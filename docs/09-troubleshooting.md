# 9. Troubleshooting

## Diagnostic order

```mermaid
flowchart TD
    A[Cannot join] --> B{Server container healthy?}
    B -- No --> C[Inspect logs and startup configuration]
    B -- Yes --> D{Can host connect locally?}
    D -- No --> E[Check server port, version, auth, whitelist]
    D -- Yes --> F{Can another LAN device connect?}
    F -- No --> G[Check Mac firewall and Docker binding]
    F -- Yes --> H{Remote only failing?}
    H -- Yes --> I[Check Tailscale status, policy, route, client]
    H -- No --> J{Bedrock only failing?}
    J -- Yes --> K[Check Geyser, Floodgate, UDP 19132, versions]
```

## Common symptoms

### `make up` refuses to start

The message names the cause. The common ones:

- **`.env` not found in the settings folder:** run `make settings` on a new setup, or `make settings-migrate` when you come from 0.0.3 or older. If you use `MC_CONFIG_DIR`, check that it is set in this shell. See [Your settings folder](08-operations.md#your-settings-folder).
- **Data folder missing or unreadable:** check `MC_DATA_DIR` in `.env` and that the drive is mounted. Run `make inspect` for a read-only report. Do not run `make data-init` unless you want a new world.
- **No saved world in the folder:** the folder exists but `<folder>/world/level.dat` does not. Point `MC_DATA_DIR` at the right folder, or run `make data-init` for a first run.
- **Override in play:** remove `compose.override.yaml`, unset `COMPOSE_FILE`, or remove the pin variable from `.env` or your shell.
- **Unexpected port or image:** the container would publish something other than TCP 25565 on the bind address, or not match the pins. Compare `compose.minecraft.yaml` and `config/versions.env` with what you changed.
- **Online mode or allowlist off:** the server would let in people who are not approved. Compare `compose.minecraft.yaml` with Git and undo the change. Do not work around the refusal.
- **EULA:** set `MINECRAFT_EULA=TRUE` in `.env` yourself after reading https://www.minecraft.net/eula.
- **Not healthy in time:** run `make logs`. A first start after a pin change can take longer.

### `make up` says this Mac may not run the world

The record of this Mac does not allow a start ([which Mac may run the world](08-operations.md#which-mac-may-run-the-world)). Run `make move-status`: it shows the state and the next command. `make data-init` and `make restore` can refuse for the same reason. Never edit or delete the `world-state` file, and never start the server with your own Docker commands to get around it: that can leave you with two worlds that cannot be merged.

| State or message | Cause | Fix |
|---|---|---|
| No record | Upgraded from 0.1.0, or the record is gone | If this Mac has your world and no other Mac runs it: `make world-claim`. If that refuses because your backups name a world, the record was lost: see below. For a new setup: `make data-init` |
| `creating` | `make data-init` did not finish | Run `make data-init` again |
| `setup-incomplete` | A move to this Mac is not finished | Run the same `make move-in` command again, or give up with `make move-abort` |
| `placing` | The move stopped at its last step, while the world was being put in place | Run the same `make move-in` command again. It can no longer be given up |
| `retired` | A move away from this Mac stopped part way | Run `make move-out` again, or `make move-cancel` |
| `handed-off` | The world is on another Mac | Play there. To bring it back, [move back](08-operations.md#move-back) |
| `aborted` | This Mac gave up a move | Start again with `make move-prepare` |
| Written on another Mac | The settings folder was copied, or the whole disk was | If the world should move here, follow [Move to another Mac](08-operations.md#move-to-another-mac) |
| Written for another settings folder | The settings folder is a copy, or was moved or renamed | See [A copied settings folder](#a-copied-settings-folder) |
| The world that was here moved to another Mac | The marker file of a move is in the place of the data folder, but the record is from before the move, for example from Time Machine | To bring the world back, [move back](08-operations.md#move-back). Only if the other Mac is lost: `make world-recover BACKUP=<file>` |
| Damaged or unreadable | The file is cut off, changed, or not readable | Check that your user can read it. If it is damaged and no other Mac will run this world, `make world-recover` repairs it: see below |

**The other Mac is lost or broken, or this Mac's record is lost or damaged:** follow [If a Mac is lost or broken](08-operations.md#if-a-mac-is-lost-or-broken). Use `make world-recover` only for these cases, never to retry or cancel a move. It refuses for `active`, `placing`, `retired`, and `creating`, because another command is the right one there.

### A copied settings folder

The record belongs to one Mac and one settings folder. Otherwise a copy of the folder could still open the world after it has moved away.

- **You moved or renamed the folder, or your home folder:** move it back, or point `MC_CONFIG_DIR` at the old path. If that is not possible and no other folder or Mac uses this world, `make world-recover` writes the record again.
- **You copied it to run a separate world:** use a new, empty settings folder instead: [A development world after a move](08-operations.md#a-development-world-after-a-move).

### "Another command is working with the world of this Mac"

A move, a restore, or a start is running in another Terminal window. Wait for it, or stop it there with Control-C. The message names its process number. If no such window is open, a command may still be finishing in the background; try again after a minute.

### "The data folder path is a file, not a folder"

- **Release 0.1.0 or older:** the world of this Mac moved to another one, and that file stops the older release. Use release 0.1.1 or later here.
- **Release 0.1.1 or later:** the file is not the marker of a move, or it is damaged. Check `MC_DATA_DIR`. If the path is right, move the file aside, then run the command again.

### `make data-init` refuses

- **This Mac already has a world, but the folder holds none:** check `MC_DATA_DIR` and that the drive is mounted, or put the world back with `make restore BACKUP=<file>`.
- **A move is on this Mac:** finish or cancel the move. For a separate world, use [another settings folder](08-operations.md#a-development-world-after-a-move).

### `make move-in` fails

The message names the failed step. Play stays blocked, and running the command again is safe.

- **Cannot reach the old Mac:** both Macs are on the same network, the old Mac is awake, and Remote Login is on. Check the name after the `@`.
- **Wrong password:** use the password of that user on the old Mac. Check that the user is allowed under Remote Login.
- **Different fingerprint:** do not type the password. Check the name after the `@` and compare again with what `make move-out` printed.
- **A file is missing:** all three move files must be together. Check that `make move-out` finished on the old Mac.
- **Checksum does not match:** the copy is damaged or cut off. Copy the files again from the old Mac.
- **Preflight fails:** fix what it reports, then run `make move-in` again.
- **Sign, versions, or players do not match:** check the coordinates and words you gave `make move-out`, and that both Macs have the same release checked out.

### `make move-cancel` asks for a release file

The old Mac has already written the handoff file. Run `make move-abort` on the new Mac and bring its release file over. If `make move-status` on the new Mac shows `placing`, it cannot be given up: run `make move-in` there again to finish the move. See [Cancel a move](08-operations.md#cancel-a-move).

### Server did not come back after a power outage

The Mac waits at the unlock screen until you sign in. Sign in, give Docker Desktop a minute or two, then run `make inspect`. See [Recovery after a power outage or crash](08-operations.md#recovery-after-a-power-outage-or-crash).

### `make backup` fails

The message names the reason, and earlier backups are untouched. The folder is `MC_BACKUP_DIR` in `.env`. Fix the cause, then run `make preflight` and `make backup`.

- **Not set:** set `MC_BACKUP_DIR` in `.env`. See [Choose where backups go](08-operations.md#choose-where-backups-go).
- **Folder missing:** check the path for a typing mistake. If it is right, create the folder with `mkdir -p <folder>`.
- **Drive or NAS not mounted:** connect the drive, or open the NAS share in Finder, and check that it appears in `/Volumes`. Do not create the missing folder under `/Volumes` yourself: the backups would go to the Mac's own disk. If macOS mounted the drive under another name, such as `<drive> 1`, eject it, remove the empty leftover folder, and connect it again.
- **Not writable:** check the permissions in Finder (Get Info). macOS can only read a drive formatted as NTFS.
- **Not enough space:** the folder needs at least three times the size of the last backup. Delete old `pre-upgrade` backups you no longer need, but keep those of the last two upgrades, or choose a larger disk. The Mac's own disk also needs room for a temporary copy of the world.
- **Same disk as the world:** a warning on a development Mac and a failure on a host Mac. Use an external drive or NAS on a host.

If a backup was interrupted, for example by a forced quit or a crash of the Mac while the server kept running, make sure the server is saving again:

```bash
docker exec minecraft-mac-server-minecraft-1 rcon-cli save-on
```

### A scheduled backup failed

A macOS notification reports it. The server keeps running, but there is no new backup.

1. Read the end of the log: `tail -n 50 runtime/logs/backup.log`.
2. Fix the cause with the list above.
3. Run `make backup` yourself to confirm the fix. The next scheduled run then works without another step.

### Scheduled backups do not appear

- The schedule runs only while you are signed in and the server is running. A stopped server gets no scheduled backup.
- Check the date of the last entry in `runtime/logs/backup.log`, then run `make backup-schedule` again to reinstall it.
- If you moved or renamed the repository folder, run `make backup-schedule` again from the new place.
- `make backup-schedule-status` shows whether the schedule is installed, loaded, and for which folder.
- Notifications can be hidden by a Focus mode or in System Settings, Notifications. Check `make backups` regularly instead of relying on them alone.

### `make restore` refuses

- **A move is open:** finish or cancel it first. `make move-status` shows the next command.
- **The backup is of another world:** only backups of this Mac's own world are accepted. To bring a world from another Mac, [move it](08-operations.md#move-to-another-mac).
- **The server is running:** run `make stop`, then try again.
- **The checksum does not match, or its file is missing:** the copy is damaged or incomplete. Copy both files again from the original, or choose another backup. Do not unpack it by hand.

### Cannot join from this Mac

Run `make health` first. If it reports a failure, fix that before changing anything in the game. Then find the message the game shows. The exact words can differ between versions.

| The game says | Cause | Section |
|---|---|---|
| Connection refused, or "Can't connect to server" | The server is not running, or the address is wrong | [Connection refused](#connection-refused) |
| Incompatible or outdated client, or outdated server | The game is not version 26.3 | [Version mismatch](#version-mismatch) |
| Not whitelisted | The account is not on the allowlist | [Not whitelisted](#not-whitelisted) |
| Invalid session, failed to verify username, or authentication servers are down | Minecraft could not confirm the account | [Session and sign-in errors](#session-and-sign-in-errors) |

### Connection refused

The address is reachable but nothing is listening there.

- Run `make inspect`. If the server is stopped, run `make up` and wait for "ready". A server that is still starting also refuses connections.
- In the game, check that the server address is `localhost`, with no port or with `:25565`. If `localhost` does not work, try `127.0.0.1`.
- **From another device, this is correct in 0.1.0.** The server listens only on the Mac it runs on. Do not change `MC_BIND_ADDRESS`, the firewall, or the router to get around it. Home network play comes in 0.2.0.

### Timeout

Traffic is being dropped or routed incorrectly. From another device this is also expected in 0.1.0, as above. In later releases, check the selected address, macOS firewall, Tailscale connectivity/policy, and UDP versus TCP.

### Not whitelisted

The account is genuine, but it is not on the server's allowlist.

1. Run `make players` and compare the name with the one the launcher shows, letter by letter.
2. Add the account with `make player-add NAME=<name>`, then join again. No restart is needed.

If the player was on the list before, a restored backup may have brought back an older list. Do not turn the allowlist off to let someone in.

### `make player-add` fails

- **Server stopped:** run `make up`, wait for "ready", then try again.
- **Name refused:** a Java name has 3 to 16 letters, digits, or underscores, with no spaces. An email address or Xbox gamertag is not a Java name.
- **Account not found:** check the spelling with the player. The server asks Mojang for the account, so this also fails when the Mac is offline or Mojang's service is down.

### Version mismatch

The game and the server must be the same Minecraft version. The server's version is `MINECRAFT_VERSION` in the output of `make versions`.

- **The game is newer than the server.** This is the usual case, because "Latest release" in the launcher moves on by itself. Play with a 26.3 installation. See [Install the matching version](05-player-clients.md#install-the-matching-version).
- **The game is older than the server.** Edit the installation in the launcher and choose the server's version.

Do not change the server's version to match the game. A server upgrade is a release of its own, with a backup first, because a world opened in a newer version cannot go back.

### Session and sign-in errors

Messages such as "Invalid session", "Failed to verify username", or "Authentication servers are down" mean that Minecraft's account service did not confirm the player.

1. Quit the game and the launcher completely, open the launcher again, and start the game from it.
2. If that does not help, sign out in the launcher and sign in again.
3. Check that the Mac is online and its clock is right (System Settings, General, Date & Time).
4. If it affects everyone, Minecraft's service may be down. Wait and try again later.

**Never set `online-mode=false` to fix this.** It turns off the account check, so anyone who can reach the server could join under any name on the allowlist, including an operator's. The start gate refuses a server with online mode off.

### Java works, iPad fails

Verify:

- Geyser loaded successfully.
- Floodgate loaded if Bedrock-only login is intended.
- UDP 19132 is published and allowed.
- The iPad is using the Bedrock server address and correct port.
- The Geyser build supports the pinned server/client versions.

### Remote Tailscale works for ping but not Minecraft

- Tailscale policy may allow ICMP but not TCP 25565 or UDP 19132.
- Docker may be bound to a different interface.
- macOS firewall may deny Docker backend traffic.
- Minecraft whitelist or account authentication may be the actual failure.

### Server lags during exploration

New chunk generation is CPU and storage intensive. Reduce view/simulation distance, pre-generate a bounded world if appropriate, limit concurrent exploration, and inspect plugins before adding memory.

## Evidence bundle for support

Collect without exposing secrets:

- Mac model, RAM, and macOS version.
- Docker Desktop version.
- Pinned Minecraft/Paper/Geyser/Floodgate versions.
- `make health` and `make inspect` output, and the `make preflight` report. Do not paste `docker compose config`; use `make config`.
- Relevant server log window.
- `docker compose ps` output.
- Listener information.
- Whether the failure occurs on host, LAN, or Tailscale.
- Client edition, platform, and version.
