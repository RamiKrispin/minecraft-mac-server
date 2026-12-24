#!/bin/bash
# Checks for the Compose runtime settings: the fixed project name, no RCON
# password in the configuration, the fixed world name, a data folder that is
# never created, and container log rotation (0.0.3).
#
# Runs in a temporary copy of the Compose files with a throwaway .env and its
# own project name. It does not read your .env, pull an image, or start a
# server: the Docker checks only create a container (nothing runs, no port is
# opened) and remove it again. Your real server's container is never touched;
# the last check confirms it.
#
# Needs Docker Desktop running and the pinned image already present. Must run
# on the stock macOS /bin/bash 3.2.
# Results are printed and saved under tmp/test-results/ (ignored by Git).

set -u
export LC_ALL=C

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-test-$$"
RESULT_REL="tmp/test-results/compose-runtime-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"

# Settings in your shell would override the throwaway .env and the project.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
# Under the repository (and so under /Users), which Docker Desktop shares.
T=$(mktemp -d "$ROOT/tmp/compose-runtime-test.XXXXXX") || exit 1
WORK="$T/repo"
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1

PASSED=0
FAILED=0
SKIPPED=0
: >"$RESULT"

say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { PASSED=$((PASSED + 1)); say "PASS  $1"; }
fail() { FAILED=$((FAILED + 1)); say "FAIL  $1"; [ -z "${2:-}" ] || say "      $2"; }
skip() { SKIPPED=$((SKIPPED + 1)); say "SKIP  $1"; [ -z "${2:-}" ] || say "      $2"; }

