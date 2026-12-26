#!/bin/bash
# Tests for make restore-test and make restore (v0.0.3, steps 3.1 to 3.3).
#
# Usage:  ./scripts/test-restore.sh            everything (boots test servers)
#         ./scripts/test-restore.sh --no-boot  only the checks without a server
#
# Everything runs in a temporary copy of the repository under tmp/, with its own
# Compose project name, its own .env, and backups this script makes itself. Your
# .env, data folder, backups, and server container are never changed; the last
# checks confirm it.
#
# The server part makes a small world, places a sign in it, backs it up, loads
# the backup with make restore-test, damages the world, and brings it back with
# make restore. It needs 127.0.0.1:25565 free (so stop your server first) and
# your acceptance of the Minecraft EULA: the line MINECRAFT_EULA=TRUE in .env of
# this checkout, or of the main checkout when this is a worktree. That line is
# the only thing read from your .env; the script never accepts the EULA for you.
# It downloads Paper about three times (roughly 100 MB each).
#
# Needs Docker Desktop running and the pinned image already present. Must run on
# the stock macOS /bin/bash 3.2. Results: tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
REAL_PROJECT=minecraft-mac-server
WORLD_ID=$TEST_WORLD_ID        # the world of the copy's record and backups
TEST_PROJECT="mcms-rs-$$"
RESULT_REL="tmp/test-results/restore-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
SENTINEL=restore-test-sentinel-value
SIGN_WORDS="backup sign $$"
BOOT=1
case "$#:${1:-}" in
  0:) ;;
  1:--no-boot) BOOT=0 ;;
  *)
    echo "Usage: ./scripts/test-restore.sh [--no-boot]" >&2
    exit 2
    ;;
esac

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT BACKUP SIGN SIGN_TEXT ALLOW_VERSION_CHANGE MAKEFLAGS

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/restore-suite.XXXXXX") || exit 1
WORK="$T/repo"
# Your real settings file, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_ENV=$SETTINGS_ENV
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
DATA="$WORK/runtime/data"
STORE="$WORK/runtime/backups"

PASSED=0
FAILED=0
SKIPPED=0
OUT=""
RC=0
: >"$RESULT"

