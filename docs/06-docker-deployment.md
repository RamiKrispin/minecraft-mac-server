# 6. Docker Deployment Design

## Why Docker

Docker packages the Java runtime, Paper server, configuration, and persistent-volume mapping into a repeatable application definition. On macOS, Docker Desktop runs Linux containers inside a managed Linux VM.

## Proposed Compose shape

The exact image version must be pinned during implementation. The following is illustrative:

```yaml
services:
  minecraft:
    image: itzg/minecraft-server:<PINNED_VERSION>
    container_name: minecraft
    restart: unless-stopped
    ports:
      - "25565:25565/tcp"
      # Enable only with Geyser:
      # - "19132:19132/udp"
    environment:
      EULA: "TRUE"
      TYPE: "PAPER"
      MEMORY: "4G"
      ONLINE_MODE: "TRUE"
      ENABLE_WHITELIST: "TRUE"
      # Pin the Minecraft version after compatibility validation.
      VERSION: "<PINNED_MINECRAFT_VERSION>"
    volumes:
      - ./data:/data
    stop_grace_period: 2m
    healthcheck:
      test: ["CMD", "mc-health"]
      interval: 30s
      timeout: 10s
      retries: 5
      start_period: 2m
```

## Directory model

```text
runtime/
├── compose.yaml
├── .env                  # ignored by Git
├── data/                 # ignored; live world and server data
├── backups/              # ignored or separately mounted
└── logs/                 # optional export
```

Do not store live world data inside this documentation repository unless the runtime directory is explicitly Git-ignored.

## Resource sizing

Start with 4 GB Java memory for a small server on a 16 GB Mac. Increase only after observing memory pressure and ensuring macOS and Docker Desktop retain enough memory. Avoid allocating nearly all host RAM to Java; doing so can trigger swap and make both the game and Mac slower.

## macOS host settings

- Keep the Mac connected to power.
- Disable sleep while the server should be available.
- Prefer Ethernet.
- Enable FileVault.
- Keep automatic security updates enabled, with a maintenance plan for reboots.
- Configure Docker Desktop to launch only when intended if the server is not 24/7.

## Plugin installation

Plugins are executable code with broad access to the server process and data. Install only from the official project site or trusted distribution, pin versions, and document a checksum where feasible.

For Geyser/Floodgate:

1. Stop the server.
2. Back up data.
3. Place compatible plugin JARs in `data/plugins/`.
4. Start once to generate configuration.
5. Stop and review generated configuration.
6. Enable UDP `19132` only after configuration is ready.
7. Protect Floodgate's key material and never commit it.

## Update process

1. Announce maintenance.
2. Confirm no players are connected.
3. Trigger an on-demand backup.
4. Stop Compose cleanly.
5. Pin the new image/server/plugin versions.
6. Start and inspect logs.
7. Run smoke tests.
8. Roll back if tests fail.

Paper's current documentation recommends frequent updates because fixes arrive regularly, but production changes should still be staged and backed up.

## Sources

- https://docs.docker.com/desktop/features/networking/
- https://docs.papermc.io/paper/getting-started/
- https://docs.papermc.io/paper/updating/