cleanup() {
  if [ -d "$WORK" ]; then
    (cd "$WORK" && COMPOSE_PROJECT_NAME=$TEST_PROJECT \
      docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  fi
  rm -rf "$T"
}
trap cleanup EXIT

# compose ARGS...: docker compose in the copy, under the test project name.
compose() { (cd "$WORK" && COMPOSE_PROJECT_NAME=$TEST_PROJECT docker compose --env-file "$SETTINGS/.env" "$@"); }

# The resolved configuration, for checks that read single keys. Never printed.
# There is no password in it any more; the checks below prove that.
resolved() { (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" config 2>/dev/null); }

real_containers() {
  docker ps -a -q --filter "label=com.docker.compose.project=$REAL_PROJECT" 2>/dev/null | sort | tr '\n' ' '
}

say "Compose runtime checks, $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Commit: $(git -C "$ROOT" rev-parse --short HEAD) on $(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
say "Working tree changes included: $(git -C "$ROOT" status --porcelain -- compose.yaml compose.minecraft.yaml .env.example | wc -l | tr -d ' ') file(s)"
say ""

mkdir -p "$WORK/config" "$WORK/scripts/lib"
cp "$ROOT/compose.yaml" "$ROOT/compose.minecraft.yaml" "$ROOT/Makefile" \
  "$ROOT/.env.example" "$ROOT/.gitignore" "$WORK/" || exit 1
cp "$ROOT/config/versions.env" "$WORK/config/" || exit 1
cp "$ROOT/scripts/server.sh" "$WORK/scripts/" || exit 1
cp "$ROOT/scripts/lib/settings.sh" "$WORK/scripts/lib/" || exit 1
# A throwaway .env from the example, with a test data folder.
sed "s|^MC_DATA_DIR=.*|MC_DATA_DIR=./data|" "$ROOT/.env.example" >"$SETTINGS/.env"
chmod 600 "$SETTINGS/.env"

# 1. .env.example no longer has an RCON password setting.
if grep -Eq '^[[:space:]]*RCON_PASSWORD[[:space:]]*=' "$ROOT/.env.example"; then
  fail ".env.example has no RCON_PASSWORD setting" "An RCON_PASSWORD= line is still there."
else
  pass ".env.example has no RCON_PASSWORD setting"
fi

# 2. AT-01: make config passes with the example values and no password.
out=$(cd "$WORK" && make config 2>&1)
if [ $? -eq 0 ]; then
  pass "make config passes with no RCON_PASSWORD in .env (AT-01)"
else
  fail "make config passes with no RCON_PASSWORD in .env (AT-01)" "$(printf '%s' "$out" | head -3)"
fi

CONFIG=$(resolved)
if [ -z "$CONFIG" ]; then
  fail "Read the resolved configuration" "docker compose config returned nothing."
fi

# 3. Fixed project name, whatever the folder is called.
name=$(printf '%s\n' "$CONFIG" | sed -n 's/^name: //p')
if [ "$name" = "$REAL_PROJECT" ]; then
  pass "Project name is $REAL_PROJECT (folder is $(basename "$WORK"))"
else
  fail "Project name is $REAL_PROJECT" "Resolved name: '${name}'."
fi

# 4. No RCON_PASSWORD reaches the container; RCON itself stays on.
if printf '%s\n' "$CONFIG" | grep -q 'RCON_PASSWORD'; then
  fail "Resolved configuration has no RCON_PASSWORD"
else
  pass "Resolved configuration has no RCON_PASSWORD"
fi
if printf '%s\n' "$CONFIG" | grep -Eq '^[[:space:]]+ENABLE_RCON: "?TRUE"?$'; then
  pass "ENABLE_RCON is TRUE"
else
  fail "ENABLE_RCON is TRUE"
fi

# 5. Fixed world name.
if printf '%s\n' "$CONFIG" | grep -Eq '^[[:space:]]+LEVEL: "?world"?$'; then
  pass "LEVEL is world"
else
  fail "LEVEL is world"
fi

# 6. A shell LEVEL does not change the world name (it is not interpolated).
lvl=$(cd "$WORK" && LEVEL=other docker compose --env-file "$SETTINGS/.env" config 2>/dev/null | sed -n 's/^[[:space:]]*LEVEL: //p')
if [ "$lvl" = "world" ]; then
  pass "LEVEL exported in the shell does not change the world name"
else
  fail "LEVEL exported in the shell does not change the world name" "Resolved LEVEL: '${lvl}'."
fi

# 7. The data folder is never created.
if printf '%s\n' "$CONFIG" | grep -Eq '^[[:space:]]+create_host_path: false$'; then
  pass "Bind mount has create_host_path: false"
else
  fail "Bind mount has create_host_path: false"
fi

# 12. Log rotation in the configuration.
if printf '%s\n' "$CONFIG" | grep -Eq '^[[:space:]]+driver: json-file$' &&
  printf '%s\n' "$CONFIG" | grep -Eq '^[[:space:]]+max-size: "?10m"?$' &&
  printf '%s\n' "$CONFIG" | grep -Eq '^[[:space:]]+max-file: "5"$'; then
  pass "Log rotation is set: json-file, 5 files of 10 MB"
else
  fail "Log rotation is set: json-file, 5 files of 10 MB"
fi

# Docker checks: create only, under the test project name.
if ! docker info >/dev/null 2>&1; then
  skip "Docker checks (8 to 11, 13, 14)" "Docker is not running. Start Docker Desktop and run again."
else
  IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$WORK/config/versions.env")
  REAL_BEFORE=$(real_containers)

  if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    skip "Docker checks (8 to 10, 13, 14)" "The pinned image is not present. This script does not pull it."
  else
    # 8. A missing data folder stops the create and is not created.
    rm -rf "$WORK/data"
    out=$(compose create --pull never 2>&1)
    rc=$?
    if [ "$rc" -ne 0 ] && [ ! -e "$WORK/data" ]; then
      pass "Missing data folder: create refused, folder not created"
      say "      Docker said: $(printf '%s' "$out" | grep -i 'not exist\|no such' | head -1)"
    elif [ -e "$WORK/data" ]; then
      fail "Missing data folder: create refused, folder not created" "The folder was created."
    else
      fail "Missing data folder: create refused, folder not created" "docker compose create succeeded."
    fi
    compose down --remove-orphans >/dev/null 2>&1

    # 9. With the folder present, the created container has no RCON_PASSWORD
    #    (names only are read, never values) and LEVEL=world.
    mkdir -p "$WORK/data"
    if out=$(compose create --pull never 2>&1); then
      cid=$(compose ps -a -q minecraft 2>/dev/null | head -1)
      names=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null |
        sed 's/=.*//' | sort)
      level=$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$cid" 2>/dev/null |
        sed -n 's/^LEVEL=//p')
      if [ -z "$cid" ]; then
        fail "Created container has no RCON_PASSWORD" "No container found after create."
      elif printf '%s\n' "$names" | grep -qx 'RCON_PASSWORD\(_FILE\)\{0,1\}'; then
        fail "Created container has no RCON_PASSWORD" "docker inspect lists an RCON_PASSWORD variable."
      else
        pass "Created container has no RCON_PASSWORD in docker inspect"
      fi
      if [ "$level" = "world" ]; then
        pass "Created container has LEVEL=world"
      else
        fail "Created container has LEVEL=world" "LEVEL is '${level}'."
      fi
      # 13. The created container really has the log limits.
      logconf=$(docker inspect --format '{{.HostConfig.LogConfig.Type}} {{index .HostConfig.LogConfig.Config "max-size"}} {{index .HostConfig.LogConfig.Config "max-file"}}' "$cid" 2>/dev/null)
      if [ "$logconf" = "json-file 10m 5" ]; then
        pass "Created container has the log limits"
      else
        fail "Created container has the log limits" "Log settings: '${logconf}'."
      fi
      # 14. The start gate's own checks accept this container.
      gate=$(cd "$WORK" && COMPOSE_PROJECT_NAME=$TEST_PROJECT /bin/bash -c '
        . scripts/server.sh
        resolve_config && container_checks "$1"' gate "$cid" 2>&1)
      if [ $? -eq 0 ]; then
        pass "The start gate accepts the container"
      else
        fail "The start gate accepts the container" "$(printf '%s\n' "$gate" | grep -A1 FAIL | head -4)"
      fi
      # 10. Only TCP 25565 on 127.0.0.1 is published.
      ports=$(docker inspect --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{$p}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' "$cid" 2>/dev/null | sed '/^$/d')
      if [ "$ports" = "25565/tcp 127.0.0.1:25565" ]; then
        pass "Only 25565/tcp is published, on 127.0.0.1"
      else
        fail "Only 25565/tcp is published, on 127.0.0.1" "Bindings: $(printf '%s' "$ports" | tr '\n' ';')"
      fi
    else
      fail "Create with the data folder present" "$(printf '%s' "$out" | tail -2)"
    fi
    compose down --remove-orphans >/dev/null 2>&1
  fi

  # 11. The real server's containers were not touched.
  REAL_AFTER=$(real_containers)
  if [ "$REAL_BEFORE" = "$REAL_AFTER" ]; then
    pass "Real project ($REAL_PROJECT) containers unchanged (${REAL_AFTER:-none})"
  else
    fail "Real project ($REAL_PROJECT) containers unchanged" "Before: '${REAL_BEFORE}', after: '${REAL_AFTER}'."
  fi
  left=$(docker ps -a -q --filter "label=com.docker.compose.project=$TEST_PROJECT" | wc -l | tr -d ' ')
  if [ "$left" -eq 0 ]; then
    pass "No test container left behind"
  else
    fail "No test container left behind" "$left container(s) remain for $TEST_PROJECT."
  fi
fi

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
