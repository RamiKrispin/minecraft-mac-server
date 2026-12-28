#!/bin/bash
# Server lifecycle: start through the start gate, first-run world, clean stop,
# logs, and a read-only report.
#
# Usage:
#   scripts/server.sh up          start the server (needs the saved world)
#   scripts/server.sh data-init   first run only: create the data folder and a
#                                 new world, then stop
#   scripts/server.sh stop        stop cleanly and confirm the world save
#   scripts/server.sh logs        follow the server log
#   scripts/server.sh inspect     read-only report; changes nothing
# Through make:  make up | make data-init | make stop | make logs | make inspect
#
# Safety rules this script keeps (decision 2, v0.0.1 review F5 and F6):
#   - Play needs this Mac's record (scripts/lib/world-state.sh, ADR-014). "up"
#     starts only when it says "active", "data-init" only for a first world. It is
#     read first, and again just before the container starts. A missing or
#     damaged record refuses.
#   - "up" starts only when <data folder>/world/level.dat is present. A missing,
#     unreadable, or empty folder is refused, never turned into a new world.
#   - "data-init" is the only command that creates the data folder, and only a
#     missing or empty one. It never writes into a folder that holds other
#     files, because the image changes the owner of every file in /data.
#     Outside the repository it creates only the last folder of the path, and
#     never one under an external drive that is not mounted.
#   - Nothing starts on trust. The gate refuses any Compose override, runs
#     preflight, creates the container without starting it, and inspects the
#     real container: only TCP 25565 on the bind address, the pinned image and
#     versions, the bridge network, exactly the configured data folder on /data,
#     and online mode and the allowlist on. Any failure removes the container
#     before it ever runs.
#   - Once the server is up, its own server.properties must say that online
#     mode, the allowlist, and its enforcement are on. If not, it is stopped.
#   - Never more than one running container on a data folder.
#
# Secrets: the resolved configuration is read into a variable and never
# printed. Container variables are read with a template that returns the values
# of known version settings only, and names alone for everything else. Paths
# are shown relative to the repository or to "~".
#
# Settings: UP_TIMEOUT (seconds, default 600) is how long "up" and "data-init"
# wait for the server to become healthy.
#
# Exit code: 0 done (or nothing to do), 1 refused or failed, 2 usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

SRV_ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 1

# Where this Mac's settings are (SETTINGS_ENV), outside the repository.
# shellcheck source=lib/settings.sh
. "$SRV_ROOT/scripts/lib/settings.sh" || exit 1
# The identifier of this Mac, and whether it may run its world.
# shellcheck source=lib/archive.sh
. "$SRV_ROOT/scripts/lib/archive.sh" || exit 1
# shellcheck source=lib/world-state.sh
. "$SRV_ROOT/scripts/lib/world-state.sh" || exit 1

SRV_SERVICE=minecraft
SRV_WORLD=world               # must match LEVEL in compose.minecraft.yaml (checked on the container)
SRV_PORT=25565
SRV_VERSIONS_REL=config/versions.env
SRV_DEFAULT_TIMEOUT=600
SRV_VOLUMES_ROOT=/Volumes     # external drives mount here (tests replace it)
SRV_POLL=5                    # seconds between health checks
# Lines Paper writes when it saves the world on stop. Checked on Paper 26.3
# build 273 (2026-12-06): after "Saving worlds" it saves each dimension and ends
# with "All RegionFile I/O tasks to complete". Older Minecraft versions end with
# "All dimensions are saved" instead, so either counts as the end of the save.
SRV_SAVE_START='Saving worlds'
SRV_SAVE_DONE='All RegionFile I/O tasks to complete|All dimensions are saved'
# Files Compose would load on top of compose.yaml, or instead of it.
SRV_OVERRIDE_FILES="compose.override.yaml compose.override.yml docker-compose.yaml docker-compose.yml docker-compose.override.yaml docker-compose.override.yml"
# Variables that change which files, project, or settings Compose uses.
SRV_OVERRIDE_VARS="COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES"

# Set by resolve_config and load_pins.
SRV_CONFIG=""
SRV_PROJECT=""
SRV_DATA=""
SRV_BIND=""
PIN_IMAGE=""
PIN_MINECRAFT=""
PIN_PAPER=""
PIN_JAVA=""
# A container this run created and has not started yet (removed on Control-C).
SRV_PENDING_CID=""
# The ID of the world this run may start, from the record.
SRV_WORLD_ID=""

# --- Output -----------------------------------------------------------------

pass() { printf '  PASS  %s\n' "$1"; }
fail() { printf '  FAIL  %s\n' "$1"; }
warn() { printf '  WARN  %s\n' "$1"; }
info() { printf '  ....  %s\n' "$1"; }
note() { printf '        %s\n' "$1"; }
section() { printf '\n%s\n' "$1"; }

# refuse MESSAGE [NOTE...]: prints a FAIL line and its notes, returns 1.
refuse() {
  fail "$1"
  shift
  while [ $# -gt 0 ]; do
    note "$1"
    shift
  done
  return 1
}

# A path for the screen: relative to the repository, or to the home folder.
show_path() {
  case "$1" in
    "$SRV_ROOT") printf '.' ;;
    "$SRV_ROOT"/*) printf './%s' "${1#"$SRV_ROOT"/}" ;;
    "${HOME:-/nonexistent}"/*) printf '~/%s' "${1#"$HOME"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# --- Configuration ----------------------------------------------------------

# Refuses any way to make Compose read other files, another project, or other
# settings than compose.yaml, .env, and config/versions.env.
check_overrides() {
  local bad=0 v f names
  for v in $SRV_OVERRIDE_VARS; do
    if printenv "$v" >/dev/null 2>&1; then
      fail "$v is set in your shell"
      note "Run 'unset $v', then try again. The real server uses only compose.yaml and its fixed project name."
      bad=1
    fi
  done
  # Compose also reads COMPOSE_* settings from .env.
  if [ -f "$SETTINGS_ENV" ]; then
    names=$(sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\(COMPOSE_[A-Za-z0-9_]*\)[[:space:]]*[=:].*/\2/p' "$SETTINGS_ENV" | sort -u | tr '\n' ' ')
    if [ -n "$names" ]; then
      fail "Compose settings in .env: ${names% }"
      note "Remove them from .env. They would change which files or project Compose uses."
      bad=1
    fi
  fi
  for f in $SRV_OVERRIDE_FILES; do
    if [ -e "$f" ] || [ -L "$f" ]; then
      fail "$f is present next to compose.yaml"
      note "Compose would load it and could publish other ports or change the server. Move it out of the repository folder."
      bad=1
    fi
  done
  [ "$bad" -eq 0 ] || return 1
  pass "No Compose override (no override file, COMPOSE_FILE, COMPOSE_PROJECT_NAME, or COMPOSE_ENV_FILES)"
}

# Reads the four pins from config/versions.env.
load_pins() {
  local f="$SRV_VERSIONS_REL"
  [ -r "$f" ] || refuse "$f is missing or unreadable" "Restore it from Git." || return 1
  PIN_IMAGE=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$f" | tail -1)
  PIN_MINECRAFT=$(sed -n 's/^MINECRAFT_VERSION=//p' "$f" | tail -1)
  PIN_PAPER=$(sed -n 's/^PAPER_BUILD=//p' "$f" | tail -1)
  PIN_JAVA=$(sed -n 's/^JAVA_MAJOR=//p' "$f" | tail -1)
  if [ -z "$PIN_IMAGE" ] || [ -z "$PIN_MINECRAFT" ] || [ -z "$PIN_PAPER" ] || [ -z "$PIN_JAVA" ]; then
    refuse "$f does not set all of MINECRAFT_IMAGE, MINECRAFT_VERSION, PAPER_BUILD, JAVA_MAJOR" "Restore it from Git."
    return 1
  fi
}

