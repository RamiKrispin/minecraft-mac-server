# Thin wrappers. No target starts containers or changes the Mac.
# Only "profile" writes repository files (config/site-profile.md and its backup).
# Run from the repository root. Compatible with GNU make 3.81 (macOS).

.DEFAULT_GOAL := help

# "config" and "versions" must be phony: config/ is also a directory.
.PHONY: help preflight profile test config versions

VERSIONS_FILE := config/versions.env

help:
	@echo "Targets:"
	@echo "  make preflight  Check whether this Mac is ready (scripts/preflight.sh)"
	@echo "  make profile    Write the detected rows of config/site-profile.md"
	@echo "  make test       Test preflight validation in temporary folders"
	@echo "  make config     Validate the Compose configuration without starting anything"
	@echo "  make versions   Print the pinned versions ($(VERSIONS_FILE))"
	@echo "  make help       Show this help (default)"

preflight:
	@./scripts/preflight.sh

profile:
	@./scripts/preflight.sh --write-profile

test:
	@./scripts/test-preflight.sh

# --quiet keeps the resolved configuration, including secrets from .env,
# off the screen. The loop stops a shell variable or .env line from silently
# overriding a version pin.
config:
	@test -f compose.yaml || { echo "error: compose.yaml not found in the repository root." >&2; exit 1; }
	@test -f .env || { echo "error: .env not found. Run 'cp .env.example .env', then fill in the required values." >&2; exit 1; }
	@test -f $(VERSIONS_FILE) || { echo "error: $(VERSIONS_FILE) not found. It is the tracked file that records the version pins." >&2; exit 1; }
	@for key in $$(sed -n 's/^\([A-Z0-9_]*\)=.*/\1/p' $(VERSIONS_FILE)); do \
		if printenv "$$key" >/dev/null || grep -Eq "^[[:space:]]*(export[[:space:]]+)?$$key[[:space:]]*[=:]" .env; then \
			echo "error: $$key is set in your shell or .env and would override the pin in $(VERSIONS_FILE). Remove it." >&2; \
			exit 1; \
		fi; \
	done
	@docker compose config --quiet
	@echo "Compose configuration is valid."

versions:
	@test -f $(VERSIONS_FILE) || { echo "error: $(VERSIONS_FILE) not found. It is the tracked file that records the version pins." >&2; exit 1; }
	@grep -Ev '^[[:space:]]*(#|$$)' $(VERSIONS_FILE)
