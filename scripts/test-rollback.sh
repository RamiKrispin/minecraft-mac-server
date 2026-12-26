#!/bin/bash
# Rollback rehearsal (written for v0.0.3, plan step 5.3), on a disposable copy only.
#
# Usage:
#   scripts/test-rollback.sh                 newest stable Paper build of the
#                                            pinned Minecraft as the "upgrade"
#   scripts/test-rollback.sh --build N       Paper build N as the "upgrade"
#   scripts/test-rollback.sh --port N        port N and a 1 GB heap in the copy,
#                                            so your server can keep running
#
# It follows "Roll back an upgrade" in docs/08-operations.md, in a temporary
# copy of the repository with its own Compose project name and a disposable
# world:
#   1. Make a world with the current pins, place sign A, and take a backup
#      labelled pre-upgrade-test while the server runs.
#   2. "Upgrade": pin a newer Paper build in the copy, start it, check that the
#      newer build runs, place sign B, and stop.
#   3. make restore with the upgraded pins is refused (other versions), and the
#      data folder is left as it was.
#   4. Roll back: put the current pins back ("check out the previous release"),
#      make restore the pre-upgrade backup, make up.
#   5. The versions match the backup's manifest and the pins, sign A is there,
#      sign B is not, and the upgraded world was kept aside, not deleted.
#
# Your world, your backup folder, and your settings are never touched. Only the
# line MINECRAFT_EULA=TRUE is read from your .env. It needs 127.0.0.1:25565
# free (stop your server first, or run it through scripts/test-v0.1.0-all.sh
# --stop-server) unless --port names another port, the pinned image, and the internet to download the newer
# Paper build.
#
# Results: printed and saved under tmp/test-results/rollback-<time>.txt.
# Exit code: 0 PASS, 1 FAIL, 3 SKIP (a precondition is missing, nothing failed),
# 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '4,9p' "$0" | sed 's/^# \{0,1\}//'; }

NEW_BUILD=""
PORT=25565
while [ $# -gt 0 ]; do
  case "$1" in
    --build)
      [ $# -ge 2 ] && [[ "$2" =~ ^[0-9]+$ ]] || { echo "error: --build needs a build number" >&2; exit 2; }
      NEW_BUILD=$2
      shift
      ;;
    --port)
      [ $# -ge 2 ] && [[ "$2" =~ ^[1-9][0-9]{3,4}$ ]] && [ "$2" -ge 1024 ] && [ "$2" -le 65535 ] ||
        { echo "error: --port needs a port from 1024 to 65535" >&2; exit 2; }
      PORT=$2
      shift
      ;;
    -h | --help) usage; exit 0 ;;
    *) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
MAIN=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && MAIN=${MAIN%/.git}
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP ALLOW_VERSION_CHANGE MAKEFLAGS MFLAGS

STAMP=$(date '+%Y%m%d-%H%M%S')
RESULT_REL="tmp/test-results/rollback-$STAMP.txt"
RESULT="$ROOT/$RESULT_REL"
if ! git check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/rollback-test.XXXXXX") || exit 1
: >"$RESULT"

PROJECT="mcms-rb-$$"
SIGN_A="before upgrade $$"
SIGN_B="after upgrade $$"
WORK="$T/repo"
# Your real settings file, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_ENV=$SETTINGS_ENV
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
PIN_IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' config/versions.env)
PIN_MC=$(sed -n 's/^MINECRAFT_VERSION=//p' config/versions.env)
PIN_PAPER=$(sed -n 's/^PAPER_BUILD=//p' config/versions.env)

N_PASS=0 N_FAIL=0 N_SKIP=0
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); say "  FAIL  $1"; [ -z "${2:-}" ] || say "        $2"; }
skip() { N_SKIP=$((N_SKIP + 1)); say "  SKIP  $1"; [ -z "${2:-}" ] || say "        $2"; }
note() { say "        $1"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }

