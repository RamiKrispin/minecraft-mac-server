# Review: Minecraft Server Implementation Plan

- **Reviewed document:** `ai/IMPLEMENTATION_PLAN.md`, along with `ai/ACCEPTANCE_TESTS.md`, `AGENTS.md`, `DECISIONS.md`, `PROJECT_CHARTER.md`, `docs/01–09` and `config/*`
- **Review date:** 2026-12-05
- **Reviewer:** Claude (read-only review; no files in the repository were changed)
- **Target host stated by the operator:** Mac Studio (Apple Silicon)

## Summary

This is a strong plan. It is security-first and gated by releases. It also covers the parts most home setups skip: restore tests, allowlist denial tests and Tailscale policy tests.

Its weak spot is running it as an always-on service on macOS. Nothing in the plan covers reboots, user logins or auto-start. A few details are also stale or contradict each other: the host model, the Java version, RCON, and when Tailscale exposure begins.

## Strengths

1. **Good release order.** The releases go boot, then backups, then local play, then LAN, then remote access. Each release has tests you can check.
2. **Sound choices.** Paper, no router port forwarding, Tailscale for remote access, `online-mode=true`, an allowlist on the LAN too, and Geyser/Floodgate behind a feature flag.
3. **Strong tests.** AT-07 counts an allowlist rejection as a failure, which proves the network itself blocks unapproved players. AT-11 restores into a temporary directory and loads the world.
4. **Good hygiene.** Versions are pinned, secrets stay out of Git, a backup is required before every upgrade, and EULA acceptance is an explicit step.

## Gaps and risks (most important first)

### 1. The plan names the wrong host

The "Resource starting point" section sizes everything for an **M1 Max MacBook Pro with 64 GB RAM**, but the target is a **Mac Studio**. Memory, storage, and auto-start assumptions should be re-recorded in 0.0.1. A desktop also never has lid-close sleep problems.

### 2. Nothing brings the server back after a reboot

- `restart: unless-stopped` only works while Docker Desktop is running. Docker Desktop is a per-user app and starts only after a user logs in.
- The plan turns on **FileVault**, which blocks automatic login on macOS. After a macOS update, a crash or a power cut, the server stays down until someone signs in. The standalone Tailscale GUI app has the same per-user behavior.
- The plan has no launchd job, no `pmset` sleep and power settings ("never sleep", "restart automatically after power failure"), and no acceptance test for any of this.
- The plan defers the "on-demand or always-on" decision, but that decision drives the architecture. It should be made in 0.0.1.

### 3. The Java and Minecraft versions are out of date

- Minecraft **26.1 and later require Java 25**. Minecraft moved to year-based version numbers in 2026, and 26.3 is current, with 26.4 in pre-release.
- The plan never names a Java version, and the README says "Last validated: 2026-07-25".
- Pin the image's Java tag (for example `itzg/minecraft-server:<ver>-java25`), the Minecraft version, the Paper build, and the Geyser/Floodgate builds as a tested set.

### 4. Turning on LAN play in 0.2.0 also opens the server to Tailscale

- Publishing `25565:25565` binds all host interfaces, and that includes the Tailscale interface.
- If Tailscale is already on the Mac with the default allow-all policy, every device on the tailnet can reach the server from 0.2.0 onward. But the policy tests (AT-06 and AT-07) only arrive in 0.3.0.
- **Fix:** move the tailnet deny test into 0.2.0, or extend AT-08 to check tailnet exposure too. Also confirm whether Tailscale is already installed on the host.

### 5. Tagging the Mac Studio changes how Tailscale treats it

- The example policy tags the host with `tag:minecraft-server`. A tagged device is no longer owned by your user, and its key no longer expires. That is a big change for a personal workstation, and it may affect other access rules, Taildrop and Tailscale SSH.
- Consider a `hosts` alias or a device-specific rule as the destination instead, or accept the trade-off deliberately.
- The plan never decides whether friends **join your tailnet as users** or **get the Mac shared with them** from their own tailnet. That choice changes how the policy is written (groups vs. shared-in users) and which plan limits apply. Tailscale changed its pricing in April 2026, so check the current limits.

### 6. The RCON rule contradicts the backup approach

- `docs/07-security.md` says to disable RCON. But consistent hot backups need `save-off` / `save-all flush` / `save-on`, and the common itzg backup sidecar (`itzg/mc-backup`) sends those commands over RCON.
- **Recommendation:** keep RCON enabled with a generated password, only on the internal Compose network. Never publish port 25575. Update the security doc to say so.

