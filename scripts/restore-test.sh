#!/bin/bash
# Proves that a backup can be restored: loads it in a separate, private server
# and compares that server with the backup's manifest (AT-11).
#
# Usage (through make):
#   make restore-test                        the newest backup in MC_BACKUP_DIR
#   make restore-test BACKUP=<file>          a path, or a file name in MC_BACKUP_DIR
#   make restore-test SIGN="X Y Z"           also read the sign at that position
#   make restore-test SIGN="X Y Z" SIGN_TEXT="words"   ... and expect those words
# SIGN takes an optional dimension: SIGN="10 64 -3 the_nether".
# ALLOW_VERSION_CHANGE=1 opens a backup made with older versions (to rehearse an
# upgrade). UP_TIMEOUT=<seconds> changes how long to wait (default 600).
#
# What keeps your real server safe:
#   - The backup is unpacked into a new folder under tmp/, which is the only
#     folder the test server can see. MC_DATA_DIR is never read or mounted.
#   - The test server has its own project name and publishes no port at all. Both
#     are checked on the created container before it starts.
#   - It may use at most 2 GB of memory, and the test is refused when Docker has
#     no room for that next to your running server.
#   - The test server and its folder are removed at the end, also after a failure
#     or Control-C.
#
# The server needs the Minecraft EULA: MINECRAFT_EULA=TRUE in .env, set by you.
# It downloads the pinned Paper again, because backups leave it out.
#
# Exit code: 0 the backup restores, 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

RT_SCRIPTS=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P) || exit 1
# shellcheck source=scripts/server.sh
. "$RT_SCRIPTS/server.sh" || exit 1
# shellcheck source=scripts/lib/restore-common.sh
. "$RT_SCRIPTS/lib/restore-common.sh" || exit 1

RT_PROJECT="mcms-restore-$$"
RT_HEAP=1G
RT_LIMIT_MB=2048
RT_DIR=""
RT_LIVE_PROJECT=""

rt_compose() {
  docker compose -p "$RT_PROJECT" --project-directory "$RT_DIR" \
    --env-file "$RT_DIR/versions.env" --env-file "$RT_DIR/test.env" \
    -f "$RT_DIR/compose.minecraft.yaml" -f "$RT_DIR/private.yaml" "$@"
}

# Removes this run's container, network, and folder. Nothing else.
rt_cleanup() {
  local id
  trap '' INT TERM
  if [ -n "$RT_DIR" ]; then
    for id in $(docker ps -a -q --filter "label=com.docker.compose.project=$RT_PROJECT" 2>/dev/null); do
      docker rm -f "$id" >/dev/null 2>&1
    done
    docker network rm "${RT_PROJECT}_default" >/dev/null 2>&1
    case "$RT_DIR" in "$SRV_ROOT"/tmp/restore-test.??????) rm -rf "$RT_DIR" ;; esac
    RT_DIR=""
  fi
}

# Test servers of this checkout whose run was killed, so that it could not clean
# up: they would hold the memory this run needs. Only a container that this script
# made, that sees only a folder of this checkout's tmp/, and whose run has ended.
rt_remove_stale() {
  local id project src
  for id in $(docker ps -a -q --filter "label=com.docker.compose.project" --filter "name=^mcms-restore-[0-9]+-" 2>/dev/null); do
    project=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$id" 2>/dev/null)
    [[ "$project" =~ ^mcms-restore-[0-9]+$ ]] && ! kill -0 "${project##*-}" 2>/dev/null || continue
    src=$(docker inspect --format '{{range .Mounts}}{{.Source}}{{println}}{{end}}' "$id" 2>/dev/null | sed '/^$/d')
    case "$src" in *$'\n'*) continue ;; "$SRV_ROOT"/tmp/restore-test.??????/data) ;; *) continue ;; esac
    docker rm -f "$id" >/dev/null 2>&1 || continue
    docker network rm "${project}_default" >/dev/null 2>&1
    rm -rf "${src%/data}"
    info "Removed a test server that an interrupted run left behind"
  done
}

