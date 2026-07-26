# Acceptance Tests

## AT-01 Compose validation

**Given** the repository configuration, **when** `docker compose config` runs, **then** it exits successfully and contains no unresolved required variables.

## AT-02 Persistent world

Create a recognizable block/sign, restart the container, and confirm it remains.

## AT-03 Clean shutdown

Stop through the documented command and confirm logs show world save and clean server shutdown.

## AT-04 Java LAN join

An approved Java account on another LAN device joins `host-lan-address:25565`.

## AT-05 Whitelist denial

A valid but non-whitelisted Java account is denied.

## AT-06 Tailscale approved join

An approved identity on an external network joins through the Tailscale server name/IP.

## AT-07 Tailscale unauthorized denial

A test identity outside the approved group cannot open TCP 25565 and UDP 19132.

## AT-08 No public exposure

From an external non-Tailscale network, the home's public IP does not expose Minecraft ports. Router configuration contains no related forwarding rule.

## AT-09 Bedrock/iPad join

When cross-play is enabled, an approved iPad Bedrock account joins through UDP 19132 and can move, chat, place/break blocks, and reconnect.

## AT-10 Backup integrity

A backup is created, listed by retention tooling, and passes archive integrity checks.

## AT-11 Restore

Restore the newest backup into a temporary directory and launch a separate non-public test instance that loads the expected world.

## AT-12 Resource limits

During a 30-minute session, the Mac remains responsive, no sustained memory-pressure warning occurs, and the server maintains acceptable tick performance.

## AT-13 Secrets

A repository scan finds no Tailscale auth keys, Floodgate private keys, `.env`, world data, or player-sensitive files.
