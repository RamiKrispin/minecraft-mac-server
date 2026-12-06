# 3. Architecture

## Logical architecture

```mermaid
flowchart LR
    subgraph Clients
      JLAN[Java client on LAN]
      JREM[Remote Java client]
      B[Bedrock client: iPad/mobile]
    end

    subgraph Access
      LAN[Home LAN]
      TS[Tailscale encrypted network]
    end

    subgraph Mac[macOS host]
      FW[macOS firewall]
      DD[Docker Desktop networking]
      P[Paper server\nTCP 25565]
      G[Optional Geyser/Floodgate\nUDP 19132]
      V[(Persistent data volume)]
      BK[Backup job]
    end

    JLAN --> LAN --> FW
    JREM --> TS --> FW
    B --> LAN
    B -. remote where Tailscale client is supported .-> TS
    FW --> DD --> P
    FW --> DD --> G --> P
    P --> V
    G --> V
    BK --> V
    BK --> O[(External backup destination)]
```

## Deployment units

### Required

1. **Minecraft container** — Paper server and its persistent data directory.
2. **Host Tailscale agent** — runs on macOS, not necessarily inside Compose.
3. **Backup mechanism** — container or host script, with a destination separate from the live volume.

### Optional

- Geyser plugin.
- Floodgate plugin.
- Lightweight metrics exporter.
- Log rotation or centralized log shipping.

## Network interfaces

| Purpose | Protocol | Default port | Baseline exposure |
|---|---:|---:|---|
| Java clients | TCP | 25565 | LAN and approved Tailscale devices |
| Bedrock bridge | UDP | 19132 | LAN and approved Tailscale devices when enabled |
| RCON | TCP | 25575 | Enabled inside the container only; never published on the Mac |
| Query protocol | UDP | 25565 | Disabled unless specifically required |

## Trust boundaries

```mermaid
flowchart TB
    U[Untrusted Internet] -->|No direct route in baseline| R[Home router]
    R --> L[Trusted home LAN]
    ID[Identity provider + MFA] --> T[Tailscale control plane]
    T --> TN[Approved tailnet devices]
    L --> H[Mac host boundary]
    TN --> H
    H --> C[Container boundary]
    C --> D[World and plugin data]
```

The home LAN is not automatically safe: guests, compromised smart devices, and weak Wi-Fi credentials can still create risk. The Minecraft whitelist remains enabled even on the LAN.

## Data flow for remote Java player

```mermaid
sequenceDiagram
    participant P as Friend's computer
    participant I as Identity provider
    participant T as Tailscale
    participant M as Mac
    participant S as Paper
    P->>I: Sign in with MFA
    I-->>T: Authenticated identity
    T->>T: Evaluate tailnet policy
    P->>M: Encrypted connection to TCP 25565
    M->>S: Docker port forwarding
    S->>S: Minecraft account and whitelist checks
    S-->>P: Join world
```