# Every container of the real project, with its state and start time.
live_state() {
  local id
  for id in $(docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$RT_LIVE_PROJECT" 2>/dev/null | sort); do
    docker inspect --format '{{.Id}} {{.State.Status}} {{.State.StartedAt}}' "$id" 2>/dev/null
  done
}

size_mb() { # size_mb 4G
  case "$1" in
    *[!0-9GM]* | '' | [GM]*) return 1 ;;
    *G) printf '%s' $((${1%G} * 1024)) ;;
    *M) printf '%s' "${1%M}" ;;
    *) return 1 ;;
  esac
}

# Room in Docker for the test server next to a running real one.
rt_check_memory() {
  local total live heap=0 over
  total=$(docker info --format '{{.MemTotal}}' 2>/dev/null)
  case "$total" in
    '' | *[!0-9]*)
      refuse "Docker's memory could not be read"
      return 1
      ;;
  esac
  total=$((total / 1048576))
  live=$(docker ps -q --filter "label=com.docker.compose.project=$RT_LIVE_PROJECT" 2>/dev/null)
  if [ -n "$live" ]; then
    heap=$(size_mb "$(setting MC_HEAP_SIZE)") || heap=4096
    over=$((heap / 4))
    [ "$over" -ge 1024 ] || over=1024
    heap=$((heap + over))
  fi
  if [ "$total" -lt $((heap + RT_LIMIT_MB)) ]; then
    refuse "Docker has $total MB, too little for the test server (${RT_LIMIT_MB} MB)${live:+ next to your running server ($heap MB)}" \
      "${live:+Run 'make stop' first, or }give Docker Desktop more memory in Settings, Resources."
    return 1
  fi
  pass "Enough Docker memory for the test server${live:+ next to your running server}"
}

# The created container: private, and able to see only the unpacked backup.
rt_container_checks() {
  local cid=$1 bad=0 out image network publish_all privileged ports mounts names
  out=$(docker inspect --format '{{.Config.Image}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.PublishAllPorts}}|{{.HostConfig.Privileged}}' "$cid" 2>/dev/null)
  [ -n "$out" ] || refuse "The container could not be inspected" || return 1
  IFS='|' read -r image network publish_all privileged <<EOT
$out
EOT
  if [ "$image" = "$PIN_IMAGE" ]; then
    pass "Uses the pinned image (${PIN_IMAGE%%@*}, by digest)"
  else
    fail "Uses the pinned image (found '${image%%@*}')"
    bad=1
  fi
  ports=$(docker inspect --format '{{range $p, $b := .HostConfig.PortBindings}}{{$p}} {{end}}' "$cid" 2>/dev/null)
  if [ -z "${ports// /}" ] && [ "$publish_all" = false ] && [ "$privileged" = false ] &&
    [ "$network" = "${RT_PROJECT}_default" ]; then
    pass "Publishes no port, on its own private network"
  else
    fail "Publishes no port, on its own private network (ports '${ports% }', publish all $publish_all, privileged $privileged, network '$network')"
    bad=1
  fi
  mounts=$(docker inspect --format '{{range .Mounts}}{{.Type}}|{{.Destination}}|{{.Source}}{{println}}{{end}}' "$cid" 2>/dev/null | sed '/^$/d')
  if [ "$mounts" = "bind|/data|$RT_DIR/data" ]; then
    pass "Sees only the unpacked backup: $(show_path "$RT_DIR")/data"
  else
    fail "Sees only the unpacked backup: $(show_path "$RT_DIR")/data"
    note "$(printf '%s\n' "$mounts" | wc -l | tr -d ' ') mount(s), not the one expected."
    bad=1
  fi
  names=$(docker inspect --format '{{range .Config.Env}}{{index (split . "=") 0}}{{println}}{{end}}' "$cid" 2>/dev/null)
  if [ -z "$names" ] || printf '%s\n' "$names" | grep -Eq '^RCON_PASSWORD(_FILE)?$'; then
    fail "No RCON password in the container settings"
    bad=1
  fi
  [ "$bad" -eq 0 ]
}

rcon() {
  docker exec "$SRV_CID" rcon-cli "$@" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | tr -d '\r'
}

