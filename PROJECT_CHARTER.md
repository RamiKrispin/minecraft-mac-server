# Project Charter

## Overview

Build a secure, maintainable Minecraft server hosted on a Mac for a small trusted group. The system must be understandable to an operator who can program but has not previously administered Minecraft or Docker.

## Goals

1. Support Java Edition players on macOS, Windows, and Linux.
2. Optionally support Bedrock players, including iPad, through Geyser/Floodgate.
3. Allow play on the same Wi-Fi without Internet exposure.
4. Allow private external play through Tailscale without router port forwarding.
5. Provide repeatable deployment, backup, update, recovery, and troubleshooting procedures.
6. Make the specification actionable by an AI coding agent.

## Non-goals

- A large public server or commercial hosting business.
- DDoS-resistant public Internet service.
- Unreviewed modpacks or arbitrary plugins.
- Kubernetes, multi-region deployment, or high availability.
- Circumventing platform restrictions on game consoles.

## Principles

- **Private by default.** No public port forwarding in the baseline.
- **Least privilege.** Only required ports, users, files, and devices receive access.
- **Recoverability over cleverness.** Backups and restore tests take priority over exotic optimization.
- **Version pinning.** Avoid floating `latest` tags in production.
- **Observable operation.** Health, logs, disk, and backup status must be inspectable.
- **Simple first.** One server process, one persistent data volume, no proxy tier unless required later.

## Success criteria

- A Java client on the LAN can join and play for 30 minutes without errors.
- A remote Java client can join only while authenticated to the approved Tailscale network.
- An unapproved Tailscale identity cannot reach the Minecraft ports.
- When Bedrock support is enabled, an iPad can join using its Bedrock client.
- The server survives a container restart without losing the world.
- A backup can restore the world to a clean test directory.
- Setup and recovery can be followed by a new operator using only this repository.