# Resolves the configuration the way Compose does (shell, then .env) and reads
# the project name, the data folder, and the bind address from it. The
# configuration itself is never printed.
resolve_config() {
  local err sources hosts services
  if ! command -v docker >/dev/null 2>&1; then
    refuse "The docker command was not found" "Install Docker Desktop and run 'make preflight'."
    return 1
  fi
  [ -f compose.yaml ] || refuse "compose.yaml not found in the repository root" || return 1
  settings_ready "$SRV_ROOT" || refuse "$SETTINGS_WHY" "$SETTINGS_FIX" || return 1
  if ! SRV_CONFIG=$(settings_compose config 2>/dev/null) || [ -z "$SRV_CONFIG" ]; then
    # --quiet prints only the error, which names a setting, never its value.
    err=$(settings_compose config --quiet 2>&1 | head -3)
    refuse "The Compose configuration is not valid" "$err" "Run 'make config' and 'make preflight'."
    return 1
  fi
  services=$(settings_compose config --services 2>/dev/null | tr '\n' ' ')
  if [ "$services" != "$SRV_SERVICE " ]; then
    refuse "Compose defines services other than '$SRV_SERVICE': ${services% }" "Only the Minecraft server belongs in this project."
    return 1
  fi
  SRV_PROJECT=$(printf '%s\n' "$SRV_CONFIG" | sed -n 's/^name: //p')
  sources=$(printf '%s\n' "$SRV_CONFIG" | sed -n 's/^[[:space:]]*source: //p')
  hosts=$(printf '%s\n' "$SRV_CONFIG" | sed -n 's/^[[:space:]]*host_ip: //p')
  if [ -z "$SRV_PROJECT" ]; then
    refuse "The Compose project name could not be read" "compose.yaml should start with 'name: minecraft-mac-server'."
    return 1
  fi
  if [ "$(printf '%s\n' "$sources" | sed '/^$/d' | wc -l | tr -d ' ')" != 1 ]; then
    refuse "Compose must mount exactly one folder (the data folder)" "Check compose.minecraft.yaml."
    return 1
  fi
  case "$sources" in
    /*) SRV_DATA=$sources ;;
    *)
      refuse "The data folder path could not be read as a plain absolute path" "Use a path without quotes, '#', or other special characters in MC_DATA_DIR."
      return 1
      ;;
  esac
  if [ "$(printf '%s\n' "$hosts" | sed '/^$/d' | wc -l | tr -d ' ')" != 1 ]; then
    refuse "Compose must publish exactly one port (the game port)" "Check compose.minecraft.yaml."
    return 1
  fi
  SRV_BIND=$hosts
  case "$SRV_BIND" in
    '' | 0.0.0.0 | :: | '"::"' | '[::]' | '*')
      refuse "The bind address is empty or a wildcard, which would listen on every interface" "Set MC_BIND_ADDRESS=127.0.0.1 in .env."
      return 1
      ;;
  esac
  load_pins
}

# --- Data folder ------------------------------------------------------------

# Succeeds when DIR holds nothing but an optional .DS_Store.
folder_is_empty() {
  local e
  for e in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    [ "${e##*/}" = .DS_Store ] && continue
    return 1
  done
  return 0
}

# Sets SRV_STATE for DIR. Reads only; changes nothing.
#   world         <dir>/world/level.dat is a readable, non-empty file
#   missing       nothing at the path
#   moved         the marker of a move: the world that was here is on another Mac
#   broken-link   a symbolic link to nothing
#   not-folder    a file is in the way
#   unreadable    the folder, or level.dat, cannot be read
#   empty-level   level.dat is empty: the world may be damaged
#   empty         an empty folder (a .DS_Store is ignored)
#   no-world      a folder with other files and no saved world
world_state() {
  local d=$1 level="$1/$SRV_WORLD/level.dat"
  if [ -L "$d" ] && [ ! -e "$d" ]; then
    SRV_STATE=broken-link
  elif [ ! -e "$d" ]; then
    SRV_STATE=missing
  elif [ ! -d "$d" ]; then
    SRV_STATE=not-folder
    ! ws_is_marker "$d" || SRV_STATE=moved
  elif [ ! -r "$d" ] || [ ! -x "$d" ]; then
    SRV_STATE=unreadable
  elif [ -f "$level" ]; then
    if [ ! -r "$level" ]; then
      SRV_STATE=unreadable
    elif [ ! -s "$level" ]; then
      SRV_STATE=empty-level
    else
      SRV_STATE=world
    fi
  elif folder_is_empty "$d"; then
    SRV_STATE=empty
  else
    SRV_STATE=no-world
  fi
}

# The refusal for a state that "up" does not start on.
refuse_state_for_up() {
  local p
  p=$(show_path "$SRV_DATA")
  case "$SRV_STATE" in
    missing)
      refuse "The data folder does not exist: $p" \
        "Check MC_DATA_DIR in .env. If the folder is on an external drive, connect it." \
        "For a first run only, run 'make data-init' to create a new world."
      ;;
    moved)
      refuse "The world that was here moved to another Mac: $p" \
        "The file at that place keeps an old copy from being opened. Do not remove it." \
        "To bring the world back from the other Mac: 'make move-prepare'. Only if that Mac is lost: 'make world-recover BACKUP=<file>'."
      ;;
    broken-link)
      refuse "The data folder is a link to something that does not exist: $p" \
        "Check MC_DATA_DIR in .env, and that the drive the link points to is connected."
      ;;
    not-folder)
      refuse "The data folder path is a file, not a folder: $p" "Check MC_DATA_DIR in .env."
      ;;
    unreadable)
      refuse "The data folder or its saved world cannot be read: $p" \
        "Check the drive and the file permissions. Run 'make inspect' for a report."
      ;;
    empty-level)
      refuse "The saved world is damaged: $p/$SRV_WORLD/level.dat is empty" \
        "Do not start the server on it. Copy the folder aside and restore a backup."
      ;;
    empty | no-world)
      refuse "No saved world in the data folder: $p/$SRV_WORLD/level.dat is missing" \
        "Check that MC_DATA_DIR in .env names the folder that holds your world." \
        "For a first run only, run 'make data-init' to create a new world."
      ;;
    *) refuse "Unknown data folder state: $SRV_STATE" ;;
  esac
}