say() { printf '%s\n' "$*" | sed "s|${HOME:-/nonexistent}|~|g" | tee -a "$RESULT"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() {
  FAILED=$((FAILED + 1))
  say "FAIL  $1"
  [ -z "${2:-}" ] || say "      $2"
}
skip() {
  SKIPPED=$((SKIPPED + 1))
  say "SKIP  $1"
  [ -z "${2:-}" ] || say "      $2"
}
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

remove_containers() {
  local id
  for id in $(docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT" 2>/dev/null); do
    docker rm -f "$id" >/dev/null 2>&1
  done
  docker rm -f "$TEST_PROJECT-other" >/dev/null 2>&1
  docker network rm "${TEST_PROJECT}_default" >/dev/null 2>&1
}
cleanup() {
  remove_containers
  case "$T" in "$ROOT"/tmp/restore-suite.??????) rm -rf "${T:?}" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

finish() {
  say ""
  say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
  if [ "$FAILED" -ne 0 ]; then
    say "Result: FAIL"
  elif [ "$SKIPPED" -ne 0 ]; then
    say "Result: INCOMPLETE (nothing failed, but some checks were skipped)"
  else
    say "Result: PASS"
  fi
  printf 'Saved to %s\n' "$RESULT_REL"
  [ "$FAILED" -eq 0 ] && [ "$SKIPPED" -eq 0 ]
  exit $?
}

# mk TARGET [VAR=VALUE...]: make in the copy. Sets OUT and RC.
mk() {
  OUT=$(make --no-print-directory -C "$WORK" "$@" </dev/null 2>&1)
  RC=$?
}

mk_typed() { # mk_typed WORDS TARGET [VAR=VALUE...]: ... and the operator types WORDS
  local words=$1
  shift
  OUT=$(printf '%s\n' "$words" | make --no-print-directory -C "$WORK" "$@" 2>&1)
  RC=$?
}

# Names and checksums of everything under a folder.
tree_sum() {
  [ -e "$1" ] || { printf 'missing'; return; }
  (cd "$1" && find . -print | sort && find . -type f -exec shasum {} + | sort) | shasum | cut -c1-40
}

leftovers() { # test containers of restore-test, its folders, and staging folders
  docker ps -a --filter "name=mcms-restore-" --format '{{.Names}}' 2>/dev/null
  ls -d "$WORK"/tmp/restore-test.* "$WORK"/runtime/*.restoring-* 2>/dev/null
}

# expect NAME WANT_RC PATTERN: checks the last run and that nothing was left.
expect() {
  local left
  left=$(leftovers)
  if [ "$RC" -ne "$2" ]; then
    fail "$1" "exit code $RC, expected $2. Output: $(printf '%s\n' "$OUT" | grep -A2 FAIL | head -4 | tr '\n' ' ')"
  elif ! printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    fail "$1" "output lacks /$3/. Output: $(printf '%s\n' "$OUT" | grep -A2 FAIL | head -4 | tr '\n' ' ')"
  elif printf '%s\n' "$OUT" | grep -qF "$SENTINEL"; then
    fail "$1" "the output shows a secret value"
  elif [ -n "$left" ]; then
    fail "$1" "left behind: $(printf '%s' "$left" | tr '\n' ' ')"
  else
    pass "$1"
  fi
}

set_env() {
  grep -v "^$1=" "$SETTINGS/.env" >"$T/env.tmp"
  printf '%s=%s\n' "$1" "$2" >>"$T/env.tmp"
  cat "$T/env.tmp" >"$SETTINGS/.env"
}

# Removes the copy's data folder and the folders make restore kept.
clear_data() {
  local d
  rm -rf "${DATA:?}"
  for d in "${DATA:?}".before-restore-*; do
    [ ! -d "$d" ] || rm -rf "${d:?}"
  done
}

# --- Sample backups ----------------------------------------------------------

# stage_backup SOURCE: the files a backup keeps, with the passwords blanked, in
# $T/stage. Follows the archive layout in ai/plans/v0.0.3-plan.md.
stage_backup() {
  local f
  rm -rf "${T:?}/stage"
  mkdir -p "$T/stage/data"
  for f in world server.properties whitelist.json ops.json banned-players.json banned-ips.json \
    usercache.json bukkit.yml spigot.yml commands.yml config plugins; do
    [ ! -e "$1/$f" ] || cp -Rp "$1/$f" "$T/stage/data/"
  done
  if [ -f "$1/logs/latest.log" ]; then
    mkdir -p "$T/stage/data/logs"
    cp -p "$1/logs/latest.log" "$T/stage/data/logs/"
  fi
  if [ -f "$T/stage/data/server.properties" ]; then
    sed -e 's/^\(rcon\.password\)=.*/\1=/' -e 's/^\(management-server-secret\)=.*/\1=/' \
      "$1/server.properties" >"$T/stage/data/server.properties"
  fi
}

# write_manifest [SED-EXPRESSION]: the manifest of $T/stage, then the edit.
write_manifest() {
  {
    printf 'format=1\ncreated=2026-12-20T18:00:00Z\nlabel=test\nrepository_version=%s\n' "$(cat "$ROOT/VERSION")"
    printf 'git_commit=%s\n' "$(git -C "$ROOT" rev-parse HEAD)"
    grep -E '^(MINECRAFT_IMAGE|MINECRAFT_VERSION|PAPER_BUILD|JAVA_MAJOR)=' "$ROOT/config/versions.env"
    printf 'world=world\nworld_id=%s\nrole=development\nextra_key=ignored\nfiles:\n' "$WORLD_ID"
    (cd "$T/stage" && find data -type f -print0 | sort -z | xargs -0 shasum -a 256)
  } | sed "${1:-}" >"$T/manifest.tmp"
  mv "$T/manifest.tmp" "$T/stage/manifest.txt"
}

write_sum() { (cd "$STORE" && shasum -a 256 "$1" >"$1.sha256"); }

# pack NAME: $T/stage as a backup in the copy's backup folder.
pack() {
  COPYFILE_DISABLE=1 tar -czf "$STORE/$1" -C "$T/stage" manifest.txt data
  write_sum "$1"
}

# A small fake data folder: enough for every check that starts no server.
fake_data() { # fake_data DIR MARK
  mkdir -p "$1/world/region" "$1/plugins" "$1/logs"
  printf 'level %s\n' "$2" >"$1/world/level.dat"
  printf 'region %s\n' "$2" >"$1/world/region/r.0.0.mca"
  printf 'a name with spaces\n' >"$1/plugins/my plugin.yml"
  printf 'motd=%s\nrcon.password=%s\n' "$2" "$SENTINEL" >"$1/server.properties"
  printf 'password=%s\n' "$SENTINEL" >"$1/.rcon-cli.env"
  printf '[]\n' >"$1/whitelist.json"
}

# --- Setup --------------------------------------------------------------------

say "Restore checks (make restore-test, make restore), $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD), $(git -C "$ROOT" status --porcelain | wc -l | tr -d ' ') uncommitted file(s)"
say "Test project: $TEST_PROJECT"
say ""

if ! docker info >/dev/null 2>&1; then
  skip "All checks" "Docker is not running. Start Docker Desktop and run again."
  finish
fi
IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$ROOT/config/versions.env")
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  skip "All checks" "The pinned image is not on this Mac, and this script does not download it."
  finish
fi

real_state() {
  docker ps -a --no-trunc --filter "label=com.docker.compose.project=$REAL_PROJECT" --format '{{.ID}} {{.State}}' 2>/dev/null | sort
}
REAL_BEFORE=$(real_state)
REAL_ID=$(printf '%s\n' "$REAL_BEFORE" | awk 'NR == 1 { print $1 }')
REAL_DATA=""
[ -z "$REAL_ID" ] || REAL_DATA=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$REAL_ID" 2>/dev/null)
REAL_SUM=""
case "$REAL_BEFORE" in
  *running*) ;;
  *) [ ! -d "$REAL_DATA" ] || REAL_SUM=$(tree_sum "$REAL_DATA") ;;