cleanup() {
  [ -d "$WORK" ] && (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  chmod -R u+w "${T:?}" 2>/dev/null
  rm -rf "${T:?}"
}
trap cleanup EXIT
trap 'say ""; say "Interrupted."; exit 130' INT TERM

finish() {
  [ -s "$T/make.log" ] && cp "$T/make.log" "$ROOT/tmp/test-results/rollback-$STAMP-make.log" 2>/dev/null &&
    note "make output: tmp/test-results/rollback-$STAMP-make.log"
  say ""
  say "=== Summary"
  say "Checks: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped"
  if [ "$N_FAIL" -gt 0 ]; then
    say "Result: FAIL"; rc=1
  elif [ "$N_SKIP" -gt 0 ]; then
    say "Result: SKIP (nothing failed, but the rehearsal did not run to the end)"; rc=3
  else
    say "Result: PASS"; rc=0
  fi
  say "Saved: $RESULT_REL"
  exit "$rc"
}

OUT="" RC=0
mk() { OUT=$(cd "$WORK" && make --no-print-directory "$@" 2>&1); RC=$?; printf '%s\n' "--- make $*" "$OUT" >>"$T/make.log"; }
# The first world: there is no record yet, and the operator types that it is new.
mk_first() { OUT=$(cd "$WORK" && printf 'new world\n' | make --no-print-directory data-init 2>&1); RC=$?; printf '%s\n' "--- make data-init" "$OUT" >>"$T/make.log"; }
expect() { # expect NAME WANT_RC PATTERN
  if [ "$RC" -eq "$2" ] && printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    pass "$1"
    return 0
  fi
  fail "$1" "exit $RC (wanted $2): $(printf '%s\n' "$OUT" | grep -E 'FAIL|REFUSED|error' | head -2 | tr '\n' ' ')"
  return 1
}
cid() { docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$PROJECT" 2>/dev/null | head -1; }
rcon() { docker exec "$(cid)" rcon-cli "$@" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | tr -d '\r'; }
# block_text X: the sign text at X 200 5 (or the server's answer).
block_text() {
  local i out=""
  rcon "forceload add 5 5" >/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$(rcon "data get block $1 200 5 front_text.messages")
    case "$out" in *"not loaded"* | '') sleep 2 ;; *) break ;; esac
  done
  printf '%s' "$out"
}
place_sign() { # place_sign X WORDS
  rcon "forceload add 5 5" >/dev/null
  sleep 3
  rcon "setblock $1 200 5 minecraft:oak_sign{front_text:{messages:[\"$2\",\"\",\"\",\"\"]}}" >/dev/null
}
set_paper() { sed -i '' "s/^PAPER_BUILD=.*/PAPER_BUILD=$1/" "$WORK/config/versions.env"; }

say "Rollback rehearsal: $(git rev-parse --abbrev-ref HEAD) at $(git rev-parse --short HEAD), $(date '+%Y-%m-%d %H:%M %Z')"
say "Pins: Minecraft $PIN_MC, Paper build $PIN_PAPER"

# --- Preconditions --------------------------------------------------------------------

say ""
say "=== Preconditions"
EULA=FALSE
for f in "$REAL_ENV" "$ROOT/.env" "$MAIN/.env"; do
  if [ -f "$f" ]; then
    sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && EULA=TRUE
    break
  fi
done
why=""
if ! docker info >/dev/null 2>&1; then
  why="Docker Desktop is not running"
elif [ "$EULA" != TRUE ]; then
  why="the Minecraft EULA is not accepted: set MINECRAFT_EULA=TRUE in .env yourself"
elif nc -z -G 2 127.0.0.1 "$PORT" >/dev/null 2>&1; then
  why="something listens on 127.0.0.1:$PORT (your server?): run make stop, or name another port with --port"
elif ! docker image inspect "$PIN_IMAGE" >/dev/null 2>&1; then
  why="the pinned image is not present (nothing is pulled here)"