# Is DIR under an external drive folder that is not a mounted volume? A folder
# made there would land on the startup disk instead of the drive.
on_unmounted_volume() {
  local rest vol
  case "$1" in
    "$SRV_VOLUMES_ROOT"/*/*) ;;
    *) return 1 ;;
  esac
  rest=${1#"$SRV_VOLUMES_ROOT"/}
  vol="$SRV_VOLUMES_ROOT/${rest%%/*}"
  [ -d "$vol" ] || return 0
  [ "$(stat -L -f %d "$vol" 2>/dev/null)" = "$(stat -L -f %d "$SRV_VOLUMES_ROOT" 2>/dev/null)" ]
}

# Creates the missing data folder. Inside the repository (under ./runtime/, as
# preflight requires) parents are created too. Elsewhere only the last folder
# is created, and only when its parent exists and is not an unmounted drive.
create_data_folder() {
  local d=$1 p
  p=$(show_path "$d")
  case "$d" in
    "$SRV_ROOT"/runtime/?*)
      mkdir -p "$d" || refuse "Could not create the data folder: $p" || return 1
      ;;
    *)
      if on_unmounted_volume "$d"; then
        refuse "The drive for the data folder is not connected: $p" "Connect the drive, then run 'make data-init' again."
        return 1
      fi
      if [ ! -d "${d%/*}" ]; then
        refuse "The folder that should contain the data folder does not exist: $(show_path "${d%/*}")" \
          "Check MC_DATA_DIR in .env. If it is right, create that parent folder yourself, then try again."
        return 1
      fi
      mkdir "$d" || refuse "Could not create the data folder: $p" || return 1
      ;;
  esac
  pass "Created the data folder: $p"
}

# --- The world record ---------------------------------------------------------

# Refuses unless the record says that this Mac may run its world. Sets
# SRV_WORLD_ID.
check_may_play() {
  SRV_WORLD_ID=""
  ws_load
  if ! ws_allows_play; then
    ws_refuse
    # Docker may have brought back a container from before the record changed.
    if [ "$WS_STATUS" != missing ] && docker_running && find_container >/dev/null 2>&1 && [ -n "$SRV_CID" ] &&
      container_status "$SRV_CID" && [ "$ST_STATUS" = running ]; then
      note "The server is running all the same. Run 'make stop'."
    fi
    return 1
  fi
  check_not_shut_away || return 1
  SRV_WORLD_ID=$WS_WORLD
  pass "This Mac may run its world (record: active)"
}

# A folder that a move renamed or keeps waiting is never opened for play.
check_not_shut_away() {
  ws_shut_away "$SRV_DATA" || return 0
  refuse "The data folder belongs to a move between Macs: $(show_path "$SRV_DATA")" \
    "A folder named .moved- or .incoming- is a second copy of a world. Set MC_DATA_DIR in .env to the folder of this Mac's own world."
}

# The record once more, just before the container starts: a move, or another
# command, may have changed it since. MODE is up or data-init.
record_still_allows() {
  local want=active
  [ "$1" != data-init ] || want=creating
  ws_load
  if [ "$WS_STATUS" = ok ] && [ "$WS_STATE" = "$want" ] && [ -n "$SRV_WORLD_ID" ] && [ "$WS_WORLD" = "$SRV_WORLD_ID" ]; then
    pass "The record still allows it"
    return 0
  fi
  refuse "The world record changed while the server was being prepared" "It is now: $(ws_describe)" "Run 'make move-status'."
}

# MC_BACKUP_DIR as an absolute path, or "": the shell first, then .env.
backup_dir_path() {
  local d
  d=${MC_BACKUP_DIR:-$(sed -n 's/^MC_BACKUP_DIR=//p' "$SETTINGS_ENV" 2>/dev/null | tail -1 | tr -d '\r')}
  case "$d" in
    '') ;;
    /*) printf '%s' "$d" ;;
    *) printf '%s/%s' "$SRV_ROOT" "${d#./}" ;;
  esac
}

# Without a record, anything left by a move means that the record was lost, not
# that there never was one.
check_no_move_traces() {
  local traces line
  traces=$(ws_move_traces "$SRV_DATA" "$(backup_dir_path)")
  [ -n "$traces" ] || return 0
  refuse "There is no world record, but files of a move between Macs are here"
  while IFS= read -r line; do
    note "$(show_path "$line")"
  done <<EOF
$traces
EOF
  note "The record was probably lost during a move, so this Mac may not be the one that runs the world."
  note "Nothing was changed. See 'make up says this Mac may not run the world' in docs/09-troubleshooting.md."
  return 1
}

# --- Docker -----------------------------------------------------------------

docker_running() { docker info >/dev/null 2>&1; }

# Sets SRV_CID to this project's server container (running or not), or "".
find_container() {
  local ids n
  SRV_CID=""
  ids=$(docker ps -a -q --no-trunc \
    --filter "label=com.docker.compose.project=$SRV_PROJECT" \
    --filter "label=com.docker.compose.service=$SRV_SERVICE" 2>/dev/null) || return 1
  n=$(printf '%s\n' "$ids" | sed '/^$/d' | wc -l | tr -d ' ')
  if [ "$n" -gt 1 ]; then
    refuse "More than one server container exists for project $SRV_PROJECT" "Run 'docker ps -a' and remove the extra ones."
    return 1
  fi
  SRV_CID=$ids
}

# Sets ST_STATUS, ST_HEALTH, ST_EXIT, ST_RESTARTS, ST_STARTED, ST_OOM, ST_NAME.
container_status() {
  local out
  out=$(docker inspect --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.ExitCode}}|{{.RestartCount}}|{{.State.StartedAt}}|{{.State.OOMKilled}}|{{.Name}}' "$1" 2>/dev/null) || return 1
  IFS='|' read -r ST_STATUS ST_HEALTH ST_EXIT ST_RESTARTS ST_STARTED ST_OOM ST_NAME <<EOF
$out
EOF
  ST_NAME=${ST_NAME#/}
}

# Refuses when a running container other than EXCEPT mounts the data folder.
check_no_other_user() {
  local except=$1 ids mounts line name src try
  # Again when a container ended between the two questions. No answer is not "none".
  for try in 1 2 3; do
    mounts=""
    if ids=$(docker ps -q --no-trunc 2>/dev/null); then
      [ -n "$ids" ] || { pass "No other running container uses the data folder"; return 0; }
      # shellcheck disable=SC2086
      mounts=$(docker inspect --format '{{$id := .Id}}{{$n := .Name}}{{range .Mounts}}{{$id}} {{$n}} {{.Source}}{{println}}{{end}}' $ids 2>/dev/null) && break
    fi
    if [ "$try" -eq 3 ]; then
      refuse "Docker does not say which containers are running, so another one may use the data folder" "Restart Docker Desktop, then try again."
      return 1
    fi
    sleep 1
  done
  # One line per mount: id, name, source (last, as it may contain any character).
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in "$except"' '*) continue ;; esac
    name=${line#* }
    src=${name#* }
    name=${name%% *}
    if [ "$src" = "$SRV_DATA" ] || [ "$src" -ef "$SRV_DATA" ]; then
      refuse "Another running container uses this data folder: ${name#/}" \
        "Only one server may run on a world. Stop that container first."
      return 1
    fi
  done <<EOF
$mounts
EOF
  pass "No other running container uses the data folder"
}

# Checks the real container against the pins and the configuration. Prints a
# PASS or FAIL line per check; returns 1 if any failed. Reads only the labels,
# image, network, ports, mounts, and the names of the variables, with the
# values of known version settings only.
container_checks() {
  local cid=$1 bad=0 out project service image image_id network publish_all privileged
  local want_id arch keys bindings mounts env names mtype mdest mrw msrc

  out=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}|{{.Config.Image}}|{{.Image}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.PublishAllPorts}}|{{.HostConfig.Privileged}}' "$cid" 2>/dev/null)
  if [ -z "$out" ]; then
    refuse "The container could not be inspected"
    return 1
  fi
  IFS='|' read -r project service image image_id network publish_all privileged <<EOF
$out
EOF

  if [ "$project" = "$SRV_PROJECT" ] && [ "$service" = "$SRV_SERVICE" ]; then
    pass "Container belongs to project $SRV_PROJECT, service $SRV_SERVICE"
  else
    fail "Container belongs to project $SRV_PROJECT, service $SRV_SERVICE (found '$project', '$service')"
    bad=1
  fi

  # Image: the pinned reference, the image it resolves to here, and ARM64.
  want_id=$(docker image inspect --format '{{.Id}}' "$PIN_IMAGE" 2>/dev/null)
  arch=$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "$PIN_IMAGE" 2>/dev/null)
  if [ "$image" = "$PIN_IMAGE" ] && [ -n "$want_id" ] && [ "$image_id" = "$want_id" ]; then
    pass "Image is the pinned image (${PIN_IMAGE%%@*}, by digest)"
  else
    fail "Image is the pinned image from $SRV_VERSIONS_REL"
    note "The container uses '${image%%@*}' (${image_id:-unknown id}); the pin resolves to ${want_id:-nothing on this Mac}."
    bad=1
  fi
  if [ "$arch" = "linux/arm64" ]; then
    pass "Image is linux/arm64"
  else
    fail "Image is linux/arm64 (found '${arch:-unknown}')"
    bad=1
  fi

  # Network and ports: exactly TCP 25565 on the bind address, on the bridge.
  if [ "$network" = "${SRV_PROJECT}_default" ]; then
    pass "Network is the project's own bridge network"
  else
    fail "Network is the project's own bridge network (found '$network')"
    note "Host networking would expose every port of the container, including RCON."
    bad=1
  fi
  if [ "$publish_all" = "false" ] && [ "$privileged" = "false" ]; then
    pass "Not privileged, and does not publish all ports"
  else
    fail "Not privileged, and does not publish all ports (privileged=$privileged, publish all=$publish_all)"
    bad=1
  fi
  keys=$(docker inspect --format '{{range $p, $b := .HostConfig.PortBindings}}{{$p}}{{println}}{{end}}' "$cid" 2>/dev/null | sed '/^$/d' | tr '\n' ' ')
  bindings=$(docker inspect --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{$p}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' "$cid" 2>/dev/null | sed '/^$/d' | tr '\n' ' ')
  if [ "$keys" = "$SRV_PORT/tcp " ] && [ "$bindings" = "$SRV_PORT/tcp $SRV_BIND:$SRV_PORT " ]; then
    pass "Publishes only TCP $SRV_PORT on $SRV_BIND"
  else
    fail "Publishes only TCP $SRV_PORT on $SRV_BIND"
    note "The container would publish: ${bindings:-$keys}"
    bad=1
  fi

  # Data folder: exactly one mount, the configured folder, on /data.
  mounts=$(docker inspect --format '{{range .Mounts}}{{.Type}}|{{.Destination}}|{{.RW}}|{{.Source}}{{println}}{{end}}' "$cid" 2>/dev/null | sed '/^$/d')
  if [ "$(printf '%s\n' "$mounts" | sed '/^$/d' | wc -l | tr -d ' ')" = 1 ]; then
    IFS='|' read -r mtype mdest mrw msrc <<EOF
$mounts
EOF
    if [ "$mtype" = bind ] && [ "$mdest" = /data ] && [ "$mrw" = true ] &&
      { [ "$msrc" = "$SRV_DATA" ] || [ "$msrc" -ef "$SRV_DATA" ]; }; then
      pass "Mounts only the data folder on /data: $(show_path "$SRV_DATA")"
    else
      fail "Mounts only the data folder on /data: $(show_path "$SRV_DATA")"
      note "The container mounts: $mtype $(show_path "$msrc") on $mdest"
      bad=1
    fi
  else
    fail "Mounts only the data folder on /data"
    note "The container has $(printf '%s\n' "$mounts" | sed '/^$/d' | wc -l | tr -d ' ') mounts."
    bad=1
  fi

  # Variables: values of the version settings only; names for the rest.
  env=$(docker inspect --format '{{range .Config.Env}}{{$k := index (split . "=") 0}}{{if or (eq $k "VERSION") (eq $k "PAPER_BUILD") (eq $k "TYPE") (eq $k "LEVEL") (eq $k "JAVA_VERSION") (eq $k "ONLINE_MODE") (eq $k "ENABLE_WHITELIST") (eq $k "ENFORCE_WHITELIST") (eq $k "ENABLE_RCON")}}{{.}}{{else}}{{$k}}{{end}}{{println}}{{end}}' "$cid" 2>/dev/null)
  envval() { printf '%s\n' "$env" | sed -n "s/^$1=//p" | tail -1; }
  if [ "$(envval TYPE)" = PAPER ] && [ "$(envval VERSION)" = "$PIN_MINECRAFT" ] && [ "$(envval PAPER_BUILD)" = "$PIN_PAPER" ]; then
    pass "Paper build $PIN_PAPER for Minecraft $PIN_MINECRAFT, as pinned"
  else
    fail "Paper build $PIN_PAPER for Minecraft $PIN_MINECRAFT, as pinned"
    note "The container has TYPE=$(envval TYPE), VERSION=$(envval VERSION), PAPER_BUILD=$(envval PAPER_BUILD)."
    bad=1
  fi
  case "$(envval JAVA_VERSION)" in
    "jdk-$PIN_JAVA."* | "jdk-$PIN_JAVA+"*) pass "Java $PIN_JAVA in the image ($(envval JAVA_VERSION))" ;;
    *)
      fail "Java $PIN_JAVA in the image (found '$(envval JAVA_VERSION)')"
      bad=1
      ;;
  esac
  if [ "$(envval LEVEL)" = "$SRV_WORLD" ] && [ "$(envval ONLINE_MODE)" = TRUE ] && [ "$(envval ENABLE_RCON)" = TRUE ]; then
    pass "World name $SRV_WORLD, online mode on, RCON inside the container only"
  else
    fail "World name $SRV_WORLD, online mode on, RCON inside the container only"
    note "The container has LEVEL=$(envval LEVEL), ONLINE_MODE=$(envval ONLINE_MODE), ENABLE_RCON=$(envval ENABLE_RCON)."
    bad=1
  fi
  if [ "$(envval ENABLE_WHITELIST)" = TRUE ] && [ "$(envval ENFORCE_WHITELIST)" = TRUE ]; then
    pass "Allowlist on and enforced"
  else
    fail "Allowlist on and enforced"
    note "The container has ENABLE_WHITELIST=$(envval ENABLE_WHITELIST), ENFORCE_WHITELIST=$(envval ENFORCE_WHITELIST). Both must be TRUE in compose.minecraft.yaml."
    bad=1
  fi
  names=$(printf '%s\n' "$env" | sed 's/=.*//')
  if printf '%s\n' "$names" | grep -Eq '^RCON_PASSWORD(_FILE)?$'; then
    fail "No RCON password in the container settings"
    note "Remove RCON_PASSWORD from .env and your shell (decision 1)."
    bad=1
  else
    pass "No RCON password in the container settings"
  fi
  unset -f envval
  [ "$bad" -eq 0 ]
}

