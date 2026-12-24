# 6. Docker Deployment Design

## Why Docker

Docker packages the Java runtime, Paper server, configuration, and persistent-volume mapping into a repeatable application definition. On macOS, Docker Desktop runs Linux containers inside a managed Linux VM.

## Compose shape

The implementation is [compose.yaml](../compose.yaml), which includes [compose.minecraft.yaml](../compose.minecraft.yaml) and reads the version pins from [config/versions.env](../config/versions.env). Machine settings come from `.env`, documented in [.env.example](../.env.example). Those files are the reference.

- The image is pinned by tag and digest, with a pinned Minecraft version and Paper build.
- The Java port is published on loopback only (`127.0.0.1`) until a host Mac is set up for the home network in 0.2.0. RCON (25575) is never published.
- RCON stays enabled inside the container. The image generates a new random password at every start, so no password is kept in `.env`, Compose, or `docker inspect`.
- The EULA is accepted only when the operator sets `MINECRAFT_EULA=TRUE` in `.env`.
- Online mode and the allowlist are on.
- The service uses `restart: unless-stopped`, a two-minute stop grace period, and the `mc-health` check.

Check the configuration with `make config`. It prints nothing but the verdict, which keeps any `.env` value off the screen.

## Start gate

`make up` (and `make data-init`) never start the container on trust. Both run these steps in order and stop at the first failure:

1. No Compose override is in play: no `compose.override.yaml` (or `.yml`, or a `docker-compose` file) next to `compose.yaml`, no `COMPOSE_FILE`, `COMPOSE_PROJECT_NAME`, or `COMPOSE_ENV_FILES` in the shell, and no `COMPOSE_` setting in `.env`. This comes first because an override would change which data folder the next steps check.
2. The resolved configuration has one service, one mounted folder, and one published port on a bind address that is not a wildcard.
3. The data folder check: `make up` needs the saved world (see the data folder rule below); `make data-init` needs a missing or empty folder.
4. Preflight must pass. It also fails when a version pin is overridden in `.env` or the shell.
5. No other running container uses the data folder.
6. The container is created without starting. Then the real container is inspected, not the printed configuration: its project, the pinned image by digest and `linux/arm64`, its own bridge network, not privileged, port bindings of exactly TCP 25565 on the configured bind address, exactly the data folder mounted on `/data`, Paper, Minecraft, and Java as pinned, the world name, online mode, the allowlist and its enforcement on, and no RCON password.
7. Only then does the container start. If a check fails, the container is removed before it ever ran, and the command exits with an error. After the start, `make up` waits until the server is healthy, checks the ports Docker really published, the versions the server reports, and the online mode and allowlist settings in `server.properties`, and prints `ready:`.

If the server is already running, `make up` checks the running container the same way and does not restart it.

The gate reads only the labels, image, network, ports, mounts, and the names of the container's variables (with the values of the version settings only), so it prints no secret.

## Data folder rule

The folder named by `MC_DATA_DIR` is mounted into the container, and Compose never creates it. If the path is wrong or a drive is unplugged, the start fails instead of silently making an empty world. The world name is fixed in Compose (`world`) and is not a machine setting. A new world is created only by `make data-init`, an explicit operator action. On a folder that holds other files but no world, `make data-init` refuses: the image changes the owner of every file in the folder it mounts.

## Directory model

```text
<repository>/
├── compose.yaml
├── compose.minecraft.yaml
├── runtime/data/         # ignored; default folder for the world and server data
└── tmp/                  # ignored; test results

~/.config/minecraft-mac-server/    # or MC_CONFIG_DIR; outside the repository
├── .env                  # machine settings
└── site-profile.md       # profile of this Mac
```

The scripts pass that `.env` to Compose with `--env-file`. Use the `make` commands: a plain `docker compose` command does not find it.

Backups go to the folder set in `MC_BACKUP_DIR`, from release 0.0.3. Do not store live world data inside this repository outside the Git-ignored `runtime/` folder.

## Resource sizing

Start with 4 GB Java memory for a small server on a 16 GB Mac. Increase only after observing memory pressure and ensuring macOS and Docker Desktop retain enough memory. Avoid allocating nearly all host RAM to Java; doing so can trigger swap and make both the game and Mac slower.

## macOS host settings

- Keep the Mac connected to power.
- Disable sleep while the server should be available, and restart after a power failure. `make host-power` sets both ([operations](08-operations.md#host-power-settings)).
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
