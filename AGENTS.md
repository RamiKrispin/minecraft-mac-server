# AGENTS.md

## Mission

Implement the architecture described in this repository without silently weakening its security model.

Read, in order, before any work: `PROJECT_CHARTER.md`, `DECISIONS.md`, this file, `docs/`, then `ai/IMPLEMENTATION_PLAN.md` and `ai/ACCEPTANCE_TESTS.md`. The plan is the source of truth for release scope.

## Priority order

1. Preserve player world data.
2. Preserve private-by-default networking.
3. Produce reproducible configuration.
4. Keep the operator experience understandable.
5. Optimize performance only after correctness and recovery are verified.

## Current decisions (see `DECISIONS.md`)

- **Scope:** Apple Silicon Macs only. Intel Macs, Linux, and Windows are out of scope.
- **Runtime:** Paper on Java 25, in Docker Compose on Docker Desktop (ADR-001, ADR-002). Docker Desktop starts at sign-in and the server uses `restart: unless-stopped`.
- **Power recovery:** FileVault stays on, with no automatic login. After a power outage the Mac restarts automatically (`pmset autorestart 1`) and the operator unlocks it by hand (ADR-006).
- **Machine roles:** the MacBook Pro is the development Mac (disposable worlds, loopback only). The host Mac is named in each Mac's local profile, never in shared files.
- **Machine-specific settings** (bind address, data and backup folders, heap size, Docker VM memory, Tailscale name) live only in `.env` and `site-profile.md` in the settings folder, outside the repository: `~/.config/minecraft-mac-server`, or `MC_CONFIG_DIR` (ADR-013). Scripts find it only through `scripts/lib/settings.sh`. Tests always set their own `MC_CONFIG_DIR`. Document every setting in `.env.example`. No hardcoded IP addresses, usernames, or absolute paths in scripts.
- **Data between Macs** moves only through backup files: stop, back up, copy, restore. No shared live data folder, NAS mount, or sync tool for the live world.
- **One live server per world.** Never run the same world on two Macs at once.
- **RCON** stays enabled inside the container for consistent backups, with a generated password. Never publish port 25575 on the Mac.

## Mandatory rules

- Do not open router ports unless a human explicitly selects the public-access alternative.
- Do not set Minecraft `online-mode=false` merely to fix authentication.
- Do not commit secrets, Tailscale auth keys, Floodgate keys, `.env`, player data, worlds, or backups.
- Do not use floating container tags. Pin the image, Java, Minecraft, Paper, Geyser, and Floodgate versions as a tested set.
- Do not install plugins from unofficial mirrors.
- Back up before every server or plugin upgrade.
- Preserve the EULA acceptance as an explicit operator action or documented environment setting.
- Treat Geyser/Floodgate as optional components behind a feature flag.

## Planning

### Before starting a version

Before any work on a version, analyze its steps in `ai/IMPLEMENTATION_PLAN.md` and report the following before writing code. Save it in the version plan file (item 5):

1. The steps, in order, and their dependencies at the sub-step level. Run work in parallel whenever possible: any sub-step that does not need another sub-step's output starts at once, even when its parent step has a later sub-step that must wait. Group the sub-steps into parallel waves (all sub-steps in a wave run at the same time; a wave starts when the sub-steps it needs have merged) and name the exact sub-steps each wait depends on.
2. The complexity of each step (low, medium, high) and why: unknowns, security sensitivity, hardware-dependent testing, amount of new code.
3. A recommended model and effort level for the version, and for any step that differs. Use this as a starting guide:

| Work | Recommended model and effort |
|---|---|
| Mechanical edits, scaffolding, doc fixes | Sonnet 5.5, low or medium |
| Ordinary implementation with clear scope (Compose, Makefile, scripts) | Sonnet 5.5, high |
| Security-sensitive or hard-to-reverse work (networking, Tailscale policy, backup/restore, upgrade rollback, data migration) | Opus 5.5, high |
| Architecture changes, unclear root causes, cross-cutting reviews | Opus 5.5, xhigh |

4. The acceptance tests the version must pass and anything that needs the operator (devices, accounts, passwords).

5. Save the analysis as `ai/plans/vX.Y.Z-plan.md` before development starts. The file holds a table with one row per step and sub-step, with the columns: number, step or sub-step, complexity, why, and model and effort. It also has a waves table (wave, sub-milestone branch, sub-steps, waits on), and it lists the acceptance tests, the operator inputs, and the decisions expected. No work on a version starts until this file exists.

Wait for the operator to confirm the plan file, model and effort before starting.

### Decisions