# Ports Docker really published for a running container.
check_live_ports() {
  local live
  live=$(docker inspect --format '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{$p}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' "$1" 2>/dev/null | sed '/^$/d' | tr '\n' ' ')
  if [ "$live" = "$SRV_PORT/tcp $SRV_BIND:$SRV_PORT " ]; then
    pass "Listening only on $SRV_BIND:$SRV_PORT (TCP)"
  else
    refuse "Listening only on $SRV_BIND:$SRV_PORT (TCP)" "Docker published: ${live:-nothing}"
  fi
}

# Prints the value of KEY in a server.properties file, in lower case. The last
# line wins, as it does for the server.
property_value() { # property_value FILE KEY
  sed -n "s/^[[:space:]]*$2[[:space:]]*[=:][[:space:]]*//p" "$1" 2>/dev/null |
    tail -1 | tr -d '\r' | sed 's/[[:space:]]*$//' | tr '[:upper:]' '[:lower:]'
}

# Who may join, as the running server itself has it: the image writes
# server.properties from the container settings at every start, and the server
# rewrites it when someone types "whitelist off". A missing value is a failure.
check_access_properties() { # check_access_properties DATA-FOLDER
  local file="$1/server.properties" key value off=""
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    refuse "Online mode and the allowlist are on in the running server" "Its server.properties could not be read."
    return 1
  fi
  for key in online-mode white-list enforce-whitelist; do
    value=$(property_value "$file" "$key")
    [ "$value" = true ] || off="$off $key=${value:-(not set)}"
  done
  if [ -z "$off" ]; then
    pass "Online mode and the allowlist are on in the running server"
  else
    refuse "Online mode and the allowlist are on in the running server" "server.properties has:$off. Each must be true."
  fi
}

