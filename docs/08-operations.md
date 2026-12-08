# 8. Operations, Backups, and Maintenance

## Routine commands

Run every command from the repository root. Release 0.0.2 adds the six marked 0.0.2; the backup and update commands arrive in later releases.

| Command | What it does | Since |
|---|---|---|
| `make preflight` | Checks whether this Mac is ready. Read-only | 0.0.1 |
| `make config` | Validates the Compose configuration without starting anything | 0.0.1 |
| `make data-init` | First run only: creates the data folder and a new world, then stops the server | 0.0.2 |
| `make up` | Checks the setup, starts the server, waits until it is healthy, prints "ready" | 0.0.2 |
| `make stop` | Stops the server cleanly and confirms the world was saved | 0.0.2 |
| `make logs` | Follows the server log | 0.0.2 |
| `make inspect` | Read-only report on the data folder, the world, and the server | 0.0.2 |
| `make host-power` | Applies the host power settings on a host Mac | 0.0.2 |
| `make backup`, `make restore-test BACKUP=<path>` | Back up and prove a restore | 0.0.3 |
| `make update` | Upgrade with a backup first | later |

## First run

Do this once per Mac, and only on a Mac that has no world yet.

1. Run `make preflight` and fix every failure it reports.
2. Read the Minecraft EULA at https://www.minecraft.net/eula. If you accept it, set `MINECRAFT_EULA=TRUE` in `.env` yourself. Nothing in this repository sets it for you.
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
4. After a minute or two, run `make inspect`. It should show the world present and the server running and healthy. Run `make logs` if it does not.

What to check afterwards:

- Paper may log that the server did not stop cleanly. Players may lose the last minutes of building. This is expected after a power cut.
- If the server does not come back, make sure Docker Desktop is running, then run `make up`. If `make up` refuses, read its message before changing anything.
- If the world looks damaged, stop the server and do not start it again until you have copied the folder aside. Restoring from a backup arrives with release 0.0.3.

A server you stopped with `make stop` stays stopped after a restart, because `restart: unless-stopped` honors an explicit stop. Run `make up` to start it again.

## Backup strategy

Use a 3-2-1-inspired approach:

- Live data on the Mac SSD.
- Local versioned backup on a separate disk or NAS.
- Additional encrypted off-device copy where practical.

A backup is not proven until restored.

## Consistent backups

Minecraft may be writing world files while running. The backup mechanism should use a server-aware save/flush procedure or stop the server cleanly before copying. A simple blind copy of actively changing files can be inconsistent.

## Suggested policy

- Automated backup every 6 hours during active operation.
- Keep 48 hourly/six-hourly recovery points, 14 daily points, and 8 weekly points, adjusted for storage.
- On-demand backup before every update or plugin change.
- Monthly restore test.

## Operational checklist

### Daily or before play

- Server health is green.
- Recent backup succeeded.
- Disk has sufficient free space.
- No unexpected users or authentication failures in logs.

### Weekly

- Review Paper, Geyser, Floodgate, container, and plugin updates.
- Review Tailscale devices and users.
- Check world and backup sizes.
- Restart during a planned window if required.

### Monthly

- Restore the newest backup into a temporary location.
- Verify a test server can load the restored world.
- Review Mac security updates and FileVault status.
- Remove stale whitelist entries and Tailscale devices.

## Monitoring targets

- Process/container running.
- Minecraft query or health-check success.
- Tick performance and lag warnings.
- Heap memory and host memory pressure.
- Disk free space.
- Backup age and backup failure.
- Repeated failed logins.

Avoid building a full Prometheus/Grafana stack in phase one unless the operator wants it. Useful monitoring beats impressive monitoring.

## Graceful shutdown

Never force-kill the container during normal operation. Allow enough stop grace time for Paper to save the world. Confirm logs show a clean shutdown.
