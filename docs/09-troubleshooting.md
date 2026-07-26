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
- Sanitized Compose configuration.
- Relevant server log window.
- `docker compose ps` output.
- Listener information.
- Whether the failure occurs on host, LAN, or Tailscale.
- Client edition, platform, and version.
