# 6. Docker Deployment Design

## Why Docker

Docker packages the Java runtime, Paper server, configuration, and persistent-volume mapping into a repeatable application definition. On macOS, Docker Desktop runs Linux containers inside a managed Linux VM.

## Compose shape

The implementation is [compose.yaml](../compose.yaml), which includes [compose.minecraft.yaml](../compose.minecraft.yaml) and reads the version pins from [config/versions.env](../config/versions.env). Machine settings come from `.env`, documented in [.env.example](../.env.example). Those files are the reference.

- The image is pinned by tag and digest, with a pinned Minecraft version and Paper build.
- The Java port is published on loopback only. RCON (25575) is never published.
- The EULA is accepted only when the operator sets `MINECRAFT_EULA=TRUE` in `.env`.
- Online mode and the allowlist are on.
- The service uses `restart: unless-stopped`, a two-minute stop grace period, and the `mc-health` check.

Check the configuration with `make config`. A bare `docker compose config` prints the RCON password.

## Directory model

```text
<repository>/
├── compose.yaml
├── compose.minecraft.yaml
├── .env                  # ignored by Git
├── runtime/data/         # ignored; default folder for the world and server data
└── tmp/                  # ignored; test results
```

Backups go to the folder set in `MC_BACKUP_DIR`, from release 0.0.3. Do not store live world data inside this repository outside the Git-ignored `runtime/` folder.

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