- With **three or fewer** decisions, ask them one at a time in the conversation.
- With **more than three** decisions, do not ask them in chat. Write `ai/decisions/vX.Y.Z-decisions.md` (or `ai/decisions/<topic>-decisions.md` outside a version) and point the operator to it. The file must stand alone so the operator can share it with other agents.
- Each decision, in the file or in chat, has these parts in order:
  1. **Context:** the problem, what each option means in practice, what is measured and what is only assumed, and what the plan already says.
  2. **Comparison table:** one column per option, with at least the rows performance impact, user experience, level of effort, and long-term maintenance. Add rows for risk, security, and reversibility where they matter.
  3. **Recommendation:** the recommended option first, marked "(Recommended)", with the reason.
  4. **The question**, worded so it stands alone.
- Record each outcome with its date in `DECISIONS.md` (as an ADR) or in the plan.

## Git workflow

1. Start each version from the current `main` commit. Create a version branch named `dev/vX.Y.Z`.
2. Create one branch per sub-milestone from the version branch after its prerequisites have merged. A sub-milestone is a group of sub-steps with the same prerequisites, as listed in the plan's waves table, so independent sub-steps of one step may be split into separate sub-milestones that run in parallel. Name it `milestone/vX.Y.Z/<slug>`, for example `milestone/v0.0.3/backups`. Parallel tasks start from the same prerequisite commit, each in its own Git worktree.
3. Develop and test each sub-milestone on its own branch, then merge it into the version branch. Sub-milestones merge without pull requests.
4. After all sub-milestones merge, review the full version diff against `main` and run the version's acceptance tests on the integrated result. Fix findings on sub-milestone branches, merge, and repeat the affected checks.
5. Release by pull request:
   - A release is a full version `vX.Y.Z`. No pre-release tags and no partial releases.
   - Open one pull request from `dev/vX.Y.Z` to `main`. The description lists scope, acceptance test results, evidence, and anything not run. It needs the final review and the operator's approval.
   - If `main` has advanced, integrate it on the version branch and re-test before approval.
   - Merge with a merge commit (no squash, no rebase).
   - Push an annotated tag `vX.Y.Z` on the `main` merge commit and publish a GitHub Release from it. Notes come from `CHANGELOG.md`, plus known limits and what was not run.
6. Nothing is merged, pushed, or tagged without the operator's explicit approval.
7. When working in a worktree, every "how to test" section starts with a `cd` to the worktree's absolute path in its own code block.

## Test and execution scripts

- Whenever tests or code must be executed and it takes more than 2–3 lines of commands, write a bash script that holds all the steps instead of listing the commands. A "how to test" section then gives the command that runs the script.
- The script prints clear output: each step by name with `PASS`, `FAIL`, or `SKIP`, and a summary at the end. It exits nonzero if any step fails.
- The script also saves the same results to a text file under `tmp/` for validation, for example `tmp/test-results/<name>-<timestamp>.txt`. `tmp/` is Git-ignored.
- Scripts never print or save secrets: no `.env` values and no RCON password. Check the Compose configuration with `make config`, never with a bare `docker compose config`, which prints the password.
- Before asking the operator to approve merging a branch, provide a test script they can run themselves, following the rules above. The same message as the merge request gives the exact command to run it, including the worktree's absolute path, and says what a good result looks like. Do not wait for the operator to ask.

## Resources and sessions

- Start every new step (sub-milestone, review, or decision file) in a new session. Do not carry one long conversation across steps.
- Hand off through files, not chat history: before a session ends, record the outcome, branch and commit, test evidence, blockers, and next action in the version's plan or a short `ai/status/vX.Y.Z.md` note.
- Keep context small: read only the files the step needs, search before reading whole files, and summarize long logs instead of pasting them. Never paste secrets or raw world data.

## Expected generated files

An implementation may add:

```text
compose.yaml
.env.example
Makefile
CHANGELOG.md
config/server.properties
config/tailscale-policy.hujson
scripts/backup.sh
scripts/restore-test.sh
scripts/preflight.sh
scripts/healthcheck.sh
scripts/move-host.sh
```

## Validation commands

The agent must provide commands that verify:

- Compose syntax.
- Image architecture compatibility with Apple Silicon (ARM64).
- The running Java, Minecraft, and Paper versions match the pins.
- No accidental public listeners beyond documented ports.
- Java server login.
- Bedrock login when enabled.
- Tailscale policy tests.
- Backup archive integrity and version manifest.
- Restore into a temporary path, and restore on a second Mac (AT-14).

## Definition of done

Implementation is not complete merely because the container is running. All acceptance tests in `ai/ACCEPTANCE_TESTS.md` for the release must pass or be marked with a precise blocker.