# Removes a container that was created and never started.
remove_unstarted() {
  docker rm "$1" >/dev/null 2>&1 && note "The container was removed; nothing was started."
  SRV_PENDING_CID=""
}

on_interrupt() {
  if [ -n "$SRV_PENDING_CID" ]; then
    docker rm "$SRV_PENDING_CID" >/dev/null 2>&1
    printf '\nInterrupted. The container was created but never started, and was removed.\n'
  fi
  exit 130
}

# Waits until CID is healthy. Returns 0 healthy, 2 it stopped or restarted,
# 3 timed out. BASE is the restart count when the wait began (0 for a container
# this run started), so only a restart during this wait counts.
wait_healthy() { # wait_healthy CID TIMEOUT [BASE]
  local cid=$1 timeout=$2 base=${3:-0} start now elapsed next=30
  start=$(date +%s)
  while :; do
    container_status "$cid" || return 2
    if [ "$ST_STATUS" = running ] && [ "$ST_HEALTH" = healthy ]; then
      return 0
    fi
    case "$ST_STATUS" in
      running | created) ;;
      *) return 2 ;;
    esac
    [ "$ST_RESTARTS" -le "$base" ] 2>/dev/null || return 2
    now=$(date +%s)
    elapsed=$((now - start))
    [ "$elapsed" -lt "$timeout" ] || return 3
    if [ "$elapsed" -ge "$next" ]; then
      info "Still starting (${elapsed}s, health: $ST_HEALTH)"
      next=$((next + 30))
    fi
    # Poll every second at first, so a crash loop is caught on its first restart.
    if [ "$elapsed" -lt 30 ]; then sleep 1; else sleep "$SRV_POLL"; fi
  done
}

# The versions the running server reports. Sets RUN_JAVA, RUN_MINECRAFT,
# RUN_PAPER (build number) and RUN_PAPER_FULL; "unknown" when not found.
read_running_versions() {
  local cid=$1 since=$2 log line token
  RUN_JAVA=unknown
  RUN_MINECRAFT=unknown
  RUN_PAPER=unknown
  RUN_PAPER_FULL=unknown
  line=$(docker exec "$cid" java -version 2>&1 | head -1)
  token=$(printf '%s\n' "$line" | sed -n 's/.*version "\([0-9][0-9.+_a-z-]*\)".*/\1/p')
  [ -z "$token" ] || RUN_JAVA=$token
  log=$(docker logs --since "$since" "$cid" 2>&1)
  # Paper: "[bootstrap] Loading Paper 26.3-273-main@abc (...) for Minecraft 26.3"
  line=$(printf '%s\n' "$log" | grep -E 'Loading Paper [^ ]+ for Minecraft [^ ]+' | tail -1)
  if [ -n "$line" ]; then
    RUN_PAPER_FULL=$(printf '%s\n' "$line" | sed -n 's/.*Loading Paper \([^ ]*\).*/\1/p')
    RUN_MINECRAFT=$(printf '%s\n' "$line" | sed -n 's/.* for Minecraft \([^ ]*\).*/\1/p')
  else
    line=$(printf '%s\n' "$log" | grep -E 'running Paper version [^ ]+' | tail -1)
    [ -z "$line" ] || RUN_PAPER_FULL=$(printf '%s\n' "$line" | sed -n 's/.*running Paper version \([^ ]*\).*/\1/p')
    line=$(printf '%s\n' "$log" | grep -E 'Starting minecraft server version [^ ]+' | tail -1)
    [ -z "$line" ] || RUN_MINECRAFT=$(printf '%s\n' "$line" | sed -n 's/.*Starting minecraft server version \([^ ]*\).*/\1/p')
  fi
  # Build number: the number after the Minecraft version, as in 26.3-273-main.
  if [ "$RUN_PAPER_FULL" != unknown ]; then
    token=$(printf '%s\n' "$RUN_PAPER_FULL" | sed -n 's/^[0-9][0-9.]*-\([0-9][0-9]*\)\([^0-9].*\)\{0,1\}$/\1/p')
    [ -z "$token" ] || RUN_PAPER=$token
  fi
  [ -n "$RUN_JAVA" ] || RUN_JAVA=unknown
  [ -n "$RUN_MINECRAFT" ] || RUN_MINECRAFT=unknown
  [ -n "$RUN_PAPER_FULL" ] || RUN_PAPER_FULL=unknown
}

# Compares the running versions with the pins. Returns 1 on a mismatch.
check_running_versions() {
  local bad=0 major=${RUN_JAVA%%.*}
  major=${major%%+*}
  if [ "$RUN_JAVA" = unknown ]; then
    warn "Running Java version could not be read"
  elif [ "$major" = "$PIN_JAVA" ]; then
    pass "Running Java $RUN_JAVA (pin: $PIN_JAVA)"
  else
    fail "Running Java $RUN_JAVA, but the pin is Java $PIN_JAVA"
    bad=1
  fi
  if [ "$RUN_MINECRAFT" = unknown ]; then
    warn "Running Minecraft version could not be read from the log"
  elif [ "$RUN_MINECRAFT" = "$PIN_MINECRAFT" ]; then
    pass "Running Minecraft $RUN_MINECRAFT (pin: $PIN_MINECRAFT)"
  else
    fail "Running Minecraft $RUN_MINECRAFT, but the pin is $PIN_MINECRAFT"
    bad=1
  fi
  if [ "$RUN_PAPER" = unknown ]; then
    warn "Running Paper build could not be read from the log (${RUN_PAPER_FULL})"
  elif [ "$RUN_PAPER" = "$PIN_PAPER" ]; then
    pass "Running Paper build $RUN_PAPER (pin: $PIN_PAPER)"
  else
    fail "Running Paper build $RUN_PAPER, but the pin is $PIN_PAPER"
    bad=1
  fi
  [ "$bad" -eq 0 ]
}

