# Bedrock bridge builds (Geyser and Floodgate)

**Status:** Recorded for 0.2.0; not installed or tested.

**Queried:** 2026-12-05, from official GeyserMC sources only. No JAR file was downloaded.

Geyser and Floodgate are optional components behind a feature flag (ADR-004). Nothing in 0.0.1 installs or enables them.

## Recorded builds (Spigot/Paper plugins)

| Field | Geyser | Floodgate |
|---|---|---|
| Version | 2.12.1 | 2.2.5 |
| Build number | 1318 | 141 |
| Build time (UTC, API `time`) | 2026-12-04T01:56:57Z | 2026-09-17T14:53:03Z |
| API channel / `promoted` | `default` / `false` | `default` / `false` |
| Source commit (API `changes`) | `dad26db885a0a5ef53f244a4e1b635b5f275d7a2` | `81b65ccb766bf8024858ebf3eefa6974056aecc5` ("Update to 26.3") |
| File name | `Geyser-Spigot.jar` | `floodgate-spigot.jar` |
| Published SHA-256 | `665869e0b9d0a039a2610f5173b80a6ce44e4e1cf7277d9e90e083729d3dc7f8` | `21570aff9ce17d6983928e8552777760e1ede5050026b04c686b0ae112e6fd7e` |
| Official download URL | <https://download.geysermc.org/v2/projects/geyser/versions/2.12.1/builds/1318/downloads/spigot> | <https://download.geysermc.org/v2/projects/floodgate/versions/2.2.5/builds/141/downloads/spigot> |
| Java Edition server versions | 26.3 directly. Paper/Spigot 1.20.5 up to before 26.3 needs ViaVersion. Below 1.20.5, Geyser-Spigot cannot be used. | No supported range is published (see Unverified). |
| Bedrock client versions | 26.40 to 26.66: 26.40-26.45, 26.50-26.52, 26.60-26.66. Older clients are not supported. | Not published separately. Bedrock clients connect through Geyser. |
| Java runtime | Java 21 or later (wiki; the build targets Java 21) | No stated requirement. The Spigot build configuration targets Java 8 bytecode. |

Both builds were the latest returned by the download API at query time. Use the numbered URLs above, never the `latest` alias.

## ViaVersion

- **Server older than 26.3 (and 1.20.5 or later):** Geyser presents itself as a 26.3 Java client, so ViaVersion is required on the server.
- **Server on 26.3:** the Geyser documentation requires no ViaVersion plugin.
- **Server newer than 26.3:** the Geyser pages read here do not cover this case. Treat it as unsupported until checked (see Unverified).
- No ViaVersion build is recorded here. If the pinned Minecraft version needs it, select and pin it from its official source in 0.2.0.

## Notes for 0.2.0

- **The port needs TCP and UDP.** The current Geyser setup page shows `transport: nethernet` on port 19132 and says the port is used over both TCP and UDP, and that it cannot be shared with the Paper port. `docs/05-player-clients.md` and `config/compose.example.yaml` mention only UDP 19132. Review the port mapping, firewall checks, listener checks, and Tailscale policy before enabling the bridge. NetherNet is fully supported on Bedrock 26.50 and later; the page says 26.40 and later can still connect.
- **Bedrock clients update automatically.** The supported client range can move past a pinned Geyser build at any time.
- **Floodgate key.** Floodgate's `key.pem` is a secret. Never commit or share it.
- **Chat signing.** The Geyser supported-versions page says chat signing must be disabled for Bedrock players to chat on 1.19.3 and later. Review this against the security model before enabling the bridge.
- **Newer version work.** The Geyser repository has unreleased `feature/26.4` and `feature/26.70` branches (latest commits 2026-12-03 and 2026-12-02), so the supported ranges are likely to change.

## Verified and unverified

**Verified from official sources on the query date**

- Version, build number, build time, channel, file name, published SHA-256, and source commit for both builds (download API).
- Both numbered download URLs answered a `HEAD` request with HTTP 200 and the expected file name.
- Geyser's Java Edition and Bedrock ranges, Java 21 requirement, and ViaVersion rule (wiki and repository README).

**Unverified**

- The SHA-256 values are as published; no file was downloaded, so none was checked against a file. Verify both after downloading in 0.2.0.
- Neither build has been run. Compatibility with the pinned image, Java 25, Minecraft, and Paper build is untested. Java 25 satisfying "21 or later" is not proof that it works.
- Floodgate publishes no supported Minecraft or server version range and no Java requirement on the pages read. "Update to 26.3" is only its latest commit message. The Java 8 bytecode target is read from the build configuration, and `plugin.yml` declares `api-version: 1.13`; neither is a support statement.
- Behaviour with a server newer than 26.3.
- What the unreleased branches will support, and when.

## Re-check before 0.2.0

Query these sources again in 0.2.0. Then pin Geyser, Floodgate, and ViaVersion (if needed) and test them as one set with the pinned image, Java, Minecraft, and Paper versions, including a real Bedrock login. Do not install from unofficial mirrors. Back up before installing or upgrading.

## Sources

- Geyser build metadata: <https://download.geysermc.org/v2/projects/geyser/versions/2.12.1/builds/1318>
- Floodgate build metadata: <https://download.geysermc.org/v2/projects/floodgate/versions/2.2.5/builds/141>
- Latest-build aliases used to find them: <https://download.geysermc.org/v2/projects/geyser/versions/latest/builds/latest>, <https://download.geysermc.org/v2/projects/floodgate/versions/latest/builds/latest>
- Supported versions: <https://geysermc.org/wiki/geyser/supported-versions/>
- Geyser setup: <https://geysermc.org/wiki/geyser/setup/>
- Floodgate setup: <https://geysermc.org/wiki/floodgate/setup/>
- Geyser repository (README, build configuration, branches): <https://github.com/GeyserMC/Geyser>
- Floodgate repository (README, build configuration): <https://github.com/GeyserMC/Floodgate>