esac

# The operator's own acceptance, from this checkout or the main one.
EULA=FALSE
MAIN_ROOT=$(CDPATH='' cd "$(git -C "$ROOT" rev-parse --git-common-dir)/.." >/dev/null 2>&1 && pwd -P)
for f in "$REAL_ENV" "$ROOT/.env" "$MAIN_ROOT/.env"; do
  if [ -f "$f" ]; then
    sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && EULA=TRUE
    break
  fi
done

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$STORE" || exit 1
cp "$ROOT/Makefile" "$ROOT/.gitignore" "$ROOT/VERSION" "$ROOT/compose.minecraft.yaml" "$WORK/" || exit 1
cp "$ROOT/config/versions.env" "$WORK/config/" || exit 1
cp "$ROOT/scripts/server.sh" "$ROOT/scripts/restore.sh" "$ROOT/scripts/restore-test.sh" "$WORK/scripts/" || exit 1
cp "$ROOT/scripts/lib/"*.sh "$WORK/scripts/lib/" || exit 1
sed "s/^name: .*/name: $TEST_PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
# Stand-in preflight: the real one is tested by "make test".
printf '#!/bin/bash\necho "stand-in preflight"\n' >"$WORK/scripts/preflight.sh"
chmod +x "$WORK/scripts/"*.sh
sed -e 's|^MC_DATA_DIR=.*|MC_DATA_DIR=./runtime/data|' -e 's|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=./runtime/backups|' \
  -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=2G|' "$ROOT/.env.example" >"$SETTINGS/.env"