# Stops CID cleanly and confirms the world-save lines of this stop only.
# Returns 0 saved, 1 not confirmed.
clean_stop() {
  local cid=$1 since grace log bad=0 started done_line
  grace=$(docker inspect --format '{{if .Config.StopTimeout}}{{.Config.StopTimeout}}{{end}}' "$cid" 2>/dev/null)
  case "$grace" in '' | *[!0-9]*) grace=120 ;; esac
  # The engine's clock, so the log is read from this stop on.
  since=$(docker info --format '{{.SystemTime}}' 2>/dev/null)
  info "Stopping: the server saves the world first (up to ${grace}s)"
  if ! docker stop -t "$grace" "$cid" >/dev/null 2>&1; then
    refuse "docker stop failed" "Run 'make inspect' and 'make logs'."
    return 1
  fi
  container_status "$cid" || { refuse "The container could not be inspected after the stop"; return 1; }
  if [ "$ST_STATUS" != exited ]; then
    fail "Server stopped (state: $ST_STATUS)"
    bad=1
  elif [ "$ST_OOM" = true ]; then
    fail "Server stopped, but it ran out of memory"
    bad=1
  elif [ "$ST_EXIT" = 137 ]; then
    fail "Server was killed before it finished stopping (exit code 137)"
    note "Paper may not have saved everything. Run 'make logs' to check the last lines."
    bad=1
  else
    pass "Server stopped (exit code $ST_EXIT)"
  fi
  if [ -n "$since" ]; then
    log=$(docker logs --since "$since" "$cid" 2>&1)
  else
    log=""
  fi
  started=$(printf '%s\n' "$log" | grep -F "$SRV_SAVE_START" | tail -1)
  done_line=$(printf '%s\n' "$log" | grep -E "$SRV_SAVE_DONE" | tail -1)
  if [ -n "$started" ] && [ -n "$done_line" ]; then
    pass "The log of this stop shows the world save"
    note "${started##*]: }"
    note "${done_line##*]: }"
  else
    fail "The log of this stop shows the world save"
    note "Expected '$SRV_SAVE_START', then the end of the save ('All RegionFile I/O tasks to complete')."
    note "Run 'make logs' to read the end of the log."
    bad=1
  fi
  [ "$bad" -eq 0 ]
}

run_preflight() {
  local out rc
  out=$(./scripts/preflight.sh 2>&1)
  rc=$?
  if [ "$rc" -eq 0 ]; then
    if printf '%s\n' "$out" | grep -q '^  WARN'; then
      pass "Preflight passed, with warnings (run 'make preflight' to read them)"
    else
      pass "Preflight passed"
    fi
    return 0
  fi
  fail "Preflight did not pass. Its report:"
  printf '%s\n' "$out" | sed 's/^/        /'
  return 1
}

timeout_setting() {
  local t=${UP_TIMEOUT:-$SRV_DEFAULT_TIMEOUT}
  case "$t" in
    '' | *[!0-9]*) t=0 ;;
  esac
  if [ "$t" -lt 30 ] || [ "$t" -gt 7200 ]; then
    printf 'UP_TIMEOUT must be a whole number of seconds from 30 to 7200.\n' >&2
    return 1
  fi
  SRV_TIMEOUT=$t
}

# Common start: create, check, start, wait, report. MODE is up or data-init.
# Returns 0 ready, 1 refused before start, 2 failed after start, 3 timed out.
# From here until the container runs, no move or restore can begin; one that began
# before has the lock, and this waits or refuses.
gate_and_start() {
  local mode=$1 out rc
  section "Container (created, checked, then started)"
  ws_lock || return 1
  out=$(settings_compose create --force-recreate --quiet-pull "$SRV_SERVICE" 2>&1)
  rc=$?
  find_container || return 1
  if [ "$rc" -ne 0 ] || [ -z "$SRV_CID" ]; then
    fail "Create the container (nothing starts)"
    printf '%s\n' "$out" | tail -3 | sed 's/^/        /'
    [ -z "$SRV_CID" ] || remove_unstarted "$SRV_CID"
    return 1
  fi
  SRV_PENDING_CID=$SRV_CID
  pass "Created the container without starting it"
  if ! container_checks "$SRV_CID"; then
    remove_unstarted "$SRV_CID"
    return 1
  fi
  if ! record_still_allows "$mode"; then
    remove_unstarted "$SRV_CID"
    return 1
  fi
  if ! docker start "$SRV_CID" >/dev/null 2>&1; then
    SRV_PENDING_CID=""
    fail "Start the container"
    note "Run 'make logs'. Is another program using $SRV_BIND:$SRV_PORT?"
    docker stop -t 30 "$SRV_CID" >/dev/null 2>&1
    return 2
  fi
  SRV_PENDING_CID=""
  ws_unlock
  pass "Started"
  wait_and_report "$mode"
}

# Waits for the started container and prints ready. Returns 0, 2, or 3 as
# gate_and_start. BASE as in wait_healthy.
wait_and_report() { # wait_and_report MODE [BASE]
  local mode=$1 base=${2:-0} rc since
  section "Startup"
  info "Waiting until the server is healthy (up to ${SRV_TIMEOUT}s; a first run takes longer)"
  wait_healthy "$SRV_CID" "$SRV_TIMEOUT" "$base"
  rc=$?
  if [ "$rc" -eq 2 ]; then
    fail "The server stopped during startup (state: $ST_STATUS, exit code $ST_EXIT, restarts $ST_RESTARTS)"
    note "Its last log lines:"
    docker logs --tail 5 "$SRV_CID" 2>&1 | sed 's/^/          /'
    docker stop -t 30 "$SRV_CID" >/dev/null 2>&1
    note "The container is stopped so it does not restart in a loop. Run 'make logs' for the whole log."
    return 2
  elif [ "$rc" -eq 3 ]; then
    fail "Not healthy after ${SRV_TIMEOUT}s (health: $ST_HEALTH)"
    note "The server is still running and may just be slow. Run 'make logs', then 'make inspect'."
    [ "$mode" != data-init ] || note "When it shows Done, run 'make stop', then 'make data-init' again to confirm."
    return 3
  fi
  pass "Healthy"
  if ! check_live_ports "$SRV_CID"; then
    docker stop "$SRV_CID" >/dev/null 2>&1
    note "The server was stopped."
    return 2
  fi
  if ! check_access_properties "$SRV_DATA"; then
    note "Players who are not approved could join. Stopping it."
    clean_stop "$SRV_CID"
    return 2
  fi
  since=$ST_STARTED
  read_running_versions "$SRV_CID" "$since"
  if ! check_running_versions; then
    note "The running server does not match the pins. Stopping it."
    clean_stop "$SRV_CID"
    return 2
  fi
  printf '\nready: Java %s, Minecraft %s, Paper %s, on %s:%s (%s)\n' \
    "$RUN_JAVA" "$RUN_MINECRAFT" "$RUN_PAPER_FULL" "$SRV_BIND" "$SRV_PORT" "$ST_NAME"
  return 0
}

# --- Commands ---------------------------------------------------------------

cmd_up() {
  timeout_setting || return 2
  printf 'Start the server (make up)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  pass "Configuration resolved (project $SRV_PROJECT)"

  section "World record"
  check_may_play || return 1

  section "Data folder"
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse_state_for_up
    return 1
  fi
  pass "Saved world present: $(show_path "$SRV_DATA")/$SRV_WORLD/level.dat"

  section "Preflight"
  run_preflight || return 1

  section "Server"
  find_container || return 1
  if [ -n "$SRV_CID" ]; then
    container_status "$SRV_CID" || return 1
    case "$ST_STATUS" in
      running)
        info "The server is already running ($ST_NAME); checking it, not restarting it"
        if ! container_checks "$SRV_CID"; then
          note "The running container does not pass the gate. Run 'make stop', then 'make up'."
          return 1
        fi
        if [ "$ST_HEALTH" = healthy ]; then
          pass "Healthy"
          check_live_ports "$SRV_CID" || return 1
          if ! check_access_properties "$SRV_DATA"; then
            note "The server is still running. Run 'make stop', then 'make up', which turns them on again."
            return 1
          fi
          read_running_versions "$SRV_CID" "$ST_STARTED"
          check_running_versions || return 1
          printf '\nready: Java %s, Minecraft %s, Paper %s, on %s:%s (%s, already running)\n' \
            "$RUN_JAVA" "$RUN_MINECRAFT" "$RUN_PAPER_FULL" "$SRV_BIND" "$SRV_PORT" "$ST_NAME"
          return 0
        fi
        # Docker may have restarted it before (after a crash); only a restart
        # during this wait means it is failing to start.
        wait_and_report up "$ST_RESTARTS"
        [ $? -eq 0 ] || return 1
        return 0
        ;;
      created | exited) ;;
      *)
        refuse "The server container is $ST_STATUS" "Run 'make logs', then 'make stop', then 'make up'."
        return 1
        ;;
    esac
  fi
  check_no_other_user "$SRV_CID" || return 1
  gate_and_start up
  [ $? -eq 0 ] || return 1
}

