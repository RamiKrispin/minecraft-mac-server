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

## AT-14 Cross-Mac move

**Successful move.** Given a world with a recognizable test sign on the old Mac, when the new Mac is set up from a fresh clone and the move is completed, then all five gates passed, the server starts, the sign is present, the versions, allowlist, and operators match the source, and `make up` on the old Mac refuses. From a checkout of an older release, `make up` and `make restore` refuse there too.

**Failed moves.** Run each case on the new Mac:

| Case | How it is caused | Retry |
|---|---|---|
| 1. The backup copy is interrupted halfway | `move-in` is killed while copying; the old Mac's Remote Login or Wi-Fi is turned off during a network copy; also a cut-off file from a drive | The same `make move-in` command, or the other way to copy |
| 2. The backup is corrupted | One byte is changed in a copy; also with a matching `.sha256` made for the damaged file, which the handoff file still catches | `make move-in` with the good file |
| 3. The restore is interrupted | `move-in` is killed while unpacking, and again while the isolated server runs | `make move-in` |
| 4. The new Mac restarts after verification, before activation | The guided test pauses there and the operator restarts the Mac | `make move-in` |

The real move uses the network transfer. A move from a local folder, as with a drive or AirDrop, is tested in the rehearsal and with the cut-off and damaged files.

**Network transfer.** A wrong password, an unreachable Mac, a different fingerprint, and a missing file each stop with a clear message and leave play blocked. No password or key is saved. After the move, Remote Login is back as it was.

After each case, **before** the retry:

- Players cannot join: nothing listens on 25565, no container of the server exists, and `make up` refuses.
- `make data-init` refuses, and there is no world in the data folder.
- After Docker Desktop restarts, both are still true.
- The original data is recoverable: the source backup still matches its checksum, and the old Mac's `.moved-` folder is unchanged.
- The message names the failed step and the retry command.

**After the retry,** only the new Mac can serve the world: it starts there, and the old Mac still refuses.

**Broken settings.** With the record missing, empty, or unreadable during a move, play stays blocked and no new world is created.

**Cancelling.** The old Mac refuses to become active without the release file, and becomes active with it. The new Mac then refuses that attempt. After a completed move, the new Mac refuses to write a release file.

**Emergency recovery** (in the rehearsal). Without the exact sentence, nothing changes. With it, a Mac with no record restores a backup, and a damaged record is repaired without losing access to existing backups. It refuses on an active Mac and at the last step of a move.

**Development world.** After the move, the MacBook Pro creates and runs a separate disposable world, and refuses the moved world's backup in it.

## AT-15 Approved Java login on the Mac

**Given** the server running and the operator's Java account on the allowlist, **when** the operator joins `localhost` from Minecraft Java Edition of the pinned version on the same Mac, **then** the account joins, can move and place a block, leaves, and joins again. The server log confirms both joins. `online-mode` is `true` throughout.

## AT-16 No access from a second device

From another device on the same home network that can reach the Mac, TCP 25565 on the Mac's home network address does not open while the server is up. Connection refused or a timeout passes. An allowlist rejection means the connection reached the server and fails this test. On the Mac, the game port listens on `127.0.0.1` only and 25575 is not published. Applies until 0.2.0 enables home network play.
