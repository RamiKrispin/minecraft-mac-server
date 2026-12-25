#!/bin/bash
# Tests for the settings folder outside the repository (ADR-013): where it is,
# make settings, make settings-migrate, and that every command reads it. Also
# scans the tracked files for personal data.
#
# Usage: scripts/test-settings.sh
#
# Runs in temporary copies of this checkout with a temporary home folder. It
# starts no server and never writes to your settings folder; it compares your
# settings files before and after to prove that. About 15 seconds.
#
# The scan takes your user name, home folder, computer name, and home network
# addresses from this Mac while it runs. It prints only file names and line
# numbers, so the result file holds none of them.
#
# Results are printed and saved under tmp/test-results/ (ignored by Git).
# Exit 0: no check failed (SKIP allowed). Exit 1: at least one FAIL.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 1
cd "$ROOT" || exit 1
RESULT_REL="tmp/test-results/settings-$(date +%Y%m%d-%H%M%S).txt"
if ! git check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p tmp/test-results && : >"$RESULT_REL" || exit 1

# Your real files, only to check that they do not change.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_DIR=$SETTINGS_DIR
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
real_sums() { cat "$REAL_DIR/.env" "$REAL_DIR/site-profile.md" "$MAIN/.env" "$MAIN/config/site-profile.md" 2>/dev/null | shasum; ls -d "$REAL_DIR" 2>/dev/null; }
REAL_BEFORE=$(real_sums)

unset MC_CONFIG_DIR MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION PAPER_BUILD \
  JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES \
  DRY_RUN FROM NAME LABEL BACKUP MAKEFLAGS MFLAGS MAKEOVERRIDES
# Docker finds its Compose plugin through the real home folder.
export DOCKER_CONFIG=${DOCKER_CONFIG:-$HOME/.docker}

T=$(mktemp -d "$ROOT/tmp/settings-test.XXXXXX") || exit 1
trap 'rm -rf "${T:?}"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

