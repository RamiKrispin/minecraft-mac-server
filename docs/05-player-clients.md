# 5. Player Clients and Compatibility

## What each player needs

Each player needs a compatible copy of Minecraft, a Microsoft account where required, the server address, and permission through both the network and Minecraft whitelist.

In release 0.1.0 only Minecraft: Java Edition on the Mac that runs the server can join. Other devices on the home network come in 0.2.0, together with iPhone and iPad, and invited remote players in 0.3.0. The rest of this page also describes those later releases.

## Join from Java Edition on this Mac

You need:

- A Microsoft account that owns Minecraft: Java Edition, and the Minecraft Launcher from https://www.minecraft.net/en-us/download.
- The server running: `make up` printed "ready".
- Your account on the allowlist. See [Players and the allowlist](08-operations.md#players-and-the-allowlist).

### Install the matching version

The game must be the same Minecraft version as the server: **26.3**. `make versions` prints the server's version as `MINECRAFT_VERSION`. The launcher's "Latest release" is newer and cannot join. Set this up once:

1. Open the Minecraft Launcher, sign in, and select **Minecraft: Java Edition**.
2. Open the **Installations** tab and select **New installation**.
3. Name it, for example `Mac server 26.3`.
4. Under **Version**, choose **release 26.3**. Do not choose "Latest release", because it changes with every Minecraft update.
5. Select **Create**.

Do not open your own single-player worlds with this installation if you have already played them in a newer version. An older game can damage them.

### Add the server and join

1. In the launcher, select **Play** on the 26.3 installation. The first start downloads the game.
2. In the game, select **Multiplayer**. Accept the online play notice if it appears.
3. Select **Add Server**.
4. Enter any server name. For the server address, enter `localhost`. No port is needed.
5. Select **Done**. The server should appear in the list with a connection signal.
6. Select it, then **Join Server**.

`localhost` always means the Mac you are playing on, so this address does not work from another device. That is intended in 0.1.0.

To leave, press Esc and select **Disconnect**. The server keeps running. Use `make stop` to stop it.

If you cannot join, see [Cannot join from this Mac](09-troubleshooting.md#cannot-join-from-this-mac).

## Compatibility matrix

| Device | Edition typically used | Direct to Paper? | With Geyser? | Tailscale practicality |
|---|---|---:|---:|---|
| Mac | Java | Yes | Not needed | Good |
| Windows PC | Java or Bedrock | Java: yes | Bedrock: yes | Good |
| Linux PC | Java | Yes | Not needed | Good |
| iPad/iPhone | Bedrock | No | Yes | Tailscale app available; validate UDP path |
| Android | Bedrock | No | Yes | Generally practical |
| Xbox | Bedrock | No | Protocol-compatible through Geyser, but custom-server entry and VPN setup are constrained | Poor/advanced |
| PlayStation | Bedrock | No | Protocol-compatible, but custom-server entry and VPN setup are constrained | Poor/advanced |
| Nintendo Switch | Bedrock | No | Protocol-compatible, but custom-server entry and VPN setup are constrained | Poor/advanced |
| Smart TV alone | Usually no full Minecraft client | No | No | Not applicable |
| TV with console/PC connected | Depends on attached device | Depends | Depends | Depends |

## iPad journey

This describes a later release: Geyser and Floodgate arrive in 0.2.0 and Tailscale in 0.3.0.

```mermaid
journey
    title iPad player joins the private server
    section One-time setup
      Install Minecraft Bedrock: 4: Player
      Sign in with Microsoft account: 3: Player
      Install and sign in to Tailscale for remote play: 3: Player
    section Server configuration
      Operator enables Geyser and Floodgate: 2: Operator
      Operator whitelists/authorizes player: 3: Operator
    section Play
      Add server address and UDP port 19132: 4: Player
      Join world: 5: Player
```

On the same Wi-Fi, Tailscale is optional; the iPad can connect to the Mac's LAN IP if Geyser is enabled and the firewall permits UDP 19132.

## TV play

A television itself usually is only a display. Play requires a Minecraft-capable device such as a game console, Windows PC, mobile device with screen mirroring, or another supported platform connected to the TV.

Consoles intentionally emphasize featured servers and may not expose the same straightforward “Add Server” workflow as mobile/desktop Bedrock clients. DNS redirection or proxy workarounds exist in the community, but they add fragility and are not part of the secure baseline.

## Cross-play limitations

Geyser translates protocols; it does not make both editions identical. Expect possible differences in:

- Inventory and user-interface behavior.
- Combat feel and movement edge cases.
- Plugin messages designed only for Java clients.
- Java resource packs or mods.
- Version timing immediately after a Minecraft update.

Do not use client-side Java mods for a server intended to support Bedrock users. Server-side plugins are the safer compatibility model.

## Sources

- https://www.minecraft.net/en-us/article/java-or-bedrock-edition
- https://help.minecraft.net/hc/en-us/articles/19615552270221-Accounts-Required-to-Play-Minecraft
- https://geysermc.org/wiki/geyser/setup/
- https://geysermc.org/wiki/geyser/faq/
