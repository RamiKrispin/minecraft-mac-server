# AGENTS.md

## Mission

Implement the architecture described in this repository without silently weakening its security model.

## Priority order

1. Preserve player world data.
2. Preserve private-by-default networking.
3. Produce reproducible configuration.
4. Keep the operator experience understandable.
5. Optimize performance only after correctness and recovery are verified.

## Mandatory rules

- Do not open router ports unless a human explicitly selects the public-access alternative.
- Do not set Minecraft `online-mode=false` merely to fix authentication.
- Do not commit secrets, Tailscale auth keys, Floodgate keys, player data, or world backups.
- Do not use floating container tags in the final implementation.
- Do not install plugins from unofficial mirrors.
- Back up before every server or plugin upgrade.
- Preserve the EULA acceptance as an explicit operator action or documented environment setting.
- Treat Geyser/Floodgate as optional components behind a feature flag.

## Expected generated files

An implementation may add:

```text
compose.yaml
.env.example
Makefile
config/server.properties
config/tailscale-policy.hujson
scripts/backup.sh
scripts/restore-test.sh
scripts/preflight.sh
scripts/healthcheck.sh
```

## Validation commands

The agent must provide commands that verify:

- Compose syntax.
- Image architecture compatibility with Apple Silicon.
- No accidental public listeners beyond documented ports.
- Java server login.
- Bedrock login when enabled.
- Tailscale policy tests.
- Backup archive integrity.
- Restore into a temporary path.

## Definition of done

Implementation is not complete merely because the container is running. All acceptance tests in `ai/ACCEPTANCE_TESTS.md` must pass or be marked with a precise blocker.