# Takes back the record this run made, when nothing was started: only if it is
# still that record, and there is no world.
forget_first_world() {
  ws_load
  world_state "$SRV_DATA"
  [ "$WS_STATUS" = ok ] && [ "$WS_STATE" = creating ] && [ "$WS_WORLD" = "$SRV_WORLD_ID" ] || return 0
  case "$SRV_STATE" in
    missing | empty) rm -f "${WS_FILE:?}" && note "The record of this run was removed too." ;;
  esac
}

# The record, for data-init. Sets SRV_FIRST to 1 when there is none yet and
# the operator still has to confirm a new world.
data_init_record() {
  SRV_FIRST=0
  ws_load
  case "$WS_STATUS:$WS_STATE" in
    ok:active)
      check_not_shut_away || return 1
      pass "This Mac may run its world (record: active)"
      ;;
    ok:creating)
      check_not_shut_away || return 1
      SRV_WORLD_ID=$WS_WORLD
      pass "The first world was started before and is not finished; going on with it"
      ;;
    missing:*)
      check_not_shut_away || return 1
      check_no_move_traces || return 1
      SRV_FIRST=1
      info "No record yet, as on a first run"
      ;;
    *)
      ws_refuse
      return 1
      ;;
  esac
}

# The world of a data-init is on the disk and the server is stopped: from now on
# this Mac may run it.
finish_first_world() {
  ws_lock || return 1
  if ! ws_update active "$SRV_WORLD_ID" none; then
    refuse "The world record could not be updated: $WS_ERROR" "The world itself is saved. Run 'make data-init' again."
    return 1
  fi
  pass "Recorded: this Mac runs this world"
}

cmd_data_init() {
  local created=0 recorded=0 p
  timeout_setting || return 2
  printf 'Create the first world (make data-init)\n'
  section "Configuration"
  check_overrides || return 1
  resolve_config || return 1
  pass "Configuration resolved (project $SRV_PROJECT)"
  p=$(show_path "$SRV_DATA")

  section "World record"
  ws_lock || return 1
  data_init_record || return 1

  section "Data folder"
  world_state "$SRV_DATA"
  if [ "$SRV_FIRST" -eq 1 ] && [ "$SRV_STATE" = world ]; then
    refuse "There is already a saved world at $p/$SRV_WORLD, but no record that this Mac may run it" \
      "If this Mac runs it since before 0.1.1, run 'make world-claim' once. Nothing was changed."
    return 1
  fi
  if [ "$WS_STATE" = active ]; then
    case "$SRV_STATE" in
      missing | empty | no-world)
        # A new world here would take the place of the one the record names.
        refuse "This Mac has a world, but it is not in the data folder: $p" \
          "Check MC_DATA_DIR in .env. If the folder is on an external drive, connect it." \
          "If the world is lost, put a backup back with 'make restore'." \
          "For a separate new world, use another settings folder (MC_CONFIG_DIR) with its own data folder."
        return 1
        ;;
    esac
  fi
  case "$SRV_STATE" in
    world)
      if [ "$WS_STATE" = creating ]; then
        find_container || return 1
        if [ -n "$SRV_CID" ]; then
          container_status "$SRV_CID" || return 1
          case "$ST_STATUS" in
            created | exited) ;;
            *)
              refuse "The server that makes the first world is still $ST_STATUS" "When 'make logs' shows Done, run 'make stop', then 'make data-init' again."
              return 1
              ;;
          esac
        fi
        pass "The first world is saved at $p/$SRV_WORLD"
        finish_first_world || return 1
        note "Run 'make up' to start the server."
        return 0
      fi
      pass "A saved world is already at $p/$SRV_WORLD. Nothing to do; it was not changed."
      note "Run 'make up' to start the server."
      return 0
      ;;
    missing) info "The data folder does not exist yet; it will be created: $p" ;;
    empty) pass "The data folder exists and is empty: $p" ;;
    no-world)
      refuse "The data folder holds files but no saved world: $p" \
        "data-init writes only into a missing or empty folder, because the server changes the owner of every file in it." \
        "Check MC_DATA_DIR in .env. If those files are not needed, move them away, then run 'make data-init' again."
      return 1
      ;;
    *)
      refuse_state_for_up
      return 1
      ;;
  esac

  section "Server"
  find_container || return 1
  if [ -n "$SRV_CID" ]; then
    container_status "$SRV_CID" || return 1
    case "$ST_STATUS" in
      created | exited) ;;
      *)
        refuse "The server container is $ST_STATUS" "data-init is for a first run. Run 'make stop' first."
        return 1
        ;;
    esac
  fi
  pass "No server is running for project $SRV_PROJECT"
  if [ "$SRV_STATE" = empty ]; then
    check_no_other_user "$SRV_CID" || return 1
  fi

  section "Preflight"
  run_preflight || return 1

  if [ "$SRV_FIRST" -eq 1 ]; then
    section "A new world"
    check_no_move_traces || return 1
    info "This creates a new, empty world on this Mac. If you want to move a world here from another Mac, stop now and run 'make move-prepare'."
    ws_typed "$WS_NEW_PHRASE" || return 1
    SRV_WORLD_ID=$(ws_new_world_id) || refuse "A world ID could not be made" || return 1
    if ! ws_create creating "$SRV_WORLD_ID" none; then
      refuse "The world record could not be written: $WS_ERROR" "Nothing was created."
      return 1
    fi
    recorded=1
    pass "Recorded: the first world is being created"
  fi

  section "Create the data folder"
  if [ "$SRV_STATE" = missing ]; then
    if ! create_data_folder "$SRV_DATA"; then
      [ "$recorded" -eq 0 ] || forget_first_world
      return 1
    fi
    created=1
  else
    info "Using the existing empty folder"
  fi
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != empty ]; then
    refuse "The data folder is no longer empty: $p" "Something else wrote into it. Check it, then try again."
    return 1
  fi

  gate_and_start data-init
  case $? in
    0) ;;
    1)
      if [ "$created" -eq 1 ] && rmdir "$SRV_DATA" 2>/dev/null; then
        note "The data folder this run created was empty and was removed."
      fi
      [ "$recorded" -eq 0 ] || forget_first_world
      return 1
      ;;
    *) return 1 ;;
  esac

  section "Save and stop"
  clean_stop "$SRV_CID" || return 1
  world_state "$SRV_DATA"
  if [ "$SRV_STATE" != world ]; then
    refuse "No saved world after the first run: $p/$SRV_WORLD/level.dat is missing" "Run 'make logs' to see what happened."
    return 1
  fi
  pass "Saved world created: $p/$SRV_WORLD/level.dat"
  finish_first_world || return 1
  printf '\ndata-init: done. The server is stopped. Run '"'"'make up'"'"' to start it.\n'
}

