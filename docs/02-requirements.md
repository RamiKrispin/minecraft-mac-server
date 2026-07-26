# 2. Requirements

## Functional requirements

- FR-1: Start, stop, and restart the server using one documented command.
- FR-2: Persist world data across container recreation.
- FR-3: Permit approved Java players on the LAN.
- FR-4: Permit approved remote players through Tailscale.
- FR-5: Deny unapproved remote identities.
- FR-6: Maintain a Minecraft whitelist for private operation.
- FR-7: Produce scheduled backups and an on-demand backup.
- FR-8: Restore a backup into a test directory.
- FR-9: Optionally allow Bedrock clients through Geyser/Floodgate.
- FR-10: Provide understandable logs and health status.

## Non-functional requirements

- NFR-1: No public router port forwarding in the baseline.
- NFR-2: No committed credentials or private keys.
- NFR-3: All major component versions are pinned.
- NFR-4: The Mac must remain usable for its intended purpose under configured resource limits.
- NFR-5: Routine maintenance requires no Minecraft internals knowledge.
- NFR-6: Recovery instructions are tested, not merely documented.

## Hardware guidance

For a small private server of roughly 2–10 active players:

- Apple Silicon strongly preferred.
- 16 GB Mac RAM recommended; allocate about 4–6 GB to the Minecraft Java heap initially.
- At least 20 GB free SSD space for the server, logs, growth, and local backup staging.
- Wired Ethernet preferred for the host, although Wi-Fi can work.
- Prevent automatic sleep while hosting.

Memory is not a direct player-count formula. View distance, simulation distance, world exploration, entities, plugins, and farms can matter more than a simple headcount.

## Software prerequisites

- Supported macOS release.
- Docker Desktop or a deliberately selected alternative container runtime.
- Tailscale on the Mac and each remote supported client.
- Minecraft Java Edition for Java players.
- Minecraft Bedrock Edition for iPad and other Bedrock players.
- Git for versioning the configuration repository.

## Decisions required before implementation

1. Exact Mac model and total RAM.
2. Expected concurrent players.
3. Java-only or Java plus Bedrock.
4. LAN-only or LAN plus Tailscale.
5. Desired backup destination: external disk, NAS, or encrypted cloud sync.
6. Planned operating hours: on-demand or 24/7.

## Acceptance criteria

Each requirement maps to a test in `../ai/ACCEPTANCE_TESTS.md`.
