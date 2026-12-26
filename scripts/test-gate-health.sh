#!/bin/bash
# Merge check for v0.1.0 steps 2.1 to 2.4: the release number, the allowlist
# checks in the start gate, and make health.
#
# Usage:
#   scripts/test-gate-health.sh                 everything that can run while
#                                               your server runs (about a minute)
#   scripts/test-gate-health.sh --stop-server   also boots a test server through
#                                               the new gate: stops your server
#                                               first and starts it again at the
#                                               end (scripts/test-all.sh; several
#                                               minutes, downloads Paper)
#
# What it runs, side by side: the health, lifecycle (start gate), Compose, and
# preflight tests, and the parts of the backup, restore, and schedule tests that
# need no server, because they share code with the gate. All of them use
# temporary copies.
#
# Then it runs make health once on your real server, from a temporary copy of
# this checkout. That is read-only. It reads two lines of the main checkout's
# .env (MC_DATA_DIR and MC_BACKUP_DIR) and prints neither.
#
# Prints PASS, FAIL, or SKIP per check. Results are saved under
# tmp/test-results/: gate-health-<time>.txt, and each suite's full output in
# gate-health-<time>/ (ignored by Git).
# Exit 0: nothing failed. Exit 1: something failed. Exit 2: usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

BOOT=0
case "$#:${1:-}" in
  0:) ;;
  1:--stop-server) BOOT=1 ;;
  *) echo "Usage: scripts/test-gate-health.sh [--stop-server]" >&2; exit 2 ;;
esac

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT
CONTAINER=minecraft-mac-server-minecraft-1
NAME="gate-health-$(date +%Y%m%d-%H%M%S)"
LOGS="tmp/test-results/$NAME"
RESULT="$LOGS.txt"
if ! git check-ignore -q "$RESULT"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$LOGS" || exit 1
T=$(mktemp -d "$ROOT/tmp/gate-health-test.XXXXXX") || exit 1
trap 'rm -rf "${T:?}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Settings in your shell would change what is tested.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT

