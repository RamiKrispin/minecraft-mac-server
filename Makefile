# Thin wrappers. Only up and data-init start the server, through the start gate
# in scripts/server.sh.
# restore-test starts only a separate private test server (scripts/restore-test.sh).
# No target writes repository files. "settings", "settings-migrate", and "profile"
# write this Mac's own files in the settings folder: ~/.config/minecraft-mac-server,
# or MC_CONFIG_DIR (scripts/lib/settings.sh).
# Only "backup-schedule" and "backup-unschedule" add or remove a per-user
# LaunchAgent (~/Library/LaunchAgents), without sudo.
# Only "host-power" changes a Mac setting (AC power sleep and restart, with sudo),
# and only on a Mac whose profile role is host.
# Run from the repository root. Compatible with GNU make 3.81 (macOS).

.DEFAULT_GOAL := help

# "config" and "versions" must be phony: config/ is also a directory.
.PHONY: help preflight profile test config versions host-power up data-init stop logs inspect restore-test restore
.PHONY: health settings settings-migrate world-claim move-status

VERSIONS_FILE := config/versions.env

help:
	@echo "Targets:"
	@echo "  make preflight  Check whether this Mac is ready (scripts/preflight.sh)"
	@echo "  make settings   Show the settings folder (~/.config/minecraft-mac-server, or MC_CONFIG_DIR) and create a missing .env in it"
	@echo "  make settings-migrate  Copy the .env and profile of an older release from this checkout (FROM=<folder>: another one)"
	@echo "                  'make settings-migrate DRY_RUN=1' shows what would be copied"
	@echo "  make profile    Write the detected rows of site-profile.md in the settings folder"
	@echo "  make test       Test preflight and host-power in temporary folders (results in tmp/test-results/)"
	@echo "  make host-power Set sleep never and restart after power failure on a host Mac (sudo)"
	@echo "                  'make host-power DRY_RUN=1' shows the change and applies nothing"
	@echo "  make data-init  First run only: create the data folder and a new world, then stop"
	@echo "  make world-claim  Once, on a Mac that ran its world before 0.1.1: record that this Mac runs it"
	@echo "  make world-recover  Emergency only, when the other Mac is lost or the record is damaged: repair the record,"
	@echo "                  or restore BACKUP=<file>, and let this Mac run the world"
	@echo "  make move-status  Read-only: may this Mac run its world, and the next step of a move"
	@echo "  make move-out TO=<code> SIGN=\"X Y Z\" SIGN_TEXT=\"words\"   Old Mac: prove a backup, then give"
	@echo "                  the world up for the Mac that printed the code (DRY_RUN=1 changes nothing)"
	@echo "  make move-cancel  Old Mac: take the world back (after the handoff: RELEASE=<file>)"
	@echo "  make up         Start the server through the start gate, wait until it is ready"
	@echo "  make stop       Stop the server cleanly and confirm the world save"
	@echo "  make logs       Follow the server log"
	@echo "  make inspect    Read-only report on the data folder, the world, and the server"
	@echo "  make health     Read-only check of the running server and its backups (PASS, WARN, or FAIL)"
	@echo "  make backup     Back up the world and settings to MC_BACKUP_DIR, check it, prune old ones"
	@echo "                  'make backup LABEL=pre-upgrade-v0.0.4' names one that is never pruned"
	@echo "  make backups    List the backups, their versions, and whether they are intact"
	@echo "  make backup-verify BACKUP=<file>  Check one backup file by file"
	@echo "  make restore-test  Prove the newest backup (or BACKUP=<file>) loads, in a separate private server"
	@echo "  make restore BACKUP=<file>  Put a backup back as the live world; keeps the current folder"
	@echo "  make move-prepare  New Mac: start a move to this Mac, and print the code that the old Mac needs"
	@echo "  make move-in FROM=<user>@<old-mac>.local   New Mac: fetch the files of the move, check them, and put"
	@echo "                  the world in place (BACKUP=<file>: from a drive or folder; DRY_RUN=1 changes nothing)"
	@echo "  make move-abort  New Mac: give the move up, and write the release file for the old Mac"
	@echo "  make backup-schedule    Back up every 6 hours while the server runs (a LaunchAgent, no sudo)"
	@echo "                          'make backup-schedule DRY_RUN=1' shows it and installs nothing"
	@echo "  make backup-unschedule  Remove the schedule; keeps every backup"
	@echo "  make backup-schedule-status  Read-only: installed, loaded, and the last scheduled result"
	@echo "  make players    Read-only: the allowlist, the operators, and who is online"
	@echo "  make player-add NAME=<name>     Let a Java account join (running server)"
	@echo "  make player-remove NAME=<name>  Take it off the allowlist, with operator rights; disconnects it"
	@echo "  make op-add NAME=<name>         Make an allowlisted player an operator"
	@echo "  make op-remove NAME=<name>      Take operator rights away"
	@echo "  make config     Validate the Compose configuration without starting anything"
	@echo "  make versions   Print the pinned versions ($(VERSIONS_FILE))"
	@echo "  make help       Show this help (default)"

preflight:
	@./scripts/preflight.sh

settings:
	@./scripts/settings.sh init

settings-migrate:
	@./scripts/settings.sh migrate $(if $(DRY_RUN),--dry-run) $(if $(FROM),--from "$(FROM)")

profile:
	@./scripts/preflight.sh --write-profile

test:
	@./scripts/test-preflight.sh

