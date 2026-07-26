# 1. Minecraft Fundamentals

## What Minecraft is

Minecraft is a sandbox game in which a player connects to a world, gathers resources, builds structures, and interacts with simulated creatures and other players. In multiplayer, the authoritative world lives on a server. Player devices render the world and send actions; the server decides what actually happens and saves the result.

## Client-server model

```mermaid
sequenceDiagram
    participant P as Player client
    participant S as Minecraft server
    participant D as Persistent world data
    P->>S: Authenticate and request join
    S->>P: Send world chunks and player state
    P->>S: Move, build, chat, interact
    S->>S: Validate actions and run game ticks
    S->>D: Save changed chunks and player data
    S-->>P: Broadcast authoritative results
```

The server normally attempts to process the world **20 times per second**, commonly called 20 TPS. Slow storage, excessive world generation, too many entities, or expensive plugins can reduce TPS and make play feel laggy.

## Java Edition and Bedrock Edition

They are related games with different clients and network protocols.

| Topic | Java Edition | Bedrock Edition |
|---|---|---|
| Typical clients | macOS, Windows, Linux | iPad/iPhone, Android, Windows, Xbox, PlayStation, Switch |
| Default server port | TCP 25565 | UDP 19132 |
| Mac client | Yes | No official native macOS release |
| Plugins/mod ecosystem | Extensive | Different ecosystem |
| This project's core | Yes, through Paper | Optional bridge through Geyser |

Java and Bedrock clients do not normally join the same server directly. Geyser acts as a protocol translator so a Bedrock client can enter a compatible Java server.

## World data

Important persistent content includes:

- World dimensions and chunk files.
- Player inventories and positions.
- Server settings.
- Whitelist, bans, and operator lists.
- Plugin configuration and plugin-owned databases.

Losing the data directory means losing the world. Therefore, the data directory must be mounted outside the ephemeral container filesystem and backed up.

## Accounts and authentication

Keep Java `online-mode=true`. This causes the server to validate Java identities with the official authentication services. Floodgate provides a controlled path for Bedrock account identities; it is not a reason to disable Java authentication globally.

## Sources

- https://www.minecraft.net/en-us/download/server
- https://www.minecraft.net/en-us/article/java-or-bedrock-edition
- https://help.minecraft.net/hc/en-us/articles/32899741198989-How-to-Join-a-Server-with-Friends-in-Minecraft-Java-Edition
