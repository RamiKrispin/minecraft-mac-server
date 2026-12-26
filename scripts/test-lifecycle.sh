#!/bin/bash
# Tests for scripts/server.sh: the data folder rules, the start gate, data-init,
# stop, and the read-only inspect.
#
# Everything runs in a temporary copy of the repository under tmp/, with its
# own Compose project name (written into the copy's compose.yaml), a throwaway
# .env with MINECRAFT_EULA=FALSE, a fake level.dat, and a stand-in preflight.
# Your .env, data folder, and server container are never read or touched; the
# last checks confirm it.
#
# No Minecraft server runs. Most Docker checks only create a container and
# remove it. One check starts a container to test the startup failure path:
# with the EULA not accepted, the image exits before it downloads or runs
# Paper. It is skipped when something already listens on 127.0.0.1:25565.
#
# Needs Docker Desktop running and the pinned image already present (nothing
# is pulled). Must run on the stock macOS /bin/bash 3.2.
# Results are printed and saved under tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-lc-$$"
RESULT_REL="tmp/test-results/lifecycle-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
SENTINEL=lifecycle-test-sentinel-value

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES UP_TIMEOUT

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/lifecycle-test.XXXXXX") || exit 1
WORK="$T/repo"
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
DATA="$WORK/runtime/data"

PASSED=0
FAILED=0
SKIPPED=0
OUT=""
RC=0
: >"$RESULT"

say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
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

