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

- **Data folder missing or unreadable:** check `MC_DATA_DIR` in `.env` and that the drive is mounted. Run `make inspect` for a read-only report. Do not run `make data-init` unless you want a new world.
- **No saved world in the folder:** the folder exists but `<folder>/world/level.dat` does not. Point `MC_DATA_DIR` at the right folder, or run `make data-init` for a first run.
- **Override in play:** remove `compose.override.yaml`, unset `COMPOSE_FILE`, or remove the pin variable from `.env` or your shell.
- **Unexpected port or image:** the container would publish something other than TCP 25565 on the bind address, or not match the pins. Compare `compose.minecraft.yaml` and `config/versions.env` with what you changed.
- **EULA:** set `MINECRAFT_EULA=TRUE` in `.env` yourself after reading https://www.minecraft.net/eula.
- **Not healthy in time:** run `make logs`. A first start after a pin change can take longer.

### Server did not come back after a power outage

The Mac waits at the unlock screen until you sign in. Sign in, give Docker Desktop a minute or two, then run `make inspect`. See [Recovery after a power outage or crash](08-operations.md#recovery-after-a-power-outage-or-crash).

### “Connection refused”

The target address is reachable but no process is listening. Check Compose status, container logs, and host listeners.

### Timeout

Traffic is being dropped or routed incorrectly. Check the selected address, macOS firewall, Tailscale connectivity/policy, and UDP versus TCP.

### “Not whitelisted”

Authentication succeeded but the Minecraft identity is not on the server whitelist. Add the exact Java or Floodgate identity using the server console and verify case/prefix behavior.

### Version mismatch

Minecraft clients and servers support specific protocol versions. After an update, Paper or Geyser may not yet support the newest client. Pin versions and read compatibility notes rather than changing random settings.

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
- `make inspect` output and the `make preflight` report. Do not paste `docker compose config`; use `make config`.
- Relevant server log window.
- `docker compose ps` output.
- Listener information.
- Whether the failure occurs on host, LAN, or Tailscale.
- Client edition, platform, and version.