chmod 600 "$SETTINGS/.env"
name=$(cd "$WORK" && docker compose --env-file "$SETTINGS/.env" config 2>/dev/null | sed -n 's/^name: //p')
if [ "$name" != "$TEST_PROJECT" ]; then
  fail "The copy uses its own project name" "Found '$name'. Nothing else was run."
  finish
fi

test_record "$WORK" active "$WORLD_ID" || exit 1
fake_data "$T/source" saved
stage_backup "$T/source"
write_manifest
GOOD=mcms-20261220-120000-manual.tar.gz
pack "$GOOD"

# --- Which backup, and is it sound --------------------------------------------

say "Finding and verifying a backup (nothing is started)"
pick=$(
  cd "$T" && mkdir pick && cd pick || exit 1
  : >mcms-20261219-000000-daily.tar.gz
  : >mcms-20261220-000000-pre-upgrade-v0.0.4.tar.gz
  : >mcms-20261201-000000-manual.tar.gz # the newest file, but not the newest backup
  : >mcms-20261231-000000-manual.tar.gz.partial
  : >mcms-notes.tar.gz
  ln -s mcms-20261201-000000-manual.tar.gz mcms-20261230-000000-link.tar.gz
  . "$ROOT/scripts/server.sh"
  . "$ROOT/scripts/lib/restore-common.sh"
  newest_backup .
)
[ "$pick" = "./mcms-20261220-000000-pre-upgrade-v0.0.4.tar.gz" ]
check $? "The newest backup is chosen by the time in its name; partial files and links are skipped" "Chose: $pick"

set_env MC_BACKUP_DIR ""
mk restore-test
expect "No MC_BACKUP_DIR and no BACKUP is refused" 2 'MC_BACKUP_DIR is not set'
set_env MC_BACKUP_DIR ./runtime/nowhere
mk restore-test
expect "A missing backup folder is refused" 2 'missing or cannot be read'
set_env MC_BACKUP_DIR ./runtime
mk restore-test
expect "A folder without backups is refused" 2 'No backup found'
set_env MC_BACKUP_DIR ./runtime/backups
mk restore-test BACKUP=mcms-20200101-000000-none.tar.gz
expect "A backup that does not exist is refused" 2 'does not exist'
HALF=mcms-20261203-000000-half.tar.gz.partial
cp "$STORE/$GOOD" "$STORE/$HALF"
mk restore-test BACKUP="$HALF"
expect "A partial backup is refused" 2 'Not a finished backup'
mk restore-test BACKUP="$GOOD" SIGN="1 2"
expect "A malformed SIGN is refused" 2 'SIGN must be'

BAD=mcms-20261201-000000-bad.tar.gz
cp "$STORE/$GOOD" "$STORE/$BAD"
mk restore-test BACKUP="$BAD"
expect "A backup without its checksum file is refused" 2 'checksum file is missing'
write_sum "$BAD"
printf 'x' >>"$STORE/$BAD"
mk restore-test BACKUP="$BAD"
expect "A damaged backup is refused" 2 'checksum does not match'

printf 'evil\n' >"$T/evil.txt"
(cd "$T/stage" && COPYFILE_DISABLE=1 tar -czPf "$STORE/$BAD" manifest.txt data ../evil.txt)
write_sum "$BAD"
mk restore-test BACKUP="$BAD"
expect "An archive that would write outside its folder is refused" 2 'paths a backup never has'
ln -s /etc/hosts "$T/stage/data/link"
pack "$BAD"
mk restore-test BACKUP="$BAD"
expect "An archive with a link is refused" 2 'links or special files'

# --- make restore, without a server ---------------------------------------------

say ""
say "make restore (no server starts)"
fake_data "$DATA" current
before=$(tree_sum "$DATA")
unchanged() {
  [ "$(tree_sum "$DATA")" = "$before" ] && [ -z "$(ls -d "$DATA".before-restore-* 2>/dev/null)" ]
  check $? "  the data folder is unchanged"
}