# Reads the sign at SIGN in the running test server.
rt_check_sign() {
  local x y z dim extra out="" tries=0 text
  read -r x y z dim extra <<EOT
$SIGN
EOT
  dim=${dim:-overworld}
  dim=${dim#minecraft:}
  # Loads the chunk; nothing is loaded while no player is online.
  rcon "execute in minecraft:$dim run forceload add $x $z" >/dev/null
  while [ "$tries" -lt 15 ]; do
    out=$(rcon "execute in minecraft:$dim run data get block $x $y $z front_text.messages")
    case "$out" in
      *"not loaded"* | '') ;;
      *) break ;;
    esac
    tries=$((tries + 1))
    sleep 2
  done
  case "$out" in
    *"has the following block data: "*) ;;
    *)
      refuse "Sign at $x $y $z ($dim): no sign found" "The server answered: ${out:-nothing}"
      return 1
      ;;
  esac
  text=${out#*has the following block data: }
  if ! printf '%s' "$text" | grep -q '[A-Za-z0-9]'; then
    refuse "Sign at $x $y $z ($dim): the sign is blank"
    return 1
  fi
  if [ -n "${SIGN_TEXT:-}" ] && ! printf '%s' "$text" | grep -qF -- "$SIGN_TEXT"; then
    refuse "Sign at $x $y $z ($dim): the text is not '$SIGN_TEXT'" "It reads: $text"
    return 1
  fi
  pass "Sign at $x $y $z ($dim): $text"
}

valid_sign() {
  [[ "$1" =~ ^-?[0-9]+\ -?[0-9]+\ -?[0-9]+(\ (minecraft:)?[a-z0-9_]+)?$ ]]
}

rt_run() {
  local live_before live_after left rc bad=0
  printf 'Restore test (make restore-test): your real server and data folder are not used\n'

  section "Backup"
  find_backup "${BACKUP:-}" || return 1
  check_archive || return 1

  section "This Mac"
  command -v docker >/dev/null 2>&1 || refuse "The docker command was not found" || return 1
  docker_running || refuse "Docker is not running" "Start Docker Desktop, then try again." || return 1
  case "$(setting MINECRAFT_EULA)" in
    [Tt][Rr][Uu][Ee]) pass "You accepted the Minecraft EULA (MINECRAFT_EULA in .env)" ;;
    *)
      refuse "The Minecraft EULA is not accepted" \
        "The test server needs it. Read it, then set MINECRAFT_EULA=TRUE in .env yourself."
      return 1
      ;;
  esac
  project_name_only || return 1
  RT_LIVE_PROJECT=$SRV_PROJECT
  rt_remove_stale
  rt_check_memory || return 1
  load_pins || return 1
  mkdir -p "$SRV_ROOT/tmp" || return 1
  # The unpacked backup, plus the Paper files the image downloads again.
  check_space "$SRV_ROOT/tmp" 1024 || return 1
  live_before=$(live_state)

  section "Unpack into a temporary folder"
  RT_DIR=$(mktemp -d "$SRV_ROOT/tmp/restore-test.XXXXXX") || return 1
  unpack_backup "$RT_DIR" || return 1
  left=$(left_in_files "$RT_DIR")
  if [ -n "$left" ]; then
    fail "The backup leaves out passwords, keys, and the EULA"
    note "It holds: $(printf '%s' "$left" | tr '\n' ',')"
    bad=1
  else
    pass "The backup holds no password, key, or EULA file"
  fi
  check_pins_match || return 1

  section "Test server (created, checked, then started)"
  cp "$SRV_ROOT/compose.minecraft.yaml" "$RT_DIR/compose.minecraft.yaml" &&
    cp "$SRV_ROOT/$SRV_VERSIONS_REL" "$RT_DIR/versions.env" || return 1
  printf 'MC_DATA_DIR=./data\nMC_HEAP_SIZE=%s\nMINECRAFT_EULA=TRUE\n' "$RT_HEAP" >"$RT_DIR/test.env"
  printf 'services:\n  %s:\n    restart: "no"\n    ports: !reset []\n    mem_limit: %sm\n' \
    "$SRV_SERVICE" "$RT_LIMIT_MB" >"$RT_DIR/private.yaml"
  # A variable from the shell would win over these files.
  unset MC_DATA_DIR MC_BIND_ADDRESS MC_HEAP_SIZE MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
    PAPER_BUILD JAVA_MAJOR COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES
  SRV_PROJECT=$RT_PROJECT
  if ! left=$(rt_compose create --quiet-pull "$SRV_SERVICE" 2>&1); then
    fail "Create the test server"
    printf '%s\n' "$left" | tail -3 | sed 's/^/        /'
    return 1
  fi
  find_container || return 1
  [ -n "$SRV_CID" ] || refuse "Create the test server" || return 1
  rt_container_checks "$SRV_CID" || { note "It was not started."; return 1; }
  docker start "$SRV_CID" >/dev/null 2>&1 || refuse "Start the test server" || return 1
  info "Waiting until the world is loaded (up to ${SRV_TIMEOUT}s; Paper is downloaded first)"
  wait_healthy "$SRV_CID" "$SRV_TIMEOUT"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 3 ]; then
      fail "The test server was not ready after ${SRV_TIMEOUT}s"
    else
      fail "The test server stopped during startup (exit code $ST_EXIT, out of memory: $ST_OOM)"
    fi
    note "Its last log lines:"
    docker logs --tail 15 "$SRV_CID" 2>&1 | sed 's/^/          /'
    return 1
  fi
  pass "The world loaded and the server is healthy"

  section "Compare with the backup"
  if [ -z "$(docker port "$SRV_CID" 2>/dev/null)" ]; then
    pass "No port is open on this Mac for the running test server"
  else
    fail "No port is open on this Mac for the running test server"
    bad=1
  fi
  read_running_versions "$SRV_CID" "$ST_STARTED"
  rt_compare_versions || bad=1
  if [ -n "${SIGN:-}" ]; then
    rt_check_sign || bad=1
  else
    info "No sign checked. Add SIGN=\"X Y Z\" to read a sign you placed in the world"
  fi

  section "Stop and remove the test server"
  clean_stop "$SRV_CID" || bad=1
  rt_cleanup
  if [ -z "$(docker ps -a -q --filter "label=com.docker.compose.project=$RT_PROJECT" 2>/dev/null)" ]; then
    pass "The test server and its folder are removed"
  else
    fail "The test server and its folder are removed"
    bad=1
  fi
  live_after=$(live_state)
  if [ "$live_before" = "$live_after" ]; then
    pass "Your real server was not touched"
  else
    warn "Your real server changed state during the test (started or stopped by something else)"
  fi
  if [ "$bad" -ne 0 ]; then
    printf '\nrestore-test: FAILED for %s\n' "${RST_ARCHIVE##*/}"
    return 1
  fi
  printf '\nrestore-test: passed. %s can be restored.\n' "${RST_ARCHIVE##*/}"
}

