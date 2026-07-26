# 8. Operations, Backups, and Maintenance

## Routine commands

The implementation should expose memorable commands, preferably through a `Makefile`:

```bash
make preflight
make up
make status
make logs
make backup
make stop
make update
make restore-test BACKUP=<path>
```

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