mk restore
expect "BACKUP is required" 2 'Usage: make restore BACKUP='
unchanged

stage_backup "$T/source"
write_manifest
printf 'changed later\n' >>"$T/stage/data/world/region/r.0.0.mca"
pack "$BAD"
mk restore BACKUP="$BAD"
expect "A file that does not match the manifest is refused" 2 'do not match the manifest'
unchanged
stage_backup "$T/source"
write_manifest
printf 'x\n' >"$T/stage/data/plugins/unlisted.jar"
pack "$BAD"
mk restore BACKUP="$BAD"
expect "A file the manifest does not list is refused" 2 'does not list'
unchanged
stage_backup "$T/source"
write_manifest 's/^format=1$/format=9/'
pack "$BAD"
mk restore BACKUP="$BAD"
expect "An unknown backup format is refused" 2 "Unknown backup format '9'"
unchanged
write_manifest 's/^MINECRAFT_VERSION=.*/MINECRAFT_VERSION=99.1/'
pack "$BAD"
mk restore BACKUP="$BAD" ALLOW_VERSION_CHANGE=1
expect "A backup from a newer Minecraft is always refused" 2 'newer Minecraft'
unchanged
write_manifest 's/^PAPER_BUILD=.*/PAPER_BUILD=1/'
OLD_PINS=mcms-20261202-000000-oldpins.tar.gz
pack "$OLD_PINS"
mk restore BACKUP="$OLD_PINS"
expect "A backup with other versions is refused unless allowed" 2 'ALLOW_VERSION_CHANGE=1'
unchanged

# Stand-ins for a running server: the image's "sleep", not Minecraft.
docker run -d --pull never --network none --name "$TEST_PROJECT-other" --entrypoint sleep \
  --label "com.docker.compose.project=$TEST_PROJECT" --label com.docker.compose.service=minecraft \
  "$IMAGE" 600 >/dev/null 2>&1
mk restore BACKUP="$GOOD"
expect "Refused while the server runs" 2 'server is running'
unchanged
docker rm -f "$TEST_PROJECT-other" >/dev/null 2>&1
docker run -d --pull never --network none --name "$TEST_PROJECT-other" --entrypoint sleep \
  -v "$DATA:/data:ro" "$IMAGE" 600 >/dev/null 2>&1
mk restore BACKUP="$GOOD"
expect "Refused while another container uses the data folder" 2 'Another running container'
unchanged
docker rm -f "$TEST_PROJECT-other" >/dev/null 2>&1

mv "$DATA" "$WORK/runtime/real"
ln -s real "$DATA"
mk restore BACKUP="$GOOD"
expect "Refused when the data folder is a link" 2 'data folder is a link'
unlink "$DATA"
mv "$WORK/runtime/real" "$DATA"

# Failures at the worst moments, with stand-in commands in a sourced copy.
OUT=$(cd "$WORK" && BACKUP="$GOOD" /bin/bash -c '. scripts/restore.sh
  df() { printf "Filesystem 1024-blocks Used Available\nx 1 1 100\n"; }
  rs_main' 2>&1)
RC=$?
expect "Refused when the disk is too full" 1 'Not enough free space'
unchanged
OUT=$(cd "$WORK" && BACKUP="$GOOD" /bin/bash -c '. scripts/restore.sh
  mv() { case "$1" in *.restoring-*) return 1 ;; *) /bin/mv "$@" ;; esac; }
  rs_main' 2>&1)
RC=$?
expect "When the swap fails half-way, the previous folder is put back" 1 'was put back'
unchanged

mk restore BACKUP="$GOOD"
expect "A good backup is restored" 0 'restore: done'
OLD=$(ls -d "$DATA".before-restore-* 2>/dev/null)
[ -n "$OLD" ] && [ "$(tree_sum "$OLD")" = "$before" ]
check $? "  the previous folder is kept, unchanged, as data.before-restore-<time>"
[ "$(cat "$DATA/world/level.dat")" = "level saved" ] && [ -f "$DATA/plugins/my plugin.yml" ] &&
  [ ! -e "$DATA/manifest.txt" ]
