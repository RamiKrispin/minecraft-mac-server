# Minecraft Server on macOS — Architecture and Implementation Specification

> Status: Architecture baseline  
> Last validated: 2026-07-25  
> Intended audience: A programmer who is new to Minecraft server administration and Docker.

This repository is the single source of truth for building and operating a private Minecraft server on a Mac. It is written both for a human operator and for an AI coding agent such as Codex.

## Recommended baseline

- **Host:** Apple Silicon Mac with an SSD and at least 16 GB total RAM.
- **Core server:** Paper, running Minecraft: Java Edition.
- **Deployment:** Docker Compose.
- **Local access:** Mac LAN address on TCP `25565`.
- **Private external access:** Tailscale; no router port forwarding.
- **Bedrock/iPad access:** Optional Geyser and Floodgate plugins, using UDP `19132`.
- **Public community access:** Out of scope for the initial deployment.
- **Backups:** Automated, versioned, and periodically restored in a test procedure.

## Start here

1. [Project charter](PROJECT_CHARTER.md)
2. [Minecraft fundamentals](docs/01-minecraft-fundamentals.md)
3. [Requirements](docs/02-requirements.md)
4. [Architecture](docs/03-architecture.md)
5. [Networking and Tailscale](docs/04-networking-and-tailscale.md)
6. [Player clients and compatibility](docs/05-player-clients.md)
7. [Docker deployment](docs/06-docker-deployment.md)
8. [Security](docs/07-security.md)
9. [Operations](docs/08-operations.md)
10. [Troubleshooting](docs/09-troubleshooting.md)
11. [Maintenance](docs/10-maintenance.md)
12. [Implementation roadmap](ai/IMPLEMENTATION_PLAN.md)
13. [Instructions for coding agents](AGENTS.md)

## Use it for your own server

Clone or fork the repository; it holds no personal settings. `make settings` creates yours in `~/.config/minecraft-mac-server/`, outside the repository (`MC_CONFIG_DIR` picks another folder). Then follow [From a fresh clone to the first join](docs/08-operations.md#from-a-fresh-clone-to-the-first-join).

## Repository layout

```text
.
├── README.md
├── PROJECT_CHARTER.md
├── AGENTS.md
├── DECISIONS.md
├── docs/
├── ai/
├── config/
├── diagrams/
└── scripts/
```

## What is not automated yet

The files under `config/` are reference templates, not a claim that a running server has already been provisioned. The implementation agent must pin compatible versions, generate secrets locally, validate plugin compatibility, and execute the acceptance tests.

## Authoritative references

- Minecraft Java server: https://www.minecraft.net/en-us/download/server
- Minecraft editions: https://www.minecraft.net/en-us/article/java-or-bedrock-edition
- Paper documentation: https://docs.papermc.io/paper/
- Geyser documentation: https://geysermc.org/wiki/geyser/
- Floodgate documentation: https://geysermc.org/wiki/floodgate/
- Tailscale documentation: https://tailscale.com/docs/
- Docker Desktop networking: https://docs.docker.com/desktop/features/networking/
