# 7. Security Model

## Threat model

Assets:

- World and player data.
- Mac host and personal files.
- Microsoft/Minecraft identities.
- Tailscale identities and device authorization.
- Floodgate private key when enabled.
- Home IP address and network availability.

Likely threats:

- Unauthorized players and griefing.
- Malicious or compromised plugins.
- Compromised friend devices.
- Account takeover.
- Accidental data deletion.
- Vulnerable outdated server/plugin versions.
- Resource exhaustion through world generation or hostile traffic.
- Misconfigured Docker port exposure.

## Defense layers

```mermaid
flowchart LR
    A[Identity provider MFA] --> B[Tailscale policy]
    B --> C[macOS firewall]
    C --> D[Docker port mapping]
    D --> E[Minecraft online authentication]
    E --> F[Minecraft whitelist]
    F --> G[Least-privilege operators]
    G --> H[Backups and restore testing]
```

No single control is sufficient. A whitelist does not prevent network attacks; Tailscale policy does not protect against a compromised approved device; backups do not prevent compromise but limit permanent damage.

## Required controls

- Tailscale or LAN-only networking; no public port forwarding by default.
- MFA for the identity provider used with Tailscale.
- Minecraft whitelist enabled and enforced. See [Who can join](#who-can-join).
- Minimal operator list; do not grant `op` casually. Nobody is an operator by default.
- Java `online-mode=true`.
- RCON used only inside the container, for clean stops and backups. The image generates a new random password at every start; none is stored in `.env` or Compose, and `docker inspect` shows none. Scripts reach RCON only through `docker exec ... rcon-cli`. Never publish port 25575 on the Mac.
- The start gate (`make up`) refuses to start when the container would publish any port other than TCP 25565 on the bind address, run an image or version other than the pins, have online mode, the allowlist, or its enforcement off, or when a Compose override or a pin override is in play.
- A missing data folder never becomes an empty world: only `make data-init`, run by the operator, creates one.
- Only the Mac that the `world-state` record names may start the world ([ADR-014](../DECISIONS.md)). The checksums in the move files catch damage, not forgery: the block stops mistakes, not someone who edits the files or uses their own Docker commands.
- Remote Login (SSH) is off, except for the few minutes of a [network move](08-operations.md#over-the-home-network), and then only on the Mac that gives the world away, limited to your own user.
- Your settings (`.env` and the site profile) live outside the repository, in `~/.config/minecraft-mac-server` ([ADR-013](../DECISIONS.md)). `.env` is readable only by you (mode 600). Preflight checks it.
- macOS firewall enabled.
- FileVault enabled.
- Automatic backup plus restore test.
- Official sources for Paper, Geyser, Floodgate, and plugins.
- Secrets excluded through `.gitignore` and scanning.
- Weekly or risk-based update review.

## Who can join

Three settings decide who gets in, and all three must be on:

| Setting | In `server.properties` | In Compose | What it does |
|---|---|---|---|
| Online mode | `online-mode` | `ONLINE_MODE` | Minecraft's account service confirms who the player is |
| Allowlist | `white-list` | `ENABLE_WHITELIST` | Only accounts on the list can join |
| Enforcement | `enforce-whitelist` | `ENFORCE_WHITELIST` | A player who is no longer on the list is disconnected when the server reloads the list |

The allowlist is only as good as online mode. Without the account check, anyone who can reach the port could use an approved player's name.

From 0.1.0 the start gate checks them twice:

1. **Before the start.** `make up` creates the container and refuses it, without starting it, unless all three are `TRUE` in Compose's settings for it.
2. **After the start.** `make up` reads the three values from the running server's `server.properties`, which is what the server really uses.

`make health` checks online mode and the allowlist again whenever you run it. Neither command turns a setting back on. If one reports a problem, run `make stop`, then find out what changed.

Change the list only with the `make player-*` and `make op-*` commands ([operations](08-operations.md#players-and-the-allowlist)). They accept only valid Java names, so no other text reaches the server console. Do not set `WHITELIST` or `OPS` for the image: it would then change the same lists at every start ([ADR-012](../DECISIONS.md)).

Restoring a backup brings back the allowlist and operators of that time. Review them with `make players` after every restore.

## Where the RCON password lives

The pinned image always writes the generated password to `/data/.rcon-cli.env`, `/data/.rcon-cli.yaml`, and the `rcon.password` line of `/data/server.properties`, which are inside the world data folder on the Mac. They are readable by anyone who can read that folder. The password changes at every start, so a leaked old value stops working after a restart.

Never share a raw copy of the data folder, including the folders that other commands leave behind: `.before-restore-<time>` (`make restore`, `make world-recover`), `.moved-<time>-<code>` (`make move-out`), and `.before-move-<time>` (`make move-in`). To hand the world to someone, use a backup made by `make backup`. To move it to another Mac, follow [Move to another Mac](08-operations.md#move-to-another-mac).

## What backups leave out

`make backup` (from 0.0.3) builds the archive from a copy and never changes the live files. It leaves these out:

| Left out | Why |
|---|---|
| `.rcon-cli.env`, `.rcon-cli.yaml`, and the value of `rcon.password` in `server.properties` | They hold the RCON password. The server generates a new one at its next start |
| The Floodgate key (`key.pem` and Floodgate `key.*` files) | Anyone who has it may be able to bypass identity checks. Keep it separately; see [Floodgate key](#floodgate-key) |
| `.env` | It holds settings for one Mac |
| `eula.txt` | Each operator accepts the EULA on their own Mac |
| The Paper jar, `libraries/`, `versions/`, `cache/` | The image downloads them again for the pinned versions |
| Older logs | Only `latest.log` is kept, to help diagnose a restore |

A backup is still private. It holds player names and IDs, the ban lists, and a log with connection addresses. Plugin folders are copied with their configuration, so a token or password you put in a plugin's settings is in the backup too. Backups are not encrypted: use an encrypted drive, restrict who can open the NAS folder, and never commit a backup to Git.

The checksum shows that a file was not damaged. It does not prove who made it, so restore only backups that you made yourself.

## Floodgate key

Floodgate documentation explicitly warns not to distribute its key because possession can enable identity bypass behavior within the configured architecture. Floodgate arrives in 0.2.0. Keep the live key only in the runtime data directory and restrict its file permissions where possible. Backups never contain it, so keep one separate copy in a safe place, such as a password manager, and not next to the backups. After a restore, put the key back from that copy.

## Plugin review checklist

Before adding a plugin:

1. Is it still maintained?
2. Does it support the pinned Paper/Minecraft version?
3. Is the download from the official project or trusted repository?
4. What permissions and files does it access?
5. Does it make outbound network calls?
6. Is its configuration backed up?
7. Is rollback documented?

## Incident response

If compromise is suspected:

1. Stop the server.
2. Revoke affected Tailscale devices/users.
3. Preserve logs and a copy of current data for investigation.
4. Rotate Floodgate key material if exposure is possible.
5. Remove suspect plugins.
6. Rebuild the container from pinned trusted images.
7. Restore the world from a backup made before the compromise, if needed. See [Recover from a backup](08-operations.md#recover-from-a-backup). A backup also restores plugins, so remove suspect ones again before `make up`.
8. Review operator, whitelist, and ban lists.

## Public server warning

A public home-hosted service reveals the home IP and can affect the entire household connection during denial-of-service traffic. A VPS front end can conceal the home origin but does not automatically make the system safe; it adds routing, firewall, patching, and cost responsibilities.
