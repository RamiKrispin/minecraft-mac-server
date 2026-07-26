# 5. Player Clients and Compatibility

## What each player needs

Each player needs a compatible copy of Minecraft, a Microsoft account where required, the server address, and permission through both the network and Minecraft whitelist.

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