fi
if [ -z "$why" ] && [ -z "$NEW_BUILD" ]; then
  NEW_BUILD=$(curl -fsS --max-time 20 "https://fill.papermc.io/v3/projects/paper/versions/$PIN_MC/builds" 2>/dev/null |
    python3 -c 'import json,sys
try:
    b=[x["id"] for x in json.load(sys.stdin) if x.get("channel")=="STABLE"]
    print(max(b) if b else "")
except Exception:
    print("")' 2>/dev/null)
  [ -n "$NEW_BUILD" ] || why="the Paper build list could not be read (no internet?); name a build with --build N"
fi
if [ -z "$why" ] && [ "$NEW_BUILD" -le "$PIN_PAPER" ]; then
  why="no stable Paper build for Minecraft $PIN_MC is newer than the pinned $PIN_PAPER; name one with --build N"
fi
if [ -n "$why" ]; then
  skip "the rollback rehearsal" "$why"
  finish
fi
pass "Docker, the EULA, a free port, and the pinned image"
pass "Upgrade to rehearse: Paper build $PIN_PAPER -> $NEW_BUILD (Minecraft $PIN_MC), in the copy only"

# --- The disposable copy --------------------------------------------------------------

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$WORK/runtime/backups" &&
  cp Makefile .env.example .gitignore VERSION compose.minecraft.yaml "$WORK/" &&
  cp config/versions.env "$WORK/config/" && cp scripts/*.sh "$WORK/scripts/" && cp scripts/lib/*.sh "$WORK/scripts/lib/" || {
  fail "the temporary copy could be made"
  finish
}
sed "s/^name: .*/name: $PROJECT/" compose.yaml >"$WORK/compose.yaml"
# Preflight has its own tests ("make test"). Here it always passes when the
# start gate runs it, and is the real one when backup.sh reads the Mac role.
mv "$WORK/scripts/preflight.sh" "$WORK/scripts/preflight-real.sh"
cat >"$WORK/scripts/preflight.sh" <<'STUB'
#!/bin/bash
if [ "${BASH_SOURCE[0]}" = "$0" ]; then echo "stand-in preflight"; exit 0; fi
. "$(dirname "${BASH_SOURCE[0]}")/preflight-real.sh"
STUB
chmod +x "$WORK/scripts/"*.sh
sed -e 's|^MC_DATA_DIR=.*|MC_DATA_DIR=./runtime/data|' -e 's|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=./runtime/backups|' \
  -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=2G|' -e 's|^MINECRAFT_EULA=.*|MINECRAFT_EULA=TRUE|' .env.example >"$SETTINGS/.env"
chmod 600 "$SETTINGS/.env"
printf '| Mac role | development |\n' >"$SETTINGS/site-profile.md"
if [ "$PORT" -ne 25565 ]; then
  # Only the port on this Mac changes; the start gate of the copy expects it.
  sed -i '' "s/published: \"25565\"/published: \"$PORT\"/" "$WORK/compose.minecraft.yaml"
  sed -i '' 's/\$SRV_BIND:\$SRV_PORT/$SRV_BIND:'"$PORT"'/g' "$WORK/scripts/server.sh"
  sed -i '' 's/^MC_HEAP_SIZE=.*/MC_HEAP_SIZE=1G/' "$SETTINGS/.env"
fi
if ! grep -qx "name: $PROJECT" "$WORK/compose.yaml"; then
  fail "the copy has its own Compose project name"
  finish
fi
note "Temporary copy, project $PROJECT. A first boot downloads the server files."

# --- 1. Before the upgrade ------------------------------------------------------------

say ""
say "=== 1. The world before the upgrade, and its pre-upgrade backup"
mk_first
expect "make a disposable world with the current pins (make data-init)" 0 'data-init: done' || finish
mk up
expect "start it (make up): Paper build $PIN_PAPER runs" 0 "Running Paper build $PIN_PAPER " || finish
place_sign 5 "$SIGN_A"
out=$(block_text 5)
printf '%s' "$out" | grep -qF "$SIGN_A"
check $? "sign A is placed" "The server answered: $out"
mk backup LABEL=pre-upgrade-test
expect "make backup LABEL=pre-upgrade-test, while the server runs" 0 'Nothing pruned' || finish
BK=$(ls -t "$WORK"/runtime/backups/mcms-*-pre-upgrade-test.tar.gz 2>/dev/null | head -1)
[ -n "$BK" ] || { fail "the pre-upgrade backup is in the backup folder"; finish; }
pass "the pre-upgrade backup is in the backup folder: $(basename "$BK")"
mk stop
expect "make stop saves the world" 0 'stopped: the world was saved' || finish

# --- 2. The upgrade -------------------------------------------------------------------

say ""
say "=== 2. The upgrade (Paper build $NEW_BUILD, in the copy only)"
set_paper "$NEW_BUILD"
mk up
expect "make up with the newer pin: Paper build $NEW_BUILD runs" 0 "Running Paper build $NEW_BUILD " || finish
place_sign 6 "$SIGN_B"
out=$(block_text 6)
printf '%s' "$out" | grep -qF "$SIGN_B"
check $? "sign B is placed on the upgraded world" "The server answered: $out"
mk stop
expect "make stop saves the upgraded world" 0 'stopped: the world was saved' || finish

# --- 3. Restore refuses to mix versions -----------------------------------------------

say ""
say "=== 3. The backup is not opened with the newer pins"
before=$(ls -d "$WORK"/runtime/data.before-restore-* 2>/dev/null | wc -l | tr -d ' ')
mk restore BACKUP="$BK"
expect "make restore with the upgraded pins is refused" 2 'other versions'
after=$(ls -d "$WORK"/runtime/data.before-restore-* 2>/dev/null | wc -l | tr -d ' ')
[ "$before" = "$after" ] && [ -f "$WORK/runtime/data/world/level.dat" ]
check $? "the refused restore left the data folder as it was"

# --- 4. The rollback ------------------------------------------------------------------

say ""
say "=== 4. Roll back (docs/08-operations.md, Roll back an upgrade)"
cp config/versions.env "$WORK/config/versions.env"
cmp -s config/versions.env "$WORK/config/versions.env"
check $? "the previous pins are back (stands in for git checkout <previous-tag>)"
mk restore BACKUP="$BK"
expect "make restore BACKUP=<the pre-upgrade backup>" 0 'Versions match' || finish
aside=$(ls -d "$WORK"/runtime/data.before-restore-* 2>/dev/null | head -1)
[ -n "$aside" ] && [ -f "$aside/world/level.dat" ]
check $? "the upgraded world is kept aside, not deleted ($(basename "${aside:-none}"))"
mk up
expect "make up after the rollback: Paper build $PIN_PAPER runs again" 0 "Running Paper build $PIN_PAPER " || finish

# --- 5. The result --------------------------------------------------------------------

say ""
say "=== 5. After the rollback"
mf=$(tar -xOqf "$BK" manifest.txt 2>/dev/null)
mf_get() { printf '%s\n' "$mf" | sed '/^files:$/,$d' | sed -n "s/^$1=//p" | head -1; }
[ "$(mf_get MINECRAFT_VERSION)" = "$PIN_MC" ] && [ "$(mf_get PAPER_BUILD)" = "$PIN_PAPER" ] &&
  [ "$(mf_get MINECRAFT_IMAGE)" = "$PIN_IMAGE" ] &&
  printf '%s\n' "$OUT" | grep -q "Running Minecraft $PIN_MC " && printf '%s\n' "$OUT" | grep -q "Running Paper build $PIN_PAPER "
check $? "the running versions match the backup's manifest and the pins (Minecraft $PIN_MC, Paper $PIN_PAPER)"
out=$(block_text 5)
printf '%s' "$out" | grep -qF "$SIGN_A"
check $? "sign A, from before the upgrade, is there" "The server answered: $out"
out=$(block_text 6)
! printf '%s' "$out" | grep -qF "$SIGN_B"
check $? "sign B, placed after the upgrade, is gone (play since the upgrade is lost)" "The server answered: $out"
mk stop
expect "make stop after the rollback" 0 'stopped: the world was saved'

finish