PASSED=0 FAILED=0 SKIPPED=0
say() { printf '%s\n' "$*" | tee -a "$RESULT_REL"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() { FAILED=$((FAILED + 1)); say "FAIL  $1"; [ -z "${2:-}" ] || say "      $2"; }
skip() { SKIPPED=$((SKIPPED + 1)); say "SKIP  $1"; [ -z "${2:-}" ] || say "      $2"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

# new_copy: a copy of this checkout in $C with a new, empty home folder $H and
# its own Compose project name, so no command can reach the real server.
N=0
new_copy() {
  N=$((N + 1))
  C="$T/$N/repo"
  H="$T/$N/home"
  S="$H/.config/minecraft-mac-server"
  mkdir -p "$C/config" "$H" &&
    cp Makefile .env.example .gitignore VERSION compose.minecraft.yaml "$C/" &&
    cp config/versions.env config/site-profile.example.md "$C/config/" &&
    cp -R scripts "$C/" &&
    sed "s/^name: .*/name: mcms-settings-test-$$/" compose.yaml >"$C/compose.yaml" &&
    git -C "$C" init -q || { fail "The temporary copy could be made"; exit 1; }
}
# mk ARG...: make in the copy, with the temporary home. Sets OUT and RC.
mk() { OUT=$(HOME="$H" make --no-print-directory -C "$C" "$@" </dev/null 2>&1); RC=$?; }
expect() { # expect NAME ok|refused PATTERN
  local rc=0
  if [ "$2" = ok ]; then [ "$RC" -eq 0 ] || rc=1; else [ "$RC" -ne 0 ] || rc=1; fi
  printf '%s\n' "$OUT" | grep -Eq -- "$3" || rc=1
  check "$rc" "$1" "exit $RC: $(printf '%s\n' "$OUT" | grep -E 'FAIL|error' | head -2 | tr '\n' ' ')"
}
old_settings() { # the files a 0.0.3 checkout holds
  sed -e 's|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=./runtime/backups|' -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=3G|' \
    -e 's|^TAILSCALE_NAME=.*|TAILSCALE_NAME=settings-test-value|' .env.example >"$C/.env"
  sed 's/^| Mac role |.*/| Mac role | development |/' config/site-profile.example.md >"$C/config/site-profile.md"
}

say "Settings folder checks, $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD), $(git status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"

# --- Where the folder is --------------------------------------------------------

say ""
say "Where the settings are"
where() { env -i ${1+"$@"} /bin/sh -c '. ./scripts/lib/settings.sh; printf "%s|%s" "$SETTINGS_DIR" "$SETTINGS_ERROR"'; }
[ "$(where HOME=/h)" = "/h/.config/minecraft-mac-server|" ]
check $? "By default in ~/.config/minecraft-mac-server"
[ "$(where HOME=/h MC_CONFIG_DIR=/other/place/)" = "/other/place|" ]
check $? "MC_CONFIG_DIR names another folder"
[ "$(where HOME=/h 'MC_CONFIG_DIR=~/mine')" = "/h/mine|" ]
check $? "MC_CONFIG_DIR may start with ~/"
where HOME=/h MC_CONFIG_DIR=some/folder | grep -q 'must be an absolute path'
check $? "A relative MC_CONFIG_DIR is refused"
where MC_CONFIG_DIR= | grep -q 'HOME is not set'
check $? "No home folder is reported, not guessed"

# --- make settings ----------------------------------------------------------------

say ""
say "make settings on a new clone"
new_copy
mk up
expect "make up without settings refuses and names make settings" refused "make settings'"
mk player-add NAME=Someone
expect "make player-add without settings refuses" refused '\.env not found in the settings folder'
[ ! -e "$H/.config" ]
check $? "Neither created anything in the home folder"
mk settings
expect "make settings creates .env" ok 'PASS  Created .env'
cmp -s "$S/.env" "$C/.env.example"
check $? "It is the example, unchanged"
[ "$(stat -f '%Lp' "$S")/$(stat -f '%Lp' "$S/.env")" = 700/600 ]
check $? "Only you can read the folder and the file"
printf '# mine\n' >>"$S/.env"
before=$(shasum <"$S/.env")
mk settings
[ "$RC" -eq 0 ] && [ "$before" = "$(shasum <"$S/.env")" ]
check $? "Running it again changes nothing"
[ ! -e "$C/.env" ] && [ -z "$(git -C "$C" status --porcelain --ignored | grep -E 'env$|site-profile\.md')" ]
check $? "Nothing personal was written into the repository"
mk settings "MC_CONFIG_DIR=$H/elsewhere"
[ "$RC" -eq 0 ] && [ -f "$H/elsewhere/.env" ]
check $? "make settings MC_CONFIG_DIR=<folder> uses that folder"

# --- Migration ----------------------------------------------------------------------

say ""
say "Settings of an older release"
new_copy
old_settings
before=$(cat "$C/.env" "$C/config/site-profile.md" | shasum)
mk up
expect "make up stops and names make settings-migrate" refused 'make settings-migrate'
mk settings
expect "make settings does not hide the old .env behind a new one" refused 'make settings-migrate'
mk profile
expect "make profile does not hide the old profile behind a new one" refused 'make settings-migrate'
mk settings-migrate DRY_RUN=1
expect "The dry run lists both files" ok '\.env: will be copied'
[ ! -e "$H/.config" ]
check $? "Nothing was copied so far, by any command"
mk settings-migrate
expect "make settings-migrate copies them" ok 'PASS  Copied site-profile.md'
printf '%s\n' "$OUT" | grep -q 'settings-test-value'
[ $? -ne 0 ]
check $? "It prints no value"
grep -qx "MC_DATA_DIR=$C/runtime/data" "$S/.env" && grep -qx "MC_BACKUP_DIR=$C/runtime/backups" "$S/.env"
check $? "The data and backup folders are the same ones, as full paths"
[ "$(diff "$C/.env" "$S/.env" | grep -c '^>')" -eq 2 ] && cmp -s "$C/config/site-profile.md" "$S/site-profile.md"
check $? "Nothing else in the files changed"
[ "$before" = "$(cat "$C/.env" "$C/config/site-profile.md" | shasum)" ]
check $? "The old files are untouched"
mk settings-migrate
expect "Running it again changes nothing" ok 'already there, with the same content'
printf 'MC_HEAP_SIZE=2G\n' >>"$S/.env"
before=$(shasum <"$S/.env")
mk settings-migrate
expect "A different file in the settings folder is never overwritten" refused 'Nothing was copied'
[ "$before" = "$(shasum <"$S/.env")" ]
check $? "That file is unchanged"
old=$C
new_copy
mk settings-migrate "FROM=$old"
[ "$RC" -eq 0 ] && grep -qx "MC_DATA_DIR=$old/runtime/data" "$S/.env"
check $? "FROM=<folder> copies from another checkout, and keeps its world folder"

# --- What Compose and the scripts read -------------------------------------------------

say ""
say "Every command reads the settings folder"
new_copy
mk settings
old_settings
# The old file in the checkout would open another address: it must not count.
sed -i '' 's/^MC_BIND_ADDRESS=.*/MC_BIND_ADDRESS=127.0.0.9/' "$C/.env"
if docker compose version >/dev/null 2>&1; then
  mk config
  expect "make config passes with the settings folder" ok 'configuration is valid'
  got=$(cd "$C" && HOME="$H" /bin/bash -c '. ./scripts/server.sh; resolve_config >/dev/null; printf %s "$SRV_BIND"')
  [ "$got" = 127.0.0.1 ]
  check $? "Compose ignores a .env left in the repository"
  printf 'PAPER_BUILD=1\n' >>"$S/.env"
  mk config
  expect "A version pin in the settings folder is refused" refused 'PAPER_BUILD is set'
else
  skip "Compose checks" "docker compose was not found"
fi
plist() { (cd "$C" && HOME="$H" MC_CONFIG_DIR="$1" /bin/bash -c '. ./scripts/backup-schedule.sh; write_plist'); }
plist "$H/elsewhere" | grep -A1 '<key>MC_CONFIG_DIR</key>' | grep -q '/elsewhere</string>' &&
  ! plist "" | grep -q MC_CONFIG_DIR
check $? "The scheduled backup remembers another settings folder, and only then"
direct=$(grep -nE '(^|[^A-Za-z_])docker compose (config|create|up|start|run)' scripts/{server,backup,backup-schedule,healthcheck,players,preflight,restore,restore-test}.sh Makefile | grep -vE '^[^:]*:[0-9]+:[[:space:]]*#')
[ -z "$direct" ]
check $? "No script calls Compose without the settings file" "$(printf '%s' "$direct" | cut -d: -f1,2 | tr '\n' ' ')"

# --- Personal data -----------------------------------------------------------------------

say ""
say "No personal data in the repository"
# Tracked files, and new ones that Git would add.
git ls-files -co --exclude-standard | while IFS= read -r f; do [ ! -f "$f" ] || printf '%s\0' "$f"; done >"$T/files"
places() { xargs -0 grep -nIE -- "$1" /dev/null <"$T/files" | cut -d: -f1,2 | sort -u | tr '\n' ' '; }
literal() { printf '%s' "$1" | sed 's/[][\\.*^$+?(){}|/]/\\&/g'; }

names=$(tr '\0' '\n' <"$T/files" | grep -E '(^|/)(\.env(\..*)?|site-profile\.md|whitelist\.json|ops\.json|usercache\.json|key\.pem|level\.dat)$|^(runtime|data|backups)/|\.tar\.gz$' | grep -v '\.env\.example$' | tr '\n' ' ')
[ -z "$names" ]
check $? "Git tracks no settings, allowlist, world, key, or backup file" "$names"
found=$(places '(^|[^0-9.])(192\.168|10\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]{1,3}\.[0-9]{1,3}([^0-9.]|$)')
[ -z "$found" ]
check $? "No home network address" "$found"
found=$(places "/Users/$(literal "$(id -un)")|(^|[^A-Za-z0-9])$(literal "$(id -un)")([^A-Za-z0-9]|\$)")
[ -z "$found" ]
check $? "No user name or home folder of this Mac" "$found"
host=$(scutil --get LocalHostName 2>/dev/null)
if [ "${#host}" -ge 6 ]; then
  found=$(places "$(literal "$host")")
  [ -z "$found" ]
  check $? "No computer name of this Mac" "$found"
else
  skip "Computer name of this Mac" "it could not be read, or is too short to search for"
fi
mail=$(git config user.email 2>/dev/null)
if [ -n "$mail" ]; then
  found=$(places "$(literal "$mail")")
  [ -z "$found" ]
  check $? "No email address of yours" "$found"
else
  skip "Your email address" "Git has none set"
fi
bad=""
while IFS= read -r line; do
  case "$line" in
    MC_BIND_ADDRESS=127.0.0.1 | MC_DATA_DIR=./runtime/data | MC_BACKUP_DIR= | TAILSCALE_NAME= | MINECRAFT_EULA=FALSE) ;;
    MC_HEAP_SIZE=* | DOCKER_VM_MEMORY=*) ;;
    *) bad="$bad ${line%%=*}" ;;
  esac
done <<EOF
$(grep -E '^[A-Z_]+=' .env.example)
EOF
[ -z "$bad" ]
check $? ".env.example holds placeholders only" "Look at:$bad"

say ""
[ "$REAL_BEFORE" = "$(real_sums)" ]
check $? "Your own settings files were not changed by this test"

say ""
say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
if [ "$FAILED" -gt 0 ]; then say "Result: FAIL"; else say "Result: PASS"; fi
echo "Saved to $RESULT_REL"
[ "$FAILED" -eq 0 ]
