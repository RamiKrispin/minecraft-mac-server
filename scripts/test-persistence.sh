#!/bin/bash
# AT-02: the world survives removing the container and creating a new one, and so
# does the allowlist, which is also in a new backup.
#
# Usage:
#   scripts/test-persistence.sh              on 127.0.0.1:25565, which must be free
#   scripts/test-persistence.sh --port N     port N and a 1 GB heap in the copy, so
#                                            your server can keep running
#
# In a temporary copy of the repository with its own Compose project name and a
# disposable world: place a sign, make stop, REMOVE the container, make up, and
# read the sign again from the new container. The same check is part 2 of
# scripts/test-v0.0.3.sh, which only passes for release 0.0.3. A made-up account
# goes through the same steps on the allowlist.
#
# Your world, your backup folder, and your settings are never touched. Only the
# line MINECRAFT_EULA=TRUE is read from your .env.
#
# Results: printed and saved under tmp/test-results/persistence-<time>.txt.
# Exit code: 0 PASS, 1 FAIL, 3 SKIP (a precondition is missing, nothing failed),
# 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '5,8p' "$0" | sed 's/^# \{0,1\}//'; }

PORT=25565
while [ $# -gt 0 ]; do
  case "$1" in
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
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP MAKEFLAGS MFLAGS

STAMP=$(date '+%Y%m%d-%H%M%S')
RESULT_REL="tmp/test-results/persistence-$STAMP.txt"
RESULT="$ROOT/$RESULT_REL"
if ! git check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/persistence-test.XXXXXX") || exit 1
: >"$RESULT"

PROJECT="mcms-ps-$$"
SIGN="persistence sign $$"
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
  [ -s "$T/make.log" ] && cp "$T/make.log" "$ROOT/tmp/test-results/persistence-$STAMP-make.log" 2>/dev/null &&
    note "make output: tmp/test-results/persistence-$STAMP-make.log"
  say ""
  say "=== Summary"
  say "Checks: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped"
  if [ "$N_FAIL" -gt 0 ]; then
    say "Result: FAIL"; rc=1
  elif [ "$N_SKIP" -gt 0 ]; then
    say "Result: SKIP (nothing failed, but the check did not run to the end)"; rc=3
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
read_sign() {
  local i out=""
  rcon "forceload add 5 5" >/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$(rcon "data get block 5 200 5 front_text.messages")
    case "$out" in *"not loaded"* | '') sleep 2 ;; *) break ;; esac
  done
  printf '%s' "$out"
}

say "AT-02, the world survives a new container: $(git rev-parse --abbrev-ref HEAD) at $(git rev-parse --short HEAD), $(date '+%Y-%m-%d %H:%M %Z')"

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
if [ -n "$why" ]; then
  skip "the world survives removing and recreating the container" "$why"
  finish
fi

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$WORK/runtime/backups" &&
  cp Makefile .env.example .gitignore VERSION compose.minecraft.yaml "$WORK/" &&
  cp config/versions.env "$WORK/config/" && cp scripts/*.sh "$WORK/scripts/" && cp scripts/lib/*.sh "$WORK/scripts/lib/" || {
  fail "the temporary copy could be made"
  finish
}
sed "s/^name: .*/name: $PROJECT/" compose.yaml >"$WORK/compose.yaml"
# Preflight has its own tests. Here it always passes when the start gate runs it,
# and is the real one when backup.sh reads the Mac role.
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

mk_first
expect "make a disposable world (make data-init)" 0 'data-init: done' || finish
# A made-up account the server already knows, so it needs no lookup.
printf '[{"name":"McmsTestOne","uuid":"11111111-1111-4111-8111-111111111111","expiresOn":"2099-01-01 00:00:00 +0000"}]\n' >"$WORK/runtime/data/usercache.json"
mk up
expect "start it (make up)" 0 '^ready:' || finish
mk player-add NAME=McmsTestOne
expect "a player is added to the allowlist" 0 'McmsTestOne is on the allowlist'
c1=$(cid)
rcon "forceload add 5 5" >/dev/null
sleep 3
rcon "setblock 5 200 5 minecraft:oak_sign{front_text:{messages:[\"$SIGN\",\"\",\"\",\"\"]}}" >/dev/null
out=$(read_sign)
printf '%s' "$out" | grep -qF "$SIGN"
check $? "a sign is placed" "The server answered: $out"
mk stop
expect "make stop saves the world" 0 'stopped: the world was saved' || finish
(cd "$WORK" && docker compose --env-file "$SETTINGS/.env" rm -f -s >/dev/null 2>&1)
[ -n "$c1" ] && [ -z "$(cid)" ]
check $? "the container is removed"
mk up
expect "make up creates a new container from the same data folder" 0 '^ready:' || finish
c2=$(cid)
[ -n "$c2" ] && [ "$c2" != "$c1" ]
check $? "it is a different container"
out=$(read_sign)
printf '%s' "$out" | grep -qF "$SIGN"
check $? "the sign is still there" "The server answered: $out"
mk players
expect "the player is still on the allowlist of the new container" 0 '^  McmsTestOne$'
mk backup LABEL=allowlist-test
BK=$(ls -t "$WORK"/runtime/backups/mcms-*-allowlist-test.tar.gz 2>/dev/null | head -1)
[ "$RC" -eq 0 ] && [ -n "$BK" ] && tar -xOzf "$BK" 2>/dev/null '*whitelist.json' | grep -q '"McmsTestOne"'
check $? "the player is on the allowlist inside a new backup" "make backup: exit $RC"
mk stop
expect "the new container stops cleanly" 0 'stopped: the world was saved'

finish
