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
