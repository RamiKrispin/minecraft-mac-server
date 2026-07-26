# Architecture Decision Record

## ADR-001 — Paper as the Java server

**Decision:** Use Paper rather than the vanilla server.

**Why:** Paper is a widely used server implementation with operational documentation, plugin support, and performance improvements. Vanilla remains a fallback for maximum behavioral purity.

**Consequence:** Plugins must be reviewed and kept compatible with the pinned Paper/Minecraft version.

## ADR-002 — Docker Compose on macOS

**Decision:** Package the server as a Compose application.

**Why:** Repeatable configuration, explicit volumes, constrained resources, and easier AI-assisted implementation.

**Consequence:** Docker Desktop adds a lightweight Linux VM and its own networking layer. Host port bindings must be reviewed carefully.

## ADR-003 — Tailscale for remote access

**Decision:** Use Tailscale for the private external-access baseline.

**Why:** It avoids public router port forwarding and provides identity-based encrypted connectivity.

**Consequence:** Every remote player must run Tailscale on a supported device, and access policy becomes part of server security.

## ADR-004 — Optional Bedrock bridge

**Decision:** Use Geyser, with Floodgate when Bedrock-only identities should join, to bridge Bedrock clients to the Java server.

**Why:** iPad runs Bedrock Edition, not Java Edition. Geyser translates the protocols.

**Consequence:** Cross-edition behavior is not perfectly identical. The bridge adds UDP exposure, plugin compatibility work, and another update surface.

## ADR-005 — No public access initially

**Decision:** Do not publish the server directly to the Internet in phase one.

**Why:** Public exposure introduces bot scanning, denial-of-service risk, IP disclosure, account abuse, and substantially higher operational burden.