check $? "  the data folder now holds the backup"
[ -z "$(docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT")" ]
check $? "  no server was started"
sleep 1 # the kept folder is named by the second
mk restore BACKUP="$OLD_PINS" ALLOW_VERSION_CHANGE=1
expect "Other versions are accepted with ALLOW_VERSION_CHANGE=1" 0 'WARN  The backup was made with other versions'

clear_data
mk restore BACKUP="$GOOD"
expect "A missing data folder: the restore creates it" 0 'restore: done'
[ -f "$DATA/world/level.dat" ] && [ -z "$(ls -d "$DATA".before-restore-* 2>/dev/null)" ]
check $? "  only the restored folder exists"

left=$(
  . "$ROOT/scripts/server.sh"
  . "$ROOT/scripts/lib/restore-common.sh"
  mkdir -p "$T/leak/data/plugins/floodgate"
  printf 'rcon.password=%s\nmanagement-server-secret=\n' "$SENTINEL" >"$T/leak/data/server.properties"
  : >"$T/leak/data/.rcon-cli.yaml"
  : >"$T/leak/data/eula.txt"
  : >"$T/leak/data/plugins/floodgate/key.pem"
  left_in_files "$T/leak" | sort | tr '\n' ' '
)
[ "$left" = ".rcon-cli.yaml eula.txt plugins/floodgate/key.pem server.properties (rcon.password) " ]
check $? "Passwords, the EULA file, and a Floodgate key in a backup are noticed, by name only" "Found: $left"

mk restore-test BACKUP="$GOOD"
expect "restore-test is refused while the EULA is not accepted" 2 'EULA is not accepted'

# --- With real test servers -------------------------------------------------------

say ""
say "With real test servers (several minutes)"
why=""
if [ "$BOOT" -eq 0 ]; then
  why="--no-boot was given."
elif [ "$EULA" != TRUE ]; then
  why="The Minecraft EULA is not accepted: set MINECRAFT_EULA=TRUE in .env yourself."
elif nc -z -G 2 127.0.0.1 25565 >/dev/null 2>&1; then
  why="Something already listens on 127.0.0.1:25565. Stop your server (make stop), then run again."
fi

rcon() { # rcon COMMAND: in the running test server
  docker exec "$(docker ps -q --filter "label=com.docker.compose.project=$TEST_PROJECT")" rcon-cli "$@" 2>&1 |
    sed $'s/\x1b\\[[0-9;]*m//g' | tr -d '\r'
}
read_sign() {
  local i out=""
  rcon "execute in minecraft:overworld run forceload add 5 5" >/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$(rcon "data get block 5 200 5 front_text.messages")
    case "$out" in *"not loaded"* | '') sleep 2 ;; *) break ;; esac
  done
  printf '%s' "$out"
}

