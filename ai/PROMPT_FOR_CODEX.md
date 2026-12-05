# Suggested Codex Implementation Prompt

Implement the Minecraft-on-macOS project described in this repository.

Read, in order: `PROJECT_CHARTER.md`, `DECISIONS.md`, `AGENTS.md`, all files under `docs/`, then `ai/IMPLEMENTATION_PLAN.md` and `ai/ACCEPTANCE_TESTS.md`.

Begin with host readiness (`0.0.1`). Use the blank `config/site-profile.example.md` as the version-controlled template. Copy it to `config/site-profile.md` if the operator has no local profile yet. Confirm Git ignores the local copy before filling in operator-provided values. Leave unknown inputs blank and keep credentials out of both files.

Generate a secure, pinned Docker Compose implementation for Apple Silicon macOS. Keep Geyser/Floodgate behind an explicit feature switch. Do not configure public router forwarding. Provide a Makefile and scripts for preflight, start, stop, logs, backup, restore test, and security validation.

After changes, report:

1. Files created or changed.
2. Security-sensitive choices.
3. Commands to run.
4. Acceptance tests passed.
5. Remaining human actions or blockers.