cleanup() {
  if [ -d "$WORK" ]; then
    (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  fi
  rm -rf "$T"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# srv ARGS...: server.sh in the copy. Sets OUT and RC. Extra variables go
# before it through env, e.g. "srv_env COMPOSE_FILE=x -- up".
srv() {
  OUT=$(cd "$WORK" && ./scripts/server.sh "$@" 2>&1 </dev/null)
  RC=$?
}
# A first run: no record yet, and the operator types that it is a new world.
srv_first() {
  rm -f "${SETTINGS:?}/world-state"
  OUT=$(printf 'new world\n' | (cd "$WORK" && ./scripts/server.sh data-init) 2>&1)
  RC=$?
}
srv_env() {
  local vars=()
  while [ "$1" != "--" ]; do
    vars+=("$1")
    shift
  done
  shift
  OUT=$(cd "$WORK" && env "${vars[@]}" ./scripts/server.sh "$@" 2>&1)
  RC=$?
}

test_containers() {
  docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT" 2>/dev/null | wc -l | tr -d ' '
}
real_containers() {
  docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$REAL_PROJECT" 2>/dev/null | sort | tr '\n' ' '
}

# Checksums of every file and the list of every path in the copy.
tree_sum() {
  (cd "$WORK" && find . -print | sort && find . -type f -exec shasum {} + | sort) | shasum | cut -c1-40
}

# expect NAME WANT_RC PATTERN [NO_CONTAINER]: checks the last run.
expect() {
  local name=$1 want=$2 pattern=$3 nocont=${4:-}
  if [ "$RC" -ne "$want" ]; then
    fail "$name" "exit code $RC, expected $want. Output: $(printf '%s' "$OUT" | grep -E 'FAIL|refuse' | head -2 | tr '\n' ' ')"
  elif ! printf '%s\n' "$OUT" | grep -Eq "$pattern"; then
    fail "$name" "output lacks /$pattern/. Output: $(printf '%s' "$OUT" | grep -E 'FAIL' | head -2 | tr '\n' ' ')"
  elif printf '%s\n' "$OUT" | grep -qF "$SENTINEL"; then
    fail "$name" "the output shows a secret value"
  elif [ -n "$nocont" ] && [ "$(test_containers)" != 0 ]; then
    fail "$name" "a test container exists afterwards"
  else
    pass "$name"
  fi
}

set_env() {
  local tmp="$SETTINGS/.env.tmp"
  grep -v "^$1=" "$SETTINGS/.env" >"$tmp"
  printf '%s=%s\n' "$1" "$2" >>"$tmp"
  mv "$tmp" "$SETTINGS/.env"
  chmod 600 "$SETTINGS/.env"
}

# Fresh copy of the Compose files with the test project name.
reset_compose() {
  cp "$ROOT/compose.minecraft.yaml" "$WORK/"
  sed "s/^name: .*/name: $TEST_PROJECT/" "$ROOT/compose.yaml" >"$WORK/compose.yaml"
  rm -f "$WORK/compose.override.yaml"
}

make_world() {
  rm -rf "$DATA"
  mkdir -p "$DATA/world"
  printf 'test level data\n' >"$DATA/world/level.dat"
}

say "Lifecycle checks (scripts/server.sh), $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
say "Working tree changes included: $(git -C "$ROOT" status --porcelain -- scripts/server.sh compose.yaml compose.minecraft.yaml Makefile | wc -l | tr -d ' ') file(s)"
say "Test project: $TEST_PROJECT"
say ""

if ! docker info >/dev/null 2>&1; then
  skip "All checks" "Docker is not running. Start Docker Desktop and run again."
  say ""
  say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
  say "Result: INCOMPLETE"
  exit 1
fi
IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$ROOT/config/versions.env")
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  skip "All checks" "The pinned image is not present. This script does not pull it."
  say "Result: INCOMPLETE"
  exit 1
fi
REAL_BEFORE=$(real_containers)

mkdir -p "$WORK/config" "$WORK/scripts/lib" "$WORK/runtime" || exit 1
cp "$ROOT/Makefile" "$ROOT/.env.example" "$ROOT/.gitignore" "$ROOT/VERSION" "$WORK/" || exit 1
cp "$ROOT/config/versions.env" "$WORK/config/" || exit 1
cp "$ROOT/scripts/server.sh" "$WORK/scripts/" || exit 1
cp "$ROOT/scripts/lib/"*.sh "$WORK/scripts/lib/" || exit 1
# Stand-in preflight: the real one is tested by "make test".
cat >"$WORK/scripts/preflight.sh" <<'EOF'
#!/bin/bash
echo "stand-in preflight"
[ "${STUB_PREFLIGHT_RC:-0}" -eq 0 ] || echo "  FAIL  stand-in failure"
exit "${STUB_PREFLIGHT_RC:-0}"
EOF
chmod +x "$WORK/scripts/preflight.sh" "$WORK/scripts/server.sh"
sed "s|^MC_DATA_DIR=.*|MC_DATA_DIR=./runtime/data|" "$ROOT/.env.example" >"$SETTINGS/.env"
chmod 600 "$SETTINGS/.env"
reset_compose
# This Mac may run the world: the record itself is tested by test-play-block.sh.
test_record "$WORK" active || exit 1

say "Data folder rules for make up"
rm -rf "$DATA"
srv up
expect "up refuses a missing data folder" 1 'data folder does not exist' nocontainer
[ ! -e "$DATA" ] && pass "up did not create the missing folder" || fail "up did not create the missing folder"

mkdir -p "$DATA"
srv up
expect "up refuses an empty data folder" 1 'No saved world' nocontainer

printf 'x\n' >"$DATA/other.txt"
srv up
expect "up refuses a folder with files but no world" 1 'No saved world' nocontainer

rm -rf "$DATA"
printf 'x\n' >"$DATA"
srv up
expect "up refuses a file in place of the folder" 1 'is a file' nocontainer
rm -f "$DATA"

mkdir -p "$DATA/world"
: >"$DATA/world/level.dat"
srv up
expect "up refuses an empty level.dat" 1 'damaged' nocontainer

ln -s "$T/nowhere" "$T/link"
set_env MC_DATA_DIR "$T/link"
srv up
expect "up refuses a broken link" 1 'link to something that does not exist' nocontainer
set_env MC_DATA_DIR ./runtime/data
rm -f "$T/link"

say ""
say "Overrides (refused before anything is created)"
make_world
srv_env COMPOSE_PROJECT_NAME=other -- up
expect "COMPOSE_PROJECT_NAME in the shell is refused" 1 'COMPOSE_PROJECT_NAME is set' nocontainer
srv_env COMPOSE_FILE=compose.yaml -- up
expect "COMPOSE_FILE in the shell is refused" 1 'COMPOSE_FILE is set' nocontainer
srv_env COMPOSE_ENV_FILES=.env -- up
expect "COMPOSE_ENV_FILES in the shell is refused" 1 'COMPOSE_ENV_FILES is set' nocontainer
cp "$SETTINGS/.env" "$T/env.saved"
set_env COMPOSE_PROJECT_NAME other
srv up
expect "COMPOSE_PROJECT_NAME in .env is refused" 1 'Compose settings in .env' nocontainer
cp "$T/env.saved" "$SETTINGS/.env"
cat >"$WORK/compose.override.yaml" <<'EOF'
services:
  minecraft:
    ports:
      - "25575:25575"
EOF
srv up
expect "compose.override.yaml publishing 25575 is refused" 1 'compose.override.yaml is present' nocontainer
reset_compose
srv_env STUB_PREFLIGHT_RC=1 -- up
expect "A failed preflight stops the start" 1 'Preflight did not pass' nocontainer

say ""
say "Resolved configuration and container checks (created, never started)"
# Edits to the tracked Compose files of the copy, as a careless change would.
perl -pe 's|^(      - target: 25565)$|      - target: 25575\n        published: "25575"\n        host_ip: 127.0.0.1\n        protocol: tcp\n$1|' \
  "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "A second published port (25575) is refused" 1 'exactly one port' nocontainer
reset_compose

sed 's|host_ip: \${MC_BIND_ADDRESS:-127.0.0.1}|host_ip: 0.0.0.0|' "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "A wildcard bind address is refused" 1 'wildcard' nocontainer
reset_compose

perl -pe 's|^(        target: /data)$|$1\n      - type: bind\n        source: ./runtime\n        target: /extra|' \
  "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "A second mounted folder is refused" 1 'exactly one folder' nocontainer
reset_compose

DIGEST=${IMAGE#*@}
sed "s|^    image: .*|    image: itzg/minecraft-server@$DIGEST|" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "An image other than the pinned reference: container checked and removed" 1 'FAIL  Image is the pinned image' nocontainer
printf '%s\n' "$OUT" | grep -q 'nothing was started' && pass "  ... and the output says nothing was started" || fail "  ... and the output says nothing was started"
reset_compose

sed 's|^      VERSION: .*|      VERSION: "26.2"|' "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "A Minecraft version other than the pin: refused and removed" 1 'FAIL  Paper build' nocontainer
reset_compose

# Who may join: each setting off, and each one missing.
for key in ONLINE_MODE ENABLE_WHITELIST ENFORCE_WHITELIST; do
  want='FAIL  Allowlist on and enforced'
  [ "$key" != ONLINE_MODE ] || want='FAIL  World name world, online mode on'
  sed "s|^      $key: .*|      $key: \"FALSE\"|" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
  srv up
  expect "$key off: refused and removed" 1 "$want" nocontainer
  sed "/^      $key: /d" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
  srv up
  expect "$key missing: refused and removed" 1 "$want" nocontainer
done
reset_compose

perl -pe 's|^    restart: unless-stopped$|    restart: unless-stopped\n    privileged: true|' "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "A privileged container: refused and removed" 1 'FAIL  Not privileged' nocontainer
reset_compose

perl -pe "s|^      ENABLE_RCON: \"TRUE\"\$|      ENABLE_RCON: \"TRUE\"\n      RCON_PASSWORD: \"$SENTINEL\"|" "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
srv up
expect "An RCON password in the container: refused, removed, value never shown" 1 'FAIL  No RCON password' nocontainer
reset_compose

say ""
say "Start failure path (EULA not accepted; Paper never runs)"
if nc -z -G 2 127.0.0.1 25565 >/dev/null 2>&1; then
  skip "Start failure path" "Something already listens on 127.0.0.1:25565."
else
  make_world
  OUT=$(cd "$WORK" && UP_TIMEOUT=60 ./scripts/server.sh up 2>&1)
  RC=$?
  expect "Gate passes, then a server that exits during startup is reported" 1 'stopped during startup'
  for line in 'PASS  Publishes only TCP 25565 on 127.0.0.1' 'PASS  Mounts only the data folder on /data' \
    'PASS  Image is the pinned image' 'PASS  Image is linux/arm64' 'PASS  Paper build' \
    'PASS  Java 25 in the image' 'PASS  Allowlist on and enforced' 'PASS  No RCON password' 'PASS  Started'; do
    printf '%s\n' "$OUT" | grep -qF "$line" && pass "  gate: $line" || fail "  gate: $line"
  done
  st=$(docker ps -a --filter "label=com.docker.compose.project=$TEST_PROJECT" --format '{{.State}}' | head -1)
  [ "$st" = exited ] && pass "  the container is stopped, not restarting in a loop" || fail "  the container is stopped, not restarting in a loop" "State: '$st'"
  [ -f "$DATA/world/level.dat" ] && [ "$(cat "$DATA/world/level.dat")" = "test level data" ] &&
    pass "  the saved world is unchanged" || fail "  the saved world is unchanged"

  srv stop
  expect "stop on a stopped server does nothing" 0 'nothing to stop'
fi
(cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)

say ""
say "inspect (read-only)"
make_world
before=$(tree_sum)
n_before=$(test_containers)
srv inspect
expect "inspect reports the saved world" 0 'Saved world present'
[ "$(tree_sum)" = "$before" ] && pass "  inspect changed no file" || fail "  inspect changed no file"
[ "$(test_containers)" = "$n_before" ] && pass "  inspect created no container" || fail "  inspect created no container"
rm -rf "$DATA"
before=$(tree_sum)
srv inspect
expect "inspect reports a missing folder" 0 'Missing: nothing at ./runtime/data'
[ "$(tree_sum)" = "$before" ] && [ ! -e "$DATA" ] && pass "  inspect created nothing" || fail "  inspect created nothing"
mkdir -p "$DATA"
srv inspect
expect "inspect reports an empty folder" 0 'folder is empty'
printf 'x\n' >"$DATA/other.txt"
srv inspect
expect "inspect reports files but no world" 0 'holds files but no saved world'
srv_env COMPOSE_FILE=compose.yaml -- inspect
expect "inspect reports an override" 0 'Compose overrides in play'

say ""
say "data-init"
make_world
before=$(tree_sum)
srv data-init
expect "data-init on an existing world does nothing" 0 'Nothing to do'
[ "$(tree_sum)" = "$before" ] && pass "  the existing world is unchanged" || fail "  the existing world is unchanged"

rm -rf "$DATA"
mkdir -p "$DATA"
printf 'keep me\n' >"$DATA/other.txt"
srv_first
expect "data-init refuses a folder with files but no world" 1 'holds files but no saved world' nocontainer
[ "$(cat "$DATA/other.txt")" = "keep me" ] && [ ! -e "$DATA/world" ] && pass "  the folder was not changed" || fail "  the folder was not changed"

rm -rf "$DATA"
rm -f "${SETTINGS:?}/world-state"
srv_env STUB_PREFLIGHT_RC=1 -- data-init
expect "data-init stops at a failed preflight" 1 'Preflight did not pass' nocontainer
[ ! -e "$DATA" ] && pass "  the folder was not created" || fail "  the folder was not created"

set_env MC_DATA_DIR "$T/no-parent/data"
srv_first
expect "data-init refuses a folder whose parent is missing (outside the repository)" 1 'folder that should contain the data folder does not exist' nocontainer
[ ! -e "$T/no-parent" ] && pass "  nothing was created" || fail "  nothing was created"
set_env MC_DATA_DIR ./runtime/data

sed 's|^      VERSION: .*|      VERSION: "26.2"|' "$ROOT/compose.minecraft.yaml" >"$WORK/compose.minecraft.yaml"
rm -rf "$DATA"
srv_first
expect "data-init: a failed container check removes the container" 1 'FAIL  Paper build' nocontainer
[ ! -e "$DATA" ] && pass "  the empty folder it created was removed" || fail "  the empty folder it created was removed"
reset_compose

# Unmounted external drive: the volume folder exists but is not a mount point.
(
  # shellcheck source=server.sh
  . "$WORK/scripts/server.sh"
  SRV_VOLUMES_ROOT="$T/Volumes"
  mkdir -p "$SRV_VOLUMES_ROOT/Plain"
  r=""
  on_unmounted_volume "$SRV_VOLUMES_ROOT/Plain/mc" && r="${r}a"
  on_unmounted_volume "$SRV_VOLUMES_ROOT/Gone/mc" && r="${r}b"
  on_unmounted_volume "$T/elsewhere/mc" || r="${r}c"
  on_unmounted_volume "/Volumes" || r="${r}d"
  [ "$r" = abcd ]
) && pass "A folder under an unmounted drive is detected (not created)" ||
  fail "A folder under an unmounted drive is detected (not created)"

# wait_healthy counts only restarts during the wait: a running server that
# Docker restarted once before is not treated as failing (stand-in status).
(
  # shellcheck source=server.sh
  . "$WORK/scripts/server.sh"
  sleep() { :; }
  container_status() { ST_STATUS=running ST_HEALTH=$FAKE_HEALTH ST_RESTARTS=$FAKE_RESTARTS; }
  r=""
  FAKE_HEALTH=healthy FAKE_RESTARTS=1
  wait_healthy cid 60 1 && r="${r}a"
  FAKE_HEALTH=starting FAKE_RESTARTS=2
  wait_healthy cid 60 1
  [ $? -eq 2 ] && r="${r}b"
  FAKE_HEALTH=starting FAKE_RESTARTS=1
  wait_healthy cid 60
  [ $? -eq 2 ] && r="${r}c"
  [ "$r" = abc ]
) && pass "wait_healthy counts only restarts that happen during the wait" ||
  fail "wait_healthy counts only restarts that happen during the wait"

# After the start: the running server's own server.properties. Stand-ins for the
# container, so no server runs. A server that would let anyone in is stopped.
say ""
say "Online mode and the allowlist after the start (stand-in server)"
# started TEXT: writes server.properties and runs the after-start checks. Sets
# OUT and RC; OUT has "STOPPED" when the server was stopped.
started() {
  mkdir -p "$DATA"
  if [ "$1" = none ]; then rm -f "$DATA/server.properties"; else printf "$1" >"$DATA/server.properties"; fi
  OUT=$(
    # shellcheck source=server.sh
    . "$WORK/scripts/server.sh"
    SRV_CID=cid SRV_DATA=$DATA SRV_BIND=127.0.0.1 SRV_TIMEOUT=60
    wait_healthy() { ST_STARTED=now ST_NAME=stand-in; }
    check_live_ports() { :; }
    read_running_versions() { RUN_JAVA=25 RUN_MINECRAFT=x RUN_PAPER_FULL=x; }
    check_running_versions() { :; }
    clean_stop() { echo STOPPED; }
    wait_and_report up
  )
  RC=$?
}
started 'online-mode=true\nwhite-list=true\nenforce-whitelist=true\n'
expect "All three on: ready" 0 '^ready: '
started 'online-mode = TRUE \r\nwhite-list: true\r\nenforce-whitelist=true\r\n'
expect "Other spellings the server accepts: ready" 0 '^ready: '
for key in online-mode white-list enforce-whitelist; do
  started "online-mode=true\\nwhite-list=true\\nenforce-whitelist=true\\n$key=false\\n"
  expect "$key=false: refused" 2 "server.properties has: $key=false"
  case "$OUT" in *STOPPED*) pass "  the server is stopped" ;; *) fail "  the server is stopped" ;; esac
done
started 'online-mode=true\nenforce-whitelist=true\n#white-list=true\n'
expect "white-list missing: refused and stopped" 2 'white-list=\(not set\)'
started none
expect "server.properties missing: refused and stopped" 2 'could not be read'
case "$OUT" in *STOPPED*ready:* | *ready:*) fail "  ready is not printed" ;; *) pass "  ready is not printed" ;; esac

say ""
say "The real server"
REAL_AFTER=$(real_containers)
if [ "$REAL_BEFORE" = "$REAL_AFTER" ]; then
  pass "Real project ($REAL_PROJECT) containers unchanged (${REAL_AFTER:-none})"
else
  fail "Real project ($REAL_PROJECT) containers unchanged" "Before: '${REAL_BEFORE}', after: '${REAL_AFTER}'."
fi
(cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
[ "$(test_containers)" = 0 ] && pass "No test container left behind" || fail "No test container left behind"

say ""
say "Summary: $PASSED passed, $FAILED failed, $SKIPPED skipped"
say "Results saved to $RESULT_REL"
if [ "$FAILED" -gt 0 ]; then
  say "Result: FAIL"
  exit 1
elif [ "$SKIPPED" -gt 0 ]; then
  say "Result: INCOMPLETE (a check was skipped)"
  exit 1
fi
say "Result: PASS"
