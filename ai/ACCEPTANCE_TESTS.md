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

Before inviting players, run the protocol-specific tests against the proposed full tailnet policy, including existing grants and ACLs. The approved test identity must have access to the server on TCP 25565. For that identity, expect UDP 19132 to be denied with cross-play off and allowed with it on.

With the tested policy in effect, join from an external network using the approved tailnet identity and an allowlisted Minecraft account. Use the Mac's Tailscale name or IP. Repeat with a Bedrock client when cross-play is enabled.

## AT-07 Tailscale unauthorized denial

In the same full policy, assert denial of TCP 25565 and UDP 19132 for a tailnet test identity outside the player group. If an existing grant or ACL permits either connection, resolve that overlap before onboarding players. [Tailscale grant evaluation](https://tailscale.com/docs/features/access-control/grants/grants-explained)

Repeat AT-06 from the same external network using the unapproved tailnet identity while keeping the Minecraft account allowlisted. Verify the TCP connection cannot be established. With cross-play enabled, verify the Bedrock client receives no server response at the same address that worked for the approved identity. A Minecraft allowlist rejection indicates the connection reached the server and fails this test.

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

## AT-14 Cross-Mac restore

**Given** a backup taken on the development Mac of a world containing a recognizable test sign, **when** a second Apple Silicon Mac clones the repository fresh, creates its settings with `make settings`, passes preflight, and restores that backup, **then**:

- The server starts and the test sign is present.
- The running Java, Minecraft, Paper, and plugin versions match the backup's version manifest, and the archive passes its checksum.
- The allowlist and operator list are unchanged.
- The backup contained no `.env` file, and no machine-specific settings were committed to Git (repeat AT-13).
- After the move, the old host refuses to start the world because its profile no longer marks it as the active host.

## AT-15 Approved Java login on the Mac

**Given** the server running and the operator's Java account on the allowlist, **when** the operator joins `localhost` from Minecraft Java Edition of the pinned version on the same Mac, **then** the account joins, can move and place a block, leaves, and joins again. The server log confirms both joins. `online-mode` is `true` throughout.

## AT-16 No access from a second device

From another device on the same home network that can reach the Mac, TCP 25565 on the Mac's home network address does not open while the server is up. Connection refused or a timeout passes. An allowlist rejection means the connection reached the server and fails this test. On the Mac, the game port listens on `127.0.0.1` only and 25575 is not published. Applies until 0.2.0 enables home network play.