cmd_stop() {
  printf 'Stop the server (make stop)\n\n'
  command -v docker >/dev/null 2>&1 || refuse "The docker command was not found" || return 1
  docker_running || refuse "Docker is not running" "Start Docker Desktop. If Docker is not running, neither is the server." || return 1
  project_name_only || return 1
  find_container || return 1
  if [ -z "$SRV_CID" ]; then
    pass "No server container exists for project $SRV_PROJECT; nothing to stop"
    return 0
  fi
  container_status "$SRV_CID" || return 1
  case "$ST_STATUS" in
    running | restarting | paused) ;;
    *)
      pass "The server is not running ($ST_NAME: $ST_STATUS); nothing to stop"
      return 0
      ;;
  esac
  clean_stop "$SRV_CID" || return 1
  printf '\nstopped: the world was saved. It stays stopped after a Mac restart until you run '"'"'make up'"'"'.\n'
}

cmd_logs() {
  command -v docker >/dev/null 2>&1 || refuse "The docker command was not found" || return 1
  docker_running || refuse "Docker is not running" "Start Docker Desktop." || return 1
  project_name_only || return 1
  find_container || return 1
  if [ -z "$SRV_CID" ]; then
    printf 'No server container exists for project %s. Run '"'"'make up'"'"' first.\n' "$SRV_PROJECT"
    return 1
  fi
  printf 'Following the server log. Press Control-C to stop following; the server keeps running.\n\n'
  exec docker logs --follow --tail 100 "$SRV_CID"
}

# The project name for stop, logs, and inspect, from the name line of
# compose.yaml. COMPOSE_PROJECT_NAME is ignored here: "up" refuses to start
# with it, so the server always runs under this name.
project_name_only() {
  SRV_PROJECT=""
  [ -f compose.yaml ] && SRV_PROJECT=$(sed -n 's/^name:[[:space:]]*//p' compose.yaml | head -1 | tr -d "\"' ")
  [ -n "$SRV_PROJECT" ] || refuse "The Compose project name could not be read from compose.yaml"
}

# Read-only report. Changes no file and starts nothing. Always exits 0.
cmd_inspect() {
  local p overrides v f live mounts msrc level when
  printf 'Server inspect (read-only: nothing is changed)\n'

  section "Configuration"
  overrides=""
  for v in $SRV_OVERRIDE_VARS; do
    printenv "$v" >/dev/null 2>&1 && overrides="$overrides $v(shell)"
  done
  for f in $SRV_OVERRIDE_FILES; do
    { [ -e "$f" ] || [ -L "$f" ]; } && overrides="$overrides $f"
  done
  if [ -f "$SETTINGS_ENV" ] && grep -Eq '^[[:space:]]*(export[[:space:]]+)?COMPOSE_[A-Za-z0-9_]*[[:space:]]*[=:]' "$SETTINGS_ENV"; then
    overrides="$overrides COMPOSE_*(.env)"
  fi
  if [ -n "$overrides" ]; then
    warn "Compose overrides in play:$overrides ('make up' refuses to start)"
  fi
  if ! command -v docker >/dev/null 2>&1; then
    fail "The docker command was not found"
    return 0
  fi
  printf '  Settings:      %s\n' "$(settings_show)"
  ws_load
  printf '  World record:  %s\n' "$(ws_describe)"
  [ -z "$WS_WORLD" ] || [ "$WS_WORLD" = none ] || printf '  World ID:      %s\n' "$WS_WORLD"
  ws_allows_play || note "$(ws_next)"
  if ! settings_ready "$SRV_ROOT"; then
    fail "$SETTINGS_WHY"
    note "$SETTINGS_FIX"
    return 0
  fi
  if ! resolve_config >/dev/null 2>&1; then
    fail "The configuration does not resolve; run 'make config' and 'make preflight'"
    SRV_DATA=""
  fi
  project_name_only >/dev/null 2>&1
  if [ -n "$SRV_DATA" ]; then
    printf '  Project:       %s\n' "$SRV_PROJECT"
    printf '  Data folder:   %s\n' "$(show_path "$SRV_DATA")"
    printf '  World:         %s (%s/%s/level.dat)\n' "$SRV_WORLD" "$(show_path "$SRV_DATA")" "$SRV_WORLD"
    printf '  Game address:  %s:%s (TCP)\n' "$SRV_BIND" "$SRV_PORT"
  fi

  if [ -n "$SRV_DATA" ]; then
    section "Data folder"
    p=$(show_path "$SRV_DATA")
    world_state "$SRV_DATA"
    case "$SRV_STATE" in
      world)
        level="$SRV_DATA/$SRV_WORLD/level.dat"
        when=$(stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$level" 2>/dev/null)
        pass "Saved world present (level.dat last saved ${when:-at an unknown time})"
        ;;
      missing) fail "Missing: nothing at $p (wrong path, or a drive not connected?)" ;;
      moved) info "The world moved to another Mac; a small file at $p keeps its place" ;;
      broken-link) fail "The path is a link to something that does not exist" ;;
      not-folder) fail "The path is a file, not a folder" ;;
      unreadable) fail "The folder or its level.dat cannot be read" ;;
      empty-level) fail "level.dat is empty: the world may be damaged" ;;
      empty) warn "The folder is empty: no saved world ('make data-init' creates one)" ;;
      no-world) warn "The folder holds files but no saved world ($SRV_WORLD/level.dat)" ;;
    esac
  fi

  section "Server"
  if ! docker_running; then
    warn "Docker is not running, so the server is not running"
    return 0
  fi
  if [ -z "$SRV_PROJECT" ]; then
    warn "Project name unknown; cannot look for the server container"
    return 0
  fi
  find_container >/dev/null 2>&1
  if [ -z "$SRV_CID" ]; then
    printf '  Container:     none for project %s (never started, or removed)\n' "$SRV_PROJECT"
    return 0
  fi
  container_status "$SRV_CID"
  case "$ST_STATUS" in
    running)
      printf '  Container:     %s, running, health %s, started %s\n' "$ST_NAME" "$ST_HEALTH" "${ST_STARTED%%.*}"
      live=$(docker inspect --format '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{.HostIp}}:{{.HostPort}} -> {{$p}}  {{end}}{{end}}' "$SRV_CID" 2>/dev/null)
      printf '  Published:     %s\n' "${live:-nothing}"
      ;;
    *)
      printf '  Container:     %s, %s (exit code %s)\n' "$ST_NAME" "$ST_STATUS" "$ST_EXIT"
      ;;
  esac
  if [ -n "$SRV_DATA" ]; then
    mounts=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$SRV_CID" 2>/dev/null)
    msrc=$mounts
    if [ -z "$msrc" ]; then
      warn "The container mounts no data folder"
    elif [ "$msrc" = "$SRV_DATA" ] || [ "$msrc" -ef "$SRV_DATA" ]; then
      pass "The container uses the configured data folder"
    else
      warn "The container uses a different data folder: $(show_path "$msrc")"
    fi
  fi
  return 0
}

usage() {
  printf 'Usage: scripts/server.sh up|data-init|stop|logs|inspect\n'
}

main() {
  cd "$SRV_ROOT" || exit 1
  trap on_interrupt INT TERM
  case "$#:${1:-}" in
    1:up) cmd_up ;;
    1:data-init) cmd_data_init ;;
    1:stop) cmd_stop ;;
    1:logs) cmd_logs ;;
    1:inspect) cmd_inspect ;;
    1:-h | 1:--help) usage ;;
    *)
      usage >&2
      return 2
      ;;
  esac
}

# Run only when executed, so tests can source the functions.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
  exit $?
fi
