# Second opinion on the Minecraft server implementation plan

December 5, 2026 · Codex · Design review

I recommend keeping Paper and Docker Compose for the Mac Studio MVP. I would verify the runtime on the intended host, prove recovery before players start a world they want to keep, and test the boundary between home Wi-Fi and Tailscale as soon as LAN play opens. The decision most likely to change the deployment architecture is whether players need the server back after a power outage before anyone signs in. [Independent review](IMPLEMENTATION_PLAN_REVIEW.md) · [Current plan](IMPLEMENTATION_PLAN.md) · [Architecture decisions](../DECISIONS.md)

## Recommended release changes

### 0.0.1 and 0.0.2 — Verify the Mac Studio and Java runtime

The review identifies a Mac Studio as the intended host. The RAM, free space, and Docker observations in the plan came from a MacBook Pro. Run preflight on the Studio and record its actual macOS version, resources, Docker readiness, and Tailscale status in the local site profile.

Add Java to the version pins. For Paper 26.1 and later, the documented runtime is Java 25. In host readiness, check that the chosen image supports Linux ARM64. At first boot, verify which Java runtime, Minecraft version, and Paper build actually started. Pin and test the optional Geyser and Floodgate builds when cross-play is introduced. [Paper requirements](https://docs.papermc.io/paper/getting-started/) · [Site profile template](../config/site-profile.example.md)

### 0.0.3 — Prove scheduled backup and rollback before the MVP

Move scheduled backups from the LAN release into “Save and recover.” The current restore test is a good foundation. Extend it to answer three operator questions. [AT-10 and AT-11](ACCEPTANCE_TESTS.md#at-10-backup-integrity)

1. **Did the schedule run?** Place a recognizable sign in the world. Let the scheduler create an archive on the chosen external disk or NAS. Check the archive and confirm that an unavailable destination produces a visible failure.
2. **Can the archive restore the world safely?** Restore it into a fresh temporary directory. Start a separate instance with no live data mounts or published ports, and verify the sign from its console.
3. **Can an upgrade be reversed?** Rehearse the upgrade on a disposable copy. Then start the previous pinned server and plugins against a fresh restore of the pre-upgrade world and configuration. Verify the sign again. This matters because opening a world in a newer server can upgrade its data. [Paper recovery guidance](https://docs.papermc.io/paper/basic-troubleshooting/)

### 0.2.0 — Test Tailscale exposure during LAN-only play

This is the strongest new finding. A public-internet check can pass while a remote tailnet device can still reach the game. The example Compose mapping publishes the Java port on all host interfaces by default. Bind the LAN release to the intended home address or enforce an equivalent host rule. [Compose example](../config/compose.example.yaml) · [Docker Desktop networking](https://docs.docker.com/desktop/features/networking/)

Extend AT-08 with a paired check. First, an approved player joins over home Wi-Fi. Then, if Tailscale is active on the Studio, use the same allowlisted Minecraft account from a remote tailnet device and verify it cannot reach the game through the Studio’s Tailscale address. Repeat for Bedrock with the bridge enabled. A Minecraft allowlist rejection means traffic reached the server and fails the network test. Keep AT-06 and AT-07 in the remote-play release, where the expected result changes for invited players. [Acceptance tests](ACCEPTANCE_TESTS.md)

## Decisions that depend on how the server will be used

- **Power-outage recovery.** Record whether someone can unlock the Studio and sign in after power returns. If so, Docker Desktop’s start-at-sign-in option fits the existing design. If unattended recovery is required, agree on a recovery time and test a cold boot with FileVault enabled before revising the Docker decision. A native LaunchDaemon can start services after the startup volume is unlocked. It cannot perform that unlock itself. [Docker startup settings](https://docs.docker.com/desktop/settings-and-maintenance/settings/) · [Apple FileVault guidance](https://support.apple.com/en-ph/guide/security/sec8447f5049/web)
- **Backup downtime and RCON.** The security guide already permits a documented administration use. If brief downtime is acceptable, start with a clean stop before copying the data and verify the server returns to its prior running state. If players need backups during play, document internal RCON as the coordination mechanism, protect its credential, and verify TCP 25575 is never published on the Mac. [Repository security controls](../docs/07-security.md) · [Container RCON behavior](https://docker-minecraft-server.readthedocs.io/en/latest/configuration/server-properties/#rcon)
- **Remote invitations.** Before the remote-play release, decide whether friends join the tailnet or receive access to the shared Studio. Also confirm whether the Studio serves as a personal workstation. Tagging it replaces its Tailscale user identity and can change existing access. Tagged-device key expiry is configurable. Use the chosen identity model in the full-policy tests. [Tailscale tags](https://tailscale.com/docs/features/tags)
- **Performance.** Keep the planned 4 GB heap for the first 30-minute play test. Include the expected player count and exploration of new terrain. If players experience lag, capture tick performance and host memory pressure during that session. Use those measurements to decide whether a larger heap, different JVM settings, or world pre-generation would address the observed bottleneck. [Resource starting point](IMPLEMENTATION_PLAN.md#resource-starting-point) · [Paper profiling](https://docs.papermc.io/paper/profiling/)