# --quiet keeps the resolved configuration, including secrets from .env,
# off the screen. The loop stops a shell variable or .env line from silently
# overriding a version pin.
config:
	@test -f compose.yaml || { echo "error: compose.yaml not found in the repository root." >&2; exit 1; }
	@. ./scripts/lib/settings.sh; settings_ready . || { echo "error: $$SETTINGS_WHY" >&2; echo "$$SETTINGS_FIX" >&2; exit 1; }
	@test -f $(VERSIONS_FILE) || { echo "error: $(VERSIONS_FILE) not found. It is the tracked file that records the version pins." >&2; exit 1; }
	@. ./scripts/lib/settings.sh; for key in $$(sed -n 's/^\([A-Z0-9_]*\)=.*/\1/p' $(VERSIONS_FILE)); do \
		if printenv "$$key" >/dev/null || grep -Eq "^[[:space:]]*(export[[:space:]]+)?$$key[[:space:]]*[=:]" "$$SETTINGS_ENV"; then \
			echo "error: $$key is set in your shell or .env and would override the pin in $(VERSIONS_FILE). Remove it." >&2; \
			exit 1; \
		fi; \
	done
	@. ./scripts/lib/settings.sh; settings_compose config --quiet
	@echo "Compose configuration is valid."

# Refuses unless the Mac role in site-profile.md is host. DRY_RUN=1 shows
# the change only. (A "--dry-run" after make would be read as make's own -n.)
host-power:
	@./scripts/host-power.sh $(if $(DRY_RUN),--dry-run)

# Server lifecycle (scripts/server.sh). UP_TIMEOUT=<seconds> changes how long
# up and data-init wait for the server to become healthy (default 600).
up:
	@./scripts/server.sh up

data-init:
	@./scripts/server.sh data-init

stop:
	@./scripts/server.sh stop

logs:
	@./scripts/server.sh logs

inspect:
	@./scripts/server.sh inspect

# May this Mac run its world? (scripts/world.sh, ADR-014)
world-claim:
	@./scripts/world.sh claim

move-status:
	@./scripts/world.sh status

# The old Mac's side of a move (scripts/move-out.sh). It reads TO, SIGN,
# SIGN_TEXT, RELEASE, and DRY_RUN from the environment; make passes its
# command-line variables there.
.PHONY: move-out move-cancel
move-out:
	@./scripts/move-out.sh out

move-cancel:
	@./scripts/move-out.sh cancel

# Health (scripts/healthcheck.sh). Read-only, and only when you run it (ADR-011).
health:
	@./scripts/healthcheck.sh

# Backups (scripts/backup.sh). The server may be running or stopped.
.PHONY: backup backups backup-verify
backup:
	@./scripts/backup.sh backup $(if $(LABEL),"$(LABEL)")

backups:
	@./scripts/backup.sh list

backup-verify:
	@test -n "$(BACKUP)" || { echo "error: name the backup: make backup-verify BACKUP=<file>. 'make backups' lists them." >&2; exit 2; }
	@./scripts/backup.sh verify "$(BACKUP)"

# Scheduled backups (scripts/backup-schedule.sh, ADR-008). DRY_RUN=1 shows the
# change only.
.PHONY: backup-schedule backup-unschedule backup-schedule-status
backup-schedule:
	@./scripts/backup-schedule.sh install $(if $(DRY_RUN),--dry-run)

backup-unschedule:
	@./scripts/backup-schedule.sh uninstall $(if $(DRY_RUN),--dry-run)

backup-schedule-status:
	@./scripts/backup-schedule.sh status

# The emergency way past the block on play (scripts/recover.sh, ADR-014). It reads
# BACKUP and ALLOW_VERSION_CHANGE from the environment.
.PHONY: world-recover
world-recover:
	@./scripts/recover.sh

# Restore. The scripts read BACKUP, SIGN, SIGN_TEXT, ALLOW_VERSION_CHANGE, and
# UP_TIMEOUT from the environment; make passes its command-line variables there.
restore-test:
	@./scripts/restore-test.sh

restore:
	@./scripts/restore.sh

# Players (scripts/players.sh, ADR-012). NAME counts only when it is given on the
# make command line, never from the shell's environment. It is passed on as plain
# text through the environment, so neither make nor the shell runs any part of it.
ifeq ($(origin NAME),command line)
override NAME := $(value NAME)
else
override NAME :=
endif
export NAME

.PHONY: players player-add player-remove op-add op-remove
players:
	@./scripts/players.sh list

player-add:
	@./scripts/players.sh add "$$NAME"

player-remove:
	@./scripts/players.sh remove "$$NAME"

op-add:
	@./scripts/players.sh op-add "$$NAME"

op-remove:
	@./scripts/players.sh op-remove "$$NAME"

versions:
	@test -f $(VERSIONS_FILE) || { echo "error: $(VERSIONS_FILE) not found. It is the tracked file that records the version pins." >&2; exit 1; }
	@grep -Ev '^[[:space:]]*(#|$$)' $(VERSIONS_FILE)

# The new Mac's side of a move (scripts/move-in.sh, ADR-014). It reads FROM,
# BACKUP, and DRY_RUN from the environment; make passes its command-line
# variables there.
.PHONY: move-prepare move-in move-abort
move-prepare:
	@./scripts/move-in.sh prepare

move-in:
	@./scripts/move-in.sh in

move-abort:
	@./scripts/move-in.sh abort