# The running versions against the manifest; against the pins when the operator
# allowed a version change, because the pinned versions are what runs.
rt_compare_versions() {
  local bad=0 java=${RUN_JAVA%%.*} minecraft=$MF_MINECRAFT paper=$MF_PAPER want_java=$MF_JAVA source=manifest
  java=${java%%+*}
  if [ "${ALLOW_VERSION_CHANGE:-}" = 1 ]; then
    minecraft=$PIN_MINECRAFT
    paper=$PIN_PAPER
    want_java=$PIN_JAVA
    source=$SRV_VERSIONS_REL
  fi
  [ "$RUN_MINECRAFT" = "$minecraft" ] || bad=1
  [ "$RUN_PAPER" = "$paper" ] || bad=1
  [ "$java" = "$want_java" ] || bad=1
  if [ "$bad" -eq 0 ]; then
    pass "Running versions match the $source: Minecraft $RUN_MINECRAFT, Paper build $RUN_PAPER, Java $RUN_JAVA"
  else
    fail "Running versions match the $source"
    note "Running: Minecraft $RUN_MINECRAFT, Paper build $RUN_PAPER, Java $RUN_JAVA."
    note "Expected: Minecraft $minecraft, Paper build $paper, Java $want_java."
  fi
  return "$bad"
}

rt_main() {
  cd "$SRV_ROOT" || return 1
  if [ $# -ne 0 ]; then
    printf 'Usage: make restore-test [BACKUP=<file>] [SIGN="X Y Z"] [SIGN_TEXT="words"]\n' >&2
    return 2
  fi
  timeout_setting || return 2
  if [ -n "${SIGN:-}" ] && ! valid_sign "$SIGN"; then
    printf 'SIGN must be three whole numbers and an optional dimension, for example SIGN="10 64 -3".\n' >&2
    return 2
  fi
  trap rt_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  rt_run
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  rt_main "$@"
  exit $?
fi
