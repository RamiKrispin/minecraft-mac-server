# 4. Networking and Tailscale

## Same Wi-Fi access

A Java player on the home network connects to the Mac's LAN address, such as `192.168.1.50:25565`. Reserve the Mac's address in the router's DHCP configuration so it does not change unexpectedly.

For Bedrock through Geyser, the player uses the Mac's LAN address and UDP port `19132`.

Do not use the Mac's changing Wi-Fi address as documentation. Record a hostname or DHCP reservation.

## Private external access

Tailscale creates an encrypted network among approved devices. It normally avoids inbound router port forwarding. Remote players connect to the Mac's Tailscale name or Tailscale IP.

### Risks

- Compromise of the identity provider or a user account.
- A compromised approved endpoint.
- Overly broad access policy.
- Stale devices that remain authorized.
- Dependence on Tailscale's coordination/control service.
- A relay path may be used when direct peer-to-peer connectivity is unavailable, potentially increasing latency.
- Incorrect host port bindings can expose services more broadly than intended on the LAN.

### Controls

- Require MFA on the identity provider.
- Use individual accounts; do not share one login.
- Remove old devices promptly.
- Use device approval or key expiry where appropriate.
- Restrict access to only the Mac and only required ports.
- Keep the Minecraft whitelist enabled.
- Audit the tailnet device list and policy periodically.

## Illustrative Tailscale policy

Tailscale policy syntax evolves. Treat this as a design example and validate against current documentation before deployment.

```jsonc
{
  "groups": {
    "group:minecraft-players": [
      "friend1@example.com",
      "friend2@example.com"
    ]
  },
  "tagOwners": {
    "tag:minecraft-server": ["autogroup:admin"]
  },
  "grants": [
    {
      "src": ["group:minecraft-players"],
      "dst": ["tag:minecraft-server"],
      "ip": ["tcp:25565", "udp:19132"]
    }
  ],
  "tests": [
    {
      "src": "friend1@example.com",
      "accept": ["tag:minecraft-server:25565"]
    }
  ]
}
```

Remove UDP `19132` when Bedrock support is disabled. Prefer a stable tagged server identity over allowing an entire subnet.

## Docker port binding warning

Docker Desktop documents that `-p` commonly listens on all host interfaces by default. That can make a service reachable from the LAN even when the operator intended only localhost. The implementation must inspect listeners and deliberately choose bindings.

A practical baseline is:

- Permit LAN access: publish `25565:25565` and rely on host firewall plus whitelist.
- Tailscale-only access: where supported and tested, bind specifically to the Mac's Tailscale address; otherwise use host firewall rules to limit the listener.
- Do not assume a container firewall alone protects the macOS host.

## Cost and source model

Tailscale is a commercial service with a free personal tier and paid plans. Pricing and limits can change, so confirm the current plan before onboarding players. Tailscale's clients and WireGuard-based data plane contain open-source components, while the hosted coordination/control service is proprietary. Headscale is an independent open-source control-server alternative, but it increases administration and is not the baseline recommendation.

## Public port forwarding alternative

Only select this for players who cannot install Tailscale or for a deliberately public server. It exposes the home IP and Minecraft listener to Internet scanning and denial-of-service traffic. A small home server cannot be made meaningfully DDoS-resistant through configuration alone.

## Sources

- https://tailscale.com/pricing
- https://tailscale.com/docs/concepts/what-is-tailscale
- https://tailscale.com/docs/features/access-control/
- https://docs.docker.com/desktop/features/networking/
