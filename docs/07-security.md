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
- Minecraft whitelist enabled.
- Minimal operator list; do not grant `op` casually.
- Java `online-mode=true`.
- RCON used only inside the container, for clean stops and backups. The image generates a new random password at every start; none is stored in `.env` or Compose, and `docker inspect` shows none. Scripts reach RCON only through `docker exec ... rcon-cli`. Never publish port 25575 on the Mac.
- The start gate (`make up`) refuses to start when the container would publish any port other than TCP 25565 on the bind address, run an image or version other than the pins, or when a Compose override or a pin override is in play.
- A missing data folder never becomes an empty world: only `make data-init`, run by the operator, creates one.
- `.env` readable only by you (mode 600). Preflight checks it.
- macOS firewall enabled.
- FileVault enabled.
- Automatic backup plus restore test.
- Official sources for Paper, Geyser, Floodgate, and plugins.
- Secrets excluded through `.gitignore` and scanning.
- Weekly or risk-based update review.

## Where the RCON password lives

The pinned image always writes the generated password to `/data/.rcon-cli.env`, `/data/.rcon-cli.yaml`, and the `rcon.password` line of `/data/server.properties`, which are inside the world data folder on the Mac. They are readable by anyone who can read that folder. Release 0.0.3 backups must leave them out or scrub them, and a copy of the data folder must not be shared as is. The password changes at every start, so a leaked old value stops working after a restart.

## Floodgate key

Floodgate documentation explicitly warns not to distribute its key because possession can enable identity bypass behavior within the configured architecture. Store it only in the runtime data directory, restrict file permissions where possible, and exclude it from backups shared with others.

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
7. Restore the world from a known-good backup if needed.
8. Review operator, whitelist, and ban lists.

## Public server warning

A public home-hosted service reveals the home IP and can affect the entire household connection during denial-of-service traffic. A VPS front end can conceal the home origin but does not automatically make the system safe; it adds routing, firewall, patching, and cost responsibilities.
