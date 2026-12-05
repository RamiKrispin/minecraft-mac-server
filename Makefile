# Thin wrappers. No target starts containers or changes the Mac.
# Run from the repository root. Compatible with GNU make 3.81 (macOS).

.DEFAULT_GOAL := help

# "config" and "versions" must be phony: config/ is also a directory.
.PHONY: help preflight config versions

VERSIONS_FILE := config/versions.env

help:
	@echo "Targets:"
	@echo "  make preflight  Check whether this Mac is ready (scripts/preflight.sh)"
	@echo "  make config     Validate the Compose configuration without starting anything"
	@echo "  make versions   Print the pinned versions ($(VERSIONS_FILE))"
	@echo "  make help       Show this help (default)"

preflight:
	@./scripts/preflight.sh

# --quiet keeps the resolved configuration, including secrets from .env,
# off the screen.
config:
	@test -f compose.yaml || { echo "error: compose.yaml not found in the repository root." >&2; exit 1; }
	@test -f .env || { echo "error: .env not found. Run 'cp .env.example .env', then fill in the required values." >&2; exit 1; }
	@docker compose config --quiet
	@echo "Compose configuration is valid."

versions:
	@test -f $(VERSIONS_FILE) || { echo "error: $(VERSIONS_FILE) not found. It is the tracked file that records the version pins." >&2; exit 1; }
	@grep -Ev '^[[:space:]]*(#|$$)' $(VERSIONS_FILE)