### 7. Scheduled backups come too late, and the backup target is undecided

- Scheduled backups arrive only in 0.2.0, but you will start building in the MVP world in 0.1.0. Move scheduled backups to 0.0.3 or 0.1.0.
- Choose a destination **off the internal SSD** (an external disk or NAS) before keeping any world. Optionally, also let Time Machine copy the backup archives, but not the live world folder.

### 8. Docker Desktop adds overhead for little gain on one Mac

- Docker Desktop brings a Linux VM, file sharing for `./data` (chunk I/O passes through VirtioFS), an extra networking layer, and a VM memory cap to tune. It also brings the per-user startup problem from item 2.
- **Alternative:** run Java 25 (Temurin or Zulu arm64) natively under a launchd **LaunchDaemon** with a dedicated user. It is simpler, faster for disk I/O, and survives reboots with nobody logged in. ADR-002 should weigh this option explicitly.
- If you keep Docker, set the Docker Desktop VM memory to at least the Java heap plus 3 GB, and record that setting in preflight.

### 9. Smaller gaps

- **Restore test isolation (AT-11).** The test instance must use a different container name and data directory, and publish no ports, so it cannot clash with the live server or be reached by players.
- **No update or rollback release.** The update steps in `docs/06` are not tested. Add an acceptance test for "upgrade Paper, roll back to the previous pin and backup".
- **Monitoring and log rotation** are mentioned but not scheduled in any release.
- **The macOS firewall and Docker.** Inbound connections are accepted by Docker's backend process (`com.docker.backend`), so firewall rules apply to that process. Document this in preflight.
- **LAN discovery.** Geyser's LAN broadcast does not work through Docker Desktop, so Bedrock players must add the server by IP. Document this for iPad users.

## Server software: Paper vs. vanilla

- **Paper is the right default:** it performs better, supports plugins, and ships with the spark profiler.
- **Caveat 1:** Paper patches some vanilla behavior, such as TNT duping and some technical-redstone mechanics. If your players build technical farms, consider **Fabric with Lithium**, which keeps vanilla behavior with good performance.
- **Caveat 2:** Paper and Geyser can trail a new Minecraft release by days to weeks. Keep versions pinned and don't let clients auto-update ahead of the server.

## Performance recommendations

- Mac Studio CPUs are more than enough for 2–10 players. Chunk generation and entities are the usual bottlenecks, not RAM.
- Start with a **6–8 GB heap**. Use `view-distance` 10 and `simulation-distance` 6–8.
- **Pre-generate** a bounded world (Chunky plugin plus a world border) to avoid lag spikes during exploration.
- Use the image's tuned JVM flags (for example `USE_AIKAR_FLAGS`), or test generational ZGC on Java 25. Measure with spark (`/spark tps`, `/spark profiler`) before changing memory.

## Recommended changes to the plan

1. **0.0.1:** record the Mac Studio as the host, decide between always-on and on-demand, decide between Docker Desktop and native launchd, pin Java 25 with the Minecraft, Paper and Geyser set, and check whether Tailscale is already installed.
2. **0.0.3:** add scheduled backups to an external destination, and add isolation rules for the restore test.
3. **New 0.1.1, "Always on":** a launchd job (or a documented Docker Desktop auto-start with its login trade-off), `pmset` never-sleep and restart after power failure, and a new test: *after a reboot with no user logged in, the server is reachable within N minutes* (or a documented exception).
4. **0.2.0:** add tailnet exposure checks (deny when the policy isn't ready), and test an update and rollback.
5. **0.3.0:** decide between tailnet users and device sharing, and between tagging the host and a host alias. Check current Tailscale plan limits.
6. **Docs:** fix the RCON contradiction, refresh the "Last validated" date and versions, and add the Docker firewall and LAN-discovery notes.

## Sources

- Minecraft 26.1+ requires Java 25: https://discourse.cubecoders.com/t/startup-issue-with-minecraft-minecraft-26-1-and-newer-requires-java-25/39955
- Minecraft 26.3 server update guide: https://space-node.net/blog/minecraft-26-3-server-update-guide-2026
- Version-numbering change: https://www.gameserverkings.com/knowledge-base/minecraft/updating-your-server-version/
- Tailscale pricing change (April 2026): https://tailscale.com/blog/pricing-v4
- Tailscale sharing with friends and family: https://tailscale.com/blog/tailscale-sharing-friends-family
- Tailscale free plans: https://tailscale.com/kb/1154/free-plans
