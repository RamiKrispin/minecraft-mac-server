# AI Implementation Plan

## Phase 0 — Discovery

- Record Mac hardware and macOS version.
- Decide Java-only versus cross-play.
- Decide LAN-only versus Tailscale.
- Select backup destination.
- Confirm expected players and uptime.

**Exit criterion:** `config/site-profile.md` contains resolved values.

## Phase 1 — Repository scaffolding

- Create `.gitignore`, `.env.example`, `compose.yaml`, and `Makefile`.
- Add preflight checks.
- Pin image and Minecraft versions.

**Exit criterion:** Compose validates without starting.

## Phase 2 — Local Java server

- Start Paper with persistent storage.
- Accept EULA explicitly.
- Enable online mode and whitelist.
- Join from the Mac and another LAN computer.

**Exit criterion:** Java LAN acceptance tests pass.

## Phase 3 — Backup and recovery

- Add server-aware backup.
- Add retention.
- Add restore test into temporary storage.

**Exit criterion:** A restored test server loads the expected world.

## Phase 4 — Tailscale access

- Install and authenticate Tailscale on host.
- Tag or otherwise identify the server.
- Apply least-privilege policy with tests.
- Join from an external network.

**Exit criterion:** Approved user succeeds; unapproved user is denied.

## Phase 5 — Optional Bedrock cross-play

- Install compatible Geyser and Floodgate builds.
- Protect Floodgate key.
- Publish UDP 19132 only after configuration.
- Test iPad on LAN, then Tailscale where supported.

**Exit criterion:** iPad joins and basic gameplay works.

## Phase 6 — Operations

- Add health commands, log access, disk checks, and update workflow.
- Document normal start/stop, player management, and incident response.

**Exit criterion:** A new operator can perform routine tasks using README commands.

## Phase 7 — Hardening review

- Verify no public router forwarding.
- Inspect listening sockets.
- Run secret scan.
- Review plugin inventory.
- Review Tailscale device/user inventory.

**Exit criterion:** Security checklist signed off in a dated report.