boot_checks() {
  local backup=mcms-20261220-180000-manual.tar.gz sum want out
  set_env MINECRAFT_EULA TRUE
  clear_data
  rm -f "${SETTINGS:?}/world-state"
  mk_typed "new world" data-init
  expect "Make a test world (make data-init)" 0 'data-init: done'
  [ "$RC" -eq 0 ] || return
  # The backups below are of this new world.
  WORLD_ID=$(sed -n 's/^world_id=//p' "$SETTINGS/world-state")
  mk up
  expect "Start it (make up)" 0 '^ready:'
  [ "$RC" -eq 0 ] || return
  rcon "forceload add 5 5" >/dev/null
  sleep 3
  rcon "setblock 5 200 5 minecraft:oak_sign{front_text:{messages:[\"$SIGN_WORDS\",\"\",\"\",\"\"]}}" >/dev/null
  out=$(read_sign)
  printf '%s' "$out" | grep -qF "$SIGN_WORDS"
  check $? "A sign is placed in the world at 5 200 5" "The server answered: $out"
  rcon "forceload remove 5 5" >/dev/null
  mk stop
  expect "Stop it (make stop)" 0 'stopped: the world was saved'
  stage_backup "$DATA"
  write_manifest
  pack "$backup"

  # A container that could see another folder must never start.
  perl -pe 's|^(        target: /data)$|$1\n      - type: bind\n        source: \${EXTRA}\n        target: /extra|' \
    "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
  OUT=$(EXTRA="$DATA" make --no-print-directory -C "$WORK" restore-test BACKUP="$backup" 2>&1)
  RC=$?
  expect "restore-test refuses, before starting, a server that could see the live data folder" 2 'It was not started'
  cp "$ROOT/compose.minecraft.yaml" "$WORK/compose.minecraft.yaml"

  sum=$(tree_sum "$DATA")
  # The shell points at the live folder on purpose: the test server must not use it.
  OUT=$(MC_DATA_DIR="$DATA" make --no-print-directory -C "$WORK" restore-test \
    SIGN="5 200 5" SIGN_TEXT="$SIGN_WORDS" 2>&1)
  RC=$?
  printf '%s\n' "$OUT" | sed -e "s|${HOME:-/nonexistent}|~|g" -e 's/^/    | /' >>"$RESULT"
  expect "make restore-test loads the newest backup (AT-11)" 0 'restore-test: passed'
  for want in 'PASS  Backup: .*mcms-20261220-180000' 'PASS  Publishes no port' 'PASS  Sees only the unpacked backup' \
    'PASS  No port is open on this Mac' 'PASS  Running versions match the manifest' \
    "PASS  Sign at 5 200 5 \(overworld\): .*$SIGN_WORDS" 'PASS  The backup holds no password' \
    'PASS  The test server and its folder are removed'; do
    printf '%s\n' "$OUT" | grep -Eq -- "$want"
    check $? "  restore-test: ${want#PASS  }"
  done
  [ "$(tree_sum "$DATA")" = "$sum" ]
  check $? "  the live data folder is unchanged"
  mk restore-test SIGN="5 201 5"
  expect "restore-test fails when the sign is not there" 2 'no sign found'

  # Lose the world, then bring it back.
  : >"$DATA/world/level.dat"
  mk up
  expect "A damaged world does not start" 2 'damaged'
  mk restore BACKUP="$backup"
  expect "make restore brings the backup back" 0 'restore: done'
  mk up
  expect "The restored world starts with make up" 0 '^ready:'
  if [ "$RC" -eq 0 ]; then
    out=$(read_sign)
    printf '%s' "$out" | grep -qF "$SIGN_WORDS"
    check $? "  the sign is there" "The server answered: $out"
    grep -Eq '^rcon\.password=.{8,}' "$DATA/server.properties"
    check $? "  the server made itself a new RCON password (the backup held none)"
    mk restore BACKUP="$backup"
    expect "make restore is refused while this server runs" 2 'server is running'
    mk stop
    expect "The restored world saves and stops cleanly" 0 'stopped: the world was saved'
  fi
}

if [ -n "$why" ]; then
  skip "Load a backup in a separate server, read the sign, and restore it as the live world" "$why"
else
  boot_checks
fi

# --- Nothing real was touched -------------------------------------------------------

say ""
say "Your own server"
[ "$(real_state)" = "$REAL_BEFORE" ]
check $? "Your server container is as it was"
if [ -n "$REAL_SUM" ]; then
  [ "$(tree_sum "$REAL_DATA")" = "$REAL_SUM" ]
  check $? "Your data folder is as it was (every file's checksum)"
else
  say "      Your data folder was not compared: the server is running, or there is none yet."
fi
remove_containers
[ -z "$(docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT")$(leftovers)" ]
check $? "No test container or folder is left"
finish
