#!/bin/bash
# Merge check for v0.0.3 step 1: the backup folder setting, its preflight
# checks, and Docker log rotation.
#
# Runs "make test" and scripts/test-compose-runtime.sh side by side, plus the
# real preflight in a temporary copy of this checkout with a throwaway .env. It
# never reads your .env, world, or backups, and starts no server.
#
# Prints PASS, FAIL, or SKIP per check, and saves the same output under
# tmp/test-results/ (ignored by Git). Exit code 0 only if nothing failed.
# Must run on the stock macOS /bin/bash 3.2. Takes a little over a minute.

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
cd "$ROOT" || exit 1
RESULT_REL="tmp/test-results/preflight-compose-$(date +%Y%m%d-%H%M%S).txt"
if ! git check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p tmp/test-results || exit 1
T=$(mktemp -d "$ROOT/tmp/preflight-compose-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Settings in your shell would change what is tested.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES

PASSED=0
FAILED=0
SKIPPED=0
: >"$RESULT_REL"
say() { printf '%s\n' "$*" | tee -a "$RESULT_REL"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() { FAILED=$((FAILED + 1)); say "FAIL  $1"; }
skip() { SKIPPED=$((SKIPPED + 1)); say "SKIP  $1"; }

say "v0.0.3 step 1 checks, $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say ""

make test >"$T/unit.txt" 2>&1 &
unit_pid=$!
./scripts/test-compose-runtime.sh >"$T/compose.txt" 2>&1 &
compose_pid=$!

# --- The setting, with the real preflight on this Mac ------------------------

# MC_BACKUP_DIR is required from 0.0.3, so later releases keep these checks.
[ "$(printf '0.0.3\n%s\n' "$(cat VERSION)" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" = 0.0.3 ] &&
  pass "Release is 0.0.3 or later" || fail "Release is 0.0.3 or later"

COPY="$T/copy"
SETTINGS="$T/settings"         # the settings folder of the copy, never yours
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$COPY/scripts/lib" "$COPY/config" "$SETTINGS"
cp .env.example .gitignore VERSION "$COPY/"
cp scripts/preflight.sh "$COPY/scripts/"
cp scripts/lib/backup-dest.sh scripts/lib/settings.sh "$COPY/scripts/lib/"
cp config/versions.env "$COPY/config/"
sed 's/^| Mac role |.*/| Mac role | development |/' config/site-profile.example.md >"$SETTINGS/site-profile.md"
git -C "$COPY" init -q

# backup_case NAME VALUE TEXT: the report must contain TEXT. Only the backup
# lines are judged, because other lines depend on this Mac's own settings.
backup_case() {
  local out
  sed "s|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=$2|" "$COPY/.env.example" >"$SETTINGS/.env"
  chmod 600 "$SETTINGS/.env"
  out=$("$COPY/scripts/preflight.sh" 2>&1)
  if printf '%s\n' "$out" | grep -qF -- "$3"; then
    pass "$1"
  else
    fail "$1"
    printf '%s\n' "$out" | grep -i backup | while IFS= read -r line; do say "      $line"; done
  fi
}
backup_case "An empty MC_BACKUP_DIR is refused" "" "Required setting MC_BACKUP_DIR is empty"
backup_case "./runtime/backups is refused while the folder is missing" ./runtime/backups "FAIL  The MC_BACKUP_DIR folder does not exist"
mkdir -p "$COPY/runtime/backups" "$COPY/runtime/other"
backup_case "./runtime/backups is accepted once it exists" ./runtime/backups "PASS  MC_BACKUP_DIR exists and can be written to"
backup_case "It warns that the world and backups share a disk" ./runtime/backups "WARN  Backups are on the same disk as the world"
backup_case "Changing the folder in .env takes effect" ./runtime/other "PASS  MC_BACKUP_DIR exists and can be written to"
backup_case "A drive that is not connected is refused" "/Volumes/mcms-no-such-drive-$$/backups" "FAIL  The drive or share for MC_BACKUP_DIR is not connected"
[ -z "$(ls -A "$COPY/runtime/backups" "$COPY/runtime/other" | grep mcms)" ] &&
  pass "The write test leaves no file behind" || fail "The write test leaves no file behind"

# --- The two suites ----------------------------------------------------------

# suite NAME STATUS FILE: adds the suite's own output, then its result.
suite() {
  say ""
  sed 's/^/    /' "$3" | tee -a "$RESULT_REL"
  if [ "$2" -eq 0 ]; then
    pass "$1"
  elif grep -q '^Result: INCOMPLETE' "$3"; then
    skip "$1: some checks could not run (see above)"
  else
    fail "$1"
  fi
}
wait "$unit_pid"
suite "make test" $? "$T/unit.txt"
wait "$compose_pid"
suite "Compose and log rotation checks" $? "$T/compose.txt"

say ""
say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
if [ "$FAILED" -gt 0 ]; then say "Result: FAIL"; else say "Result: PASS"; fi
say "Results saved to $RESULT_REL"
[ "$FAILED" -eq 0 ]