PASSED=0
FAILED=0
SKIPPED=0
: >"$RESULT"
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() { FAILED=$((FAILED + 1)); say "FAIL  $1"; }
skip() { SKIPPED=$((SKIPPED + 1)); say "SKIP  $1"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2"; fi; }

server_state() { docker inspect --format '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' "$CONTAINER" 2>/dev/null || echo none; }

say "v0.1.0 gate and health checks, $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""
BEFORE=$(server_state)

# Later releases keep these checks.
[ "$(printf '0.1.0\n%s\n' "$(head -1 VERSION | tr -d '\r')" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = 0.1.0 ]
check $? "VERSION is 0.1.0 or later"
for f in scripts/server.sh scripts/healthcheck.sh scripts/test-health.sh scripts/test-gate-health.sh scripts/test-lifecycle.sh; do
  /bin/bash -n "$f" 2>/dev/null
  check $? "$f has valid syntax"
done
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -S warning scripts/healthcheck.sh scripts/test-health.sh scripts/test-gate-health.sh >"$LOGS/shellcheck.log" 2>&1
  check $? "shellcheck on the new scripts"
else
  skip "shellcheck on the new scripts: it is not installed (your choice, see the plan)"
fi

# --- The suites, side by side ----------------------------------------------------

say ""
say "Running the test suites side by side (about a minute) ..."
SUITES="health lifecycle compose-runtime preflight backup restore backup-schedule"
start_suite() { # start_suite NAME [ARG]
  local name=$1
  shift
  { "./scripts/test-$name.sh" "$@" </dev/null >"$LOGS/$name.log" 2>&1; echo $? >"$T/$name.rc"; } &
}
for s in health lifecycle compose-runtime preflight; do start_suite "$s"; done
start_suite backup --no-boot
start_suite restore --no-boot
start_suite backup-schedule --no-launchd
wait
for s in $SUITES; do
  rc=$(cat "$T/$s.rc" 2>/dev/null)
  sum=$(grep -Eo '[0-9]+ passed.*' "$LOGS/$s.log" | tail -1)
  if [ "$rc" = 0 ]; then
    pass "$s: ${sum:-exit 0}"
  elif ! grep -Eq '^[[:space:]]*FAIL ' "$LOGS/$s.log" && grep -Eq '^Result: INCOMPLETE' "$LOGS/$s.log"; then
    skip "$s: nothing failed, some checks could not run: $sum"
    grep -E -A1 '^[[:space:]]*SKIP ' "$LOGS/$s.log" | grep -v '^--' | sed 's/^[[:space:]]*/      /' | tee -a "$RESULT"
  else
    fail "$s: ${sum:-exit ${rc:-unknown}} (see $LOGS/$s.log)"
    grep -E -A1 '^[[:space:]]*FAIL ' "$LOGS/$s.log" | grep -v '^--' | head -12 | sed 's/^[[:space:]]*/      /' | tee -a "$RESULT"
  fi
done

# --- make health on the real server, read-only -------------------------------------

# Where the main checkout's code reads its settings: the settings folder, or
# the checkout itself while it is still on 0.0.3 or older.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 2
if [ -f "$MAIN/scripts/lib/settings.sh" ]; then
  REAL_ENV=$SETTINGS_ENV
else
  REAL_ENV="$MAIN/.env"
fi
env_value() { sed -n "s/^$1=//p" "$REAL_ENV" 2>/dev/null | tail -1 | tr -d '\r'; }
absolute() { case "$1" in ./*) printf '%s/%s' "$MAIN" "${1#./}" ;; *) printf '%s' "$1" ;; esac; }

say ""
say "make health on your real server (read-only, from a temporary copy)"
if [ "$(docker inspect --format '{{.State.Health.Status}}' "$CONTAINER" 2>/dev/null)" != healthy ]; then
  skip "Your server is not running and healthy"
elif [ -z "$(env_value MC_DATA_DIR)" ]; then
  skip "MC_DATA_DIR is not set in your .env"
else
  C="$T/copy"
  mkdir -p "$C/config" "$C/scripts" "$T/settings" &&
    cp Makefile VERSION compose.yaml compose.minecraft.yaml "$C/" &&
    cp config/versions.env "$C/config/" &&
    cp scripts/healthcheck.sh scripts/backup-schedule.sh scripts/backup.sh scripts/server.sh scripts/preflight.sh "$C/scripts/" &&
    cp -R scripts/lib "$C/scripts/" || exit 1
  (
    umask 077
    printf 'MC_DATA_DIR=%s\nMC_BACKUP_DIR=%s\nMC_BIND_ADDRESS=127.0.0.1\nMC_HEAP_SIZE=2G\n' \
      "$(absolute "$(env_value MC_DATA_DIR)")" "$(absolute "$(env_value MC_BACKUP_DIR)")" >"$T/settings/.env"
  )
  # The copy's own record: your real one is neither read nor written.
  (MC_CONFIG_DIR="$T/settings" && export MC_CONFIG_DIR && . scripts/lib/test-record.sh && test_record "$C" active) || exit 1
  MC_CONFIG_DIR="$T/settings" make --no-print-directory -s -C "$C" health >"$LOGS/real-health.log" 2>&1
  sed "s|${HOME:-/nonexistent}|~|g; s/^/      /" "$LOGS/real-health.log" | tee -a "$RESULT"
  for line in 'Server running and healthy' 'Running Java' 'Running Minecraft' 'Running Paper build' \
    'Open only to this Mac' 'Online mode and the allowlist are on' 'Tick rate'; do
    grep -q "^  PASS  $line" "$LOGS/real-health.log"
    check $? "real server: $line"
  done
fi

# --- A test server through the new gate -------------------------------------------

[ "$(server_state)" = "$BEFORE" ]
check $? "Your server was not stopped, started, or replaced by the checks above"

say ""
if [ "$BOOT" -eq 0 ]; then
  skip "A test server booted through the new gate: run this script with --stop-server"
else
  say "Booting a test server through the new gate (stops your server, starts it again) ..."
  ./scripts/test-all.sh --stop-server --only v0.0.2 </dev/null 2>&1 | tee "$LOGS/boot.log"
  if grep -q '^Result: PASS' "$LOGS/boot.log"; then
    pass "A test server booted through the new gate, and your server is back"
  elif grep -q '^Result: INCOMPLETE' "$LOGS/boot.log"; then
    skip "A test server booted through the new gate: incomplete, see $LOGS/boot.log"
  else
    fail "A test server booted through the new gate: see $LOGS/boot.log"
  fi
fi

say ""
say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
say "Results saved to $RESULT"
if [ "$FAILED" -gt 0 ]; then
  say "Result: FAIL"
  exit 1
elif [ "$SKIPPED" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed; the SKIP lines say what did not run)"
else
  say "Result: PASS"
fi
