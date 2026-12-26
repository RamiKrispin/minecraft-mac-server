#!/bin/bash
# Release checks for v0.0.2: first server boot.
#
# Usage:
#   scripts/test-v0.0.2.sh                    the release checks
#   scripts/test-v0.0.2.sh --before-restart   before you restart the Mac
#   scripts/test-v0.0.2.sh --after-restart    after you restart it and sign in
#
# Release checks (the default):
# - Only committed files are tested. They are copied to a temporary folder
#   under tmp/, with a throwaway .env, profile, data folder, and its own
#   Compose project name, so your server's container and world are never used.
# - It boots a real Paper server (disposable world, 127.0.0.1 only) only when
#   MINECRAFT_EULA=TRUE is in your .env in this checkout (or, in a Git worktree
#   without one, in the main checkout). That one line is the only thing read
#   from your .env; the script never accepts the EULA for you.
#   A first boot downloads the server files from Mojang and Paper.
# - It skips the boot when your server is running or port 25565 is in use. It
#   never stops your server, pulls an image, or changes a Mac setting.
#
# The restart modes look at your real server (Compose project from
# compose.yaml) and change nothing: no start, stop, or file in the data folder.
# --before-restart records the boot time under tmp/ so that --after-restart can
# prove a restart happened.
#
# Results are printed and saved under tmp/test-results/ (ignored by Git).
# Result: PASS (exit 0), FAIL (exit 1), or INCOMPLETE when a check was skipped
# (exit 1): a release check that did not run has not passed. Exit 2: usage.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { printf 'Usage: scripts/test-v0.0.2.sh [--before-restart | --after-restart]\n'; }

MODE=release
case "$#:${1:-}" in
  0:) ;;
  1:--before-restart) MODE=before-restart ;;
  1:--after-restart) MODE=after-restart ;;
  1:-h | 1:--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P) || exit 1
RESULT_REL="tmp/test-results/v0.0.2-$MODE-$(date +%Y%m%d-%H%M%S).txt"
RESULT="$ROOT/$RESULT_REL"
MARKER="$ROOT/tmp/test-results/v0.0.2-before-restart.marker"
REAL_PROJECT=$(sed -n 's/^name: *//p' "$ROOT/compose.yaml" | head -n 1)
[ -n "$REAL_PROJECT" ] || REAL_PROJECT=minecraft-mac-server
TEST_PROJECT="mcms-test-$$"
DATA_NAME=v002-data   # distinctive, so a refusal that names the folder is recognisable
GAME_PORT=25565
RCON_PORT=25575

# Settings in your shell would override the throwaway .env and the project.
unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT MAKEFLAGS MFLAGS

if ! git -C "$ROOT" check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file was written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
# Under the repository (and so under /Users), which Docker Desktop shares.
T=$(mktemp -d "$ROOT/tmp/v002-test.XXXXXX") || exit 1
WORK="$T/checkout"
# Your real settings file, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
# shellcheck source=lib/test-record.sh
. "$ROOT/scripts/lib/test-record.sh" || exit 1
REAL_ENV=$SETTINGS_ENV
# The settings folder of the copies. Exported, so nothing here reads yours.
SETTINGS="$T/settings"
export MC_CONFIG_DIR="$SETTINGS"
mkdir -p "$SETTINGS" || exit 1
DATA="$WORK/runtime/$DATA_NAME"
SECRET="$T/rcon-password"    # filled after a boot; never printed

# Removes only the containers and networks of this run's test projects.
remove_test_containers() {
  local project id
  command -v docker >/dev/null 2>&1 || return 0
  for project in "$TEST_PROJECT" "$TEST_PROJECT-other"; do
    for id in $(docker ps -a -q --filter "label=com.docker.compose.project=$project" 2>/dev/null); do
      docker rm -f "$id" >/dev/null 2>&1
    done
    docker network rm "${project}_default" >/dev/null 2>&1
  done
}

cleanup() {
  [ "$MODE" != "release" ] || remove_test_containers
  [ ! -d "$DATA" ] || chmod u+rwx "$DATA" 2>/dev/null
  case "$T" in "$ROOT"/tmp/v002-test.*) rm -rf "$T" ;; esac
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

PASSED=0
FAILED=0
SKIPPED=0
STEP=0
OUT=""
RC=0

step() { STEP=$((STEP + 1)); printf '\n=== Step %d: %s\n' "$STEP" "$1"; }
pass() { PASSED=$((PASSED + 1)); printf '  PASS  %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL  %s\n' "$1"; }
skip() { SKIPPED=$((SKIPPED + 1)); printf '  SKIP  %s\n' "$1"; }
note() { printf '        %s\n' "$1"; }
check() { # check CONDITION-STATUS PASS-TEXT [FAIL-TEXT]
  if [ "$1" -eq 0 ]; then pass "$2"; else fail "${3:-$2}"; fi
}

# Keeps the RCON password and your home folder path out of the output.
clean_output() {
  if [ -s "$SECRET" ]; then grep -vF -f "$SECRET"; else cat; fi |
    sed -e "s|${HOME:-/nonexistent}|~|g"
}

show() { [ -z "$1" ] || printf '%s\n' "$1" | clean_output | sed 's/^/    | /'; }

# run LABEL COMMAND...: runs it, prints its output indented, sets OUT and RC.
run() {
  printf '  $ %s\n' "$1"
  shift
  OUT=$("$@" </dev/null 2>&1)
  RC=$?
  show "$OUT"
}

in_work() { make --no-print-directory -C "$WORK" "$@"; }
first_world() { printf 'new world\n' | in_work data-init; }
in_root() { (cd "$ROOT" && "$@"); }

has() { printf '%s\n' "$OUT" | grep -qF -- "$1"; }
has_re() { printf '%s\n' "$OUT" | grep -qiE -- "$1"; }

# --- Docker, network, and file helpers --------------------------------------

containers_of() { # containers_of PROJECT [extra docker ps args]
  local project=$1
  shift
  docker ps -q "$@" --filter "label=com.docker.compose.project=$project" 2>/dev/null
}

running_test_containers() {
  containers_of "$TEST_PROJECT"
  containers_of "$TEST_PROJECT-other"
}

all_test_containers() {
  containers_of "$TEST_PROJECT" -a
  containers_of "$TEST_PROJECT-other" -a
}

real_containers() {
  docker ps -a --filter "label=com.docker.compose.project=$REAL_PROJECT" \
    --format '{{.ID}} {{.State}}' 2>/dev/null | sort
}

inspect() { docker inspect --format "$2" "$1" 2>/dev/null; }

env_names() { inspect "$1" '{{range .Config.Env}}{{println .}}{{end}}' | sed 's/=.*//' | sed '/^$/d'; }

port_bindings() {
  inspect "$1" '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{$p}} {{.HostIp}}:{{.HostPort}}{{println}}{{end}}{{end}}' |
    sed '/^$/d'
}

# Local addresses of the processes listening on a TCP port.
listeners() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n//p'; }

port_in_use() { [ -n "$(listeners "$1")" ] || nc -z -G 2 127.0.0.1 "$1" >/dev/null 2>&1; }

# "interface address" for every non-loopback IPv4 address. Addresses are used
# to connect and are never printed.
lan_addresses() {
  ifconfig 2>/dev/null | awk '
    /^[a-z0-9]+:/ { iface = $1; sub(/:$/, "", iface) }
    $1 == "inet" && $2 !~ /^127\./ { print iface, $2 }'
}

# A Minecraft status request (the server list ping) to 127.0.0.1:25565.
# Prints the "version" object of the answer, or nothing. Docker accepts a TCP
# connection even when nothing answers inside, so a plain connect proves little.
status_ping() {
  { printf '\x13\x00\xff\xff\xff\xff\x0f\x09127.0.0.1\x63\xdd\x01\x01\x00'; sleep 3; } |
    nc -w 5 127.0.0.1 "$GAME_PORT" 2>/dev/null | tr -d '\000' |
    grep -ao '"version":{[^}]*}' | head -n 1
}

# Names, types, modes, owners, sizes, times, and checksums under a folder.
snapshot() {
  [ -e "$1" ] || { printf 'missing\n'; return; }
  # The folder itself, also when it cannot be entered.
  /usr/bin/stat -f '%p|%u|%g|%m' "$1"
  (
    cd "$1" 2>/dev/null || exit 0
    find . -path ./.git -prune -o -exec /usr/bin/stat -f '%N|%HT|%p|%u|%g|%z|%m' {} + 2>/dev/null | sort
    find . -path ./.git -prune -o -type f -exec shasum {} + 2>/dev/null | sort
  )
}

# StartedAt of a container, in seconds since 1970.
started_epoch() {
  local s
  s=$(inspect "$1" '{{.State.StartedAt}}')
  s=${s%%.*}
  date -j -u -f '%Y-%m-%dT%H:%M:%S' "${s%Z}" +%s 2>/dev/null
}

boot_epoch() { sysctl -n kern.boottime 2>/dev/null | sed -n 's/^{ sec = \([0-9]*\).*/\1/p'; }

local_time() { date -r "$1" '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null; }

kill_tree() {
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
  kill "$1" 2>/dev/null
}

# --- Shared checks of a running server --------------------------------------

# check_network CONTAINER: only the game port, only on loopback.
check_network() {
  local bindings lan_open="" lan_count=0 iface address bad="" listen version tries=0

  bindings=$(port_bindings "$1")
  if [ "$bindings" = "$GAME_PORT/tcp 127.0.0.1:$GAME_PORT" ]; then
    pass "the container publishes only $GAME_PORT/tcp, on 127.0.0.1 (not $RCON_PORT)"
  else
    fail "unexpected port bindings (expected only $GAME_PORT/tcp on 127.0.0.1)"
    show "$(printf '%s' "$bindings" | awk '{ print $1 }')"
  fi

  version=""
  while [ "$tries" -lt 10 ]; do
    version=$(status_ping)
    [ -z "$version" ] || break
    tries=$((tries + 1))
    sleep 3
  done
  if [ -n "$version" ]; then
    pass "the server answers a status request on 127.0.0.1:$GAME_PORT"
    show "$version"
  else
    fail "no answer to a status request on 127.0.0.1:$GAME_PORT"
  fi

  listen=$(listeners "$GAME_PORT")
  bad=$(printf '%s\n' "$listen" | grep -v -e '^$' -e "^127\.0\.0\.1:$GAME_PORT\$" -e "^\[::1\]:$GAME_PORT\$")
  if [ -z "$listen" ]; then
    skip "lsof shows no listener on $GAME_PORT (it cannot see another user's processes)"
  elif [ -z "$bad" ]; then
    pass "the only listener on $GAME_PORT is on loopback"
  else
    fail "something listens on $GAME_PORT on an address that is not loopback"
  fi

  if port_in_use "$RCON_PORT"; then
    fail "something listens on $RCON_PORT on this Mac"
  else
    pass "nothing listens on $RCON_PORT"
  fi

  while read -r iface address; do
    [ -n "$address" ] || continue
    lan_count=$((lan_count + 1))
    nc -z -G 3 "$address" "$GAME_PORT" >/dev/null 2>&1 && lan_open="$lan_open $iface"
  done <<EOF
$(lan_addresses)
EOF
  if [ "$lan_count" -eq 0 ]; then
    skip "this Mac has no network address besides loopback: connect it to the network and run again"
  elif [ -z "$lan_open" ]; then
    pass "port $GAME_PORT refuses connections on the Mac's $lan_count other address(es)"
  else
    fail "port $GAME_PORT accepts connections on:$lan_open"
  fi
}

# The world was saved: "Saving worlds", then the end of the save. Paper 26.3
# ends with "All RegionFile I/O tasks to complete"; older versions also write
# "All dimensions are saved".
log_shows_save() {
  printf '%s\n' "$1" | awk '
    /Saving worlds/ { started = 1 }
    started && /All RegionFile I\/O tasks to complete|All dimensions are saved/ { saved = 1 }
    END { exit !saved }'
}

# The save check itself, on Paper 26.3 stop lines and on a save that was cut off.
check_save_matcher() {
  local cut full
  cut='[Server thread/INFO]: Stopping server
[Server thread/INFO]: Saving worlds
[Server thread/INFO]: Waiting for all RegionFile I/O tasks to complete...'
  full="$cut
[Server thread/INFO]: All RegionFile I/O tasks to complete"
  log_shows_save "$full"
  check $? "the save check accepts Paper 26.3's stop lines"
  ! log_shows_save "$cut"
  check $? "the save check rejects a save that did not finish"
}

check_no_rcon_variable() { # check_no_rcon_variable CONTAINER
  local names
  names=$(env_names "$1")
  if [ -z "$names" ]; then
    fail "the container settings could not be read"
  elif printf '%s\n' "$names" | grep -qE '^RCON_PASSWORD(_FILE)?$'; then
    fail "docker inspect lists an RCON password variable"
  else
    pass "docker inspect lists no RCON password variable"
  fi
}

# --- The temporary checkout --------------------------------------------------

combine() {
  local base
  base=$(git -C "$ROOT" rev-parse HEAD) || return 1
  printf '  base: %s (%s)\n' "$(git -C "$ROOT" rev-parse --short HEAD)" \
    "$(git -C "$ROOT" branch --show-current)"
  [ -z "$(git -C "$ROOT" status --porcelain --untracked-files=no 2>/dev/null)" ] ||
    printf '  note: uncommitted changes in this checkout are not tested\n'
  mkdir -p "$WORK" &&
    git -C "$ROOT" archive -o "$T/combined.tar" "$base" &&
    tar -xf "$T/combined.tar" -C "$WORK" &&
    git -C "$WORK" init -q &&
    git -C "$WORK" add -A
}

# The .env of this checkout, or of the main checkout when this is a Git
# worktree without one (v0.0.3), so a worktree tests its own code.
operator_accepted_eula() {
  local f main
  main=$(CDPATH='' cd "$(git -C "$ROOT" rev-parse --git-common-dir 2>/dev/null)/.." >/dev/null 2>&1 && pwd -P)
  for f in "$REAL_ENV" "$ROOT/.env" "${main:-$ROOT}/.env"; do
    [ -f "$f" ] || continue
    sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -n 1 | tr -d '\r' | grep -qix 'true'
    return
  done
  return 1
}

# Writes the test project name over any mention of the real one in a copied file.
rename_in_copy() {
  [ -f "$WORK/$1" ] || return 0
  sed "s/$REAL_PROJECT/$TEST_PROJECT/g" "$WORK/$1" >"$T/renamed" && cat "$T/renamed" >"$WORK/$1"
}

# A throwaway .env and the test project name. The EULA value is the operator's:
# TRUE only if it is TRUE in the .env of this checkout.
prepare_checkout() {
  local eula=FALSE
  operator_accepted_eula && eula=TRUE
  sed "s/^name: .*/name: $TEST_PROJECT/" "$WORK/compose.yaml" >"$T/compose.yaml" &&
    cp "$T/compose.yaml" "$WORK/compose.yaml" &&
    rename_in_copy Makefile &&
    rename_in_copy scripts/server.sh &&
    (
      umask 077
      sed -e "s|^MC_DATA_DIR=.*|MC_DATA_DIR=./runtime/$DATA_NAME|" \
        -e 's|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=./runtime/backups|' \
        -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=2G|' \
        -e 's|^DOCKER_VM_MEMORY=.*|DOCKER_VM_MEMORY=4G|' \
        -e "s|^MINECRAFT_EULA=.*|MINECRAFT_EULA=$eula|" \
        "$WORK/.env.example" >"$SETTINGS/.env"
    ) &&
    cp -p "$SETTINGS/.env" "$T/env.good" &&
    cp "$WORK/compose.minecraft.yaml" "$T/compose.minecraft.good" &&
    mkdir -p "$WORK/runtime/backups"
}

# The copy must never act on your real server: its resolved project name is the
# test one, and no script or Makefile line names the real project.
copy_is_isolated() {
  local name literal
  name=$(cd "$WORK" && docker compose --env-file "$SETTINGS/.env" config 2>/dev/null | sed -n 's/^name: //p')
  literal=$(cat "$WORK/Makefile" "$WORK/scripts/server.sh" 2>/dev/null |
    grep -v '^[[:space:]]*#' | grep -F "$REAL_PROJECT")
  [ "$name" = "$TEST_PROJECT" ] && [ -z "$literal" ]
}

set_role() { sed -i '' "s/^| Mac role |.*/| Mac role | $1 |/" "$SETTINGS/site-profile.md"; }

has_lifecycle() {
  local target
  [ -f "$WORK/scripts/server.sh" ] || return 1
  for target in up stop logs inspect data-init; do
    grep -qE "^$target:" "$WORK/Makefile" || return 1
  done
}

# --- Release checks without a server ----------------------------------------

check_ignored_files() {
  local path source bad=0
  for path in .env .env.bak .env.local config/site-profile.md tmp/test-results/example.txt \
    runtime/data/example runtime/data/.rcon-cli.env; do
    source=$(git -C "$ROOT" check-ignore -v --no-index "$path" 2>/dev/null)
    case "$source" in
      .gitignore:*) ;;
      *) note "NOT ignored by .gitignore: $path"; bad=1 ;;
    esac
  done
  check "$bad" "local settings, results, and world data are ignored by .gitignore (AT-13)" \
    "some local files are not ignored"
  [ -z "$(git -C "$ROOT" ls-files -- .env config/site-profile.md tmp runtime)" ]
  check $? "none of them is tracked" "a local file is tracked by Git"
}

check_image() {
  local image=$1 java_major=$2
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    skip "the pinned image is not on this Mac, and this script does not download it"
    note "To download it: docker pull --platform linux/arm64 $image"
    return 1
  fi
  run "docker image inspect (platform)" docker image inspect "$image" --format '{{.Os}}/{{.Architecture}}'
  [ "$OUT" = "linux/arm64" ]
  check $? "image is linux/arm64" "image platform is not linux/arm64"
  run "java -version in a throwaway container (no network)" \
    docker run --rm --pull never --network none --entrypoint java "$image" -version
  [ "$RC" -eq 0 ] && has_re "version \"${java_major}[.\"]"
  check $? "image has Java $java_major" "Java $java_major was not confirmed"
}

ac_value() { # ac_value KEY: from "pmset -g custom", AC Power section
  pmset -g custom 2>/dev/null | awk -v key="$1" '
    /^[^ \t].*:[ \t]*$/ { ac = ($0 ~ /^AC Power:/); next }
    ac && $1 == key { print $2; exit }'
}

preflight_line() { # preflight_line EXPECTED-SEVERITY TEXT: checks one report line
  printf '%s\n' "$OUT" | grep -qE "^  ($1)  $2"
}

check_power_report() {
  local sleep_value restart_value role bad_sleep bad_restart want_sleep want_restart
  sleep_value=$(ac_value sleep)
  restart_value=$(ac_value autorestart)
  note "pmset on AC power: sleep=${sleep_value:-unknown} autorestart=${restart_value:-not reported}"
  for role in development host; do
    bad_sleep=WARN
    bad_restart=WARN
    [ "$role" = "development" ] || { bad_sleep=FAIL; bad_restart=FAIL; }
    case "$sleep_value" in
      0) want_sleep=PASS ;;
      '') want_sleep=WARN ;;
      *) want_sleep=$bad_sleep ;;
    esac
    if [ "$restart_value" = "1" ]; then want_restart=PASS; else want_restart=$bad_restart; fi
    set_role "$role"
    run "make preflight, profile role $role" in_work preflight
    preflight_line "$want_sleep" "Sleep on AC power"
    check $? "$role Mac: sleep is reported as $want_sleep"
    preflight_line "$want_restart" "Restart after power failure"
    check $? "$role Mac: restart after power failure is reported as $want_restart"
    if [ "$role" = "development" ]; then
      preflight_line "PASS|WARN" "Docker Desktop start at sign-in"
    else
      preflight_line "PASS|WARN|FAIL" "Docker Desktop start at sign-in" &&
        ! preflight_line "WARN" "Docker Desktop start at sign-in: off"
    fi
    check $? "$role Mac: Docker Desktop start at sign-in is reported for the role"
  done
  set_role development
}

# host-power with a stand-in "sudo" first in PATH, so nothing can change even
# if the script under test is wrong.
check_host_power() {
  local before after
  mkdir -p "$T/stub"
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>"%s"\nexit 1\n' "$T/sudo-calls" >"$T/stub/sudo"
  chmod +x "$T/stub/sudo"
  : >"$T/sudo-calls"
  before="$(ac_value sleep)/$(ac_value autorestart)"

  set_role development
  run "make host-power, development Mac" env PATH="$T/stub:$PATH" make --no-print-directory -C "$WORK" host-power
  [ "$RC" -ne 0 ] && has "development Mac"
  check $? "refused on a development Mac" "host-power did not refuse on a development Mac"

  set_role host
  run "make host-power DRY_RUN=1, profile role host" \
    env PATH="$T/stub:$PATH" make --no-print-directory -C "$WORK" host-power DRY_RUN=1
  [ "$RC" -eq 0 ] && has_re "Dry run|Nothing to change"
  check $? "dry run shows the change" "the dry run failed"
  set_role development

  after="$(ac_value sleep)/$(ac_value autorestart)"
  [ ! -s "$T/sudo-calls" ] && [ "$before" = "$after" ]
  check $? "no sudo command ran and the power settings are unchanged"
}

# --- Data folder rules (decision 2), no server needed -----------------------

data_state() { # data_state missing|empty|foreign|unreadable
  [ ! -d "$DATA" ] || chmod u+rwx "$DATA"
  rm -rf "$DATA"
  case "$1" in
    empty) mkdir -p "$DATA" ;;
    foreign) mkdir -p "$DATA" && printf 'not a world\n' >"$DATA/holiday-notes.txt" ;;
    unreadable) mkdir -p "$DATA" && chmod 000 "$DATA" ;;
  esac
}

# A command that must refuse, name the data folder, and leave it as it was.
expect_data_refusal() { # expect_data_refusal TARGET STATE DESCRIPTION
  local before after
  data_state "$2"
  before=$(snapshot "$DATA")
  run "make $1, $3" env UP_TIMEOUT=180 make --no-print-directory -C "$WORK" "$1"
  after=$(snapshot "$DATA")
  [ "$RC" -ne 0 ] && has "$DATA_NAME"
  check $? "make $1 refuses $3 and names it" "make $1 did not refuse $3, or did not name the folder"
  [ "$before" = "$after" ]
  check $? "the folder is unchanged" "make $1 changed the data folder ($3)"
  [ -z "$(running_test_containers)" ]
  check $? "no server is running" "a server is running after the refusal"
  remove_test_containers
}

# inspect is read-only: no file changes and no container appears or starts.
expect_inspect_readonly() { # expect_inspect_readonly DESCRIPTION
  local files_before files_after boxes_before boxes_after
  files_before=$(snapshot "$WORK")
  boxes_before=$(all_test_containers)
  run "make inspect, $1" in_work inspect
  files_after=$(snapshot "$WORK")
  boxes_after=$(all_test_containers)
  [ -n "$OUT" ] && has "$DATA_NAME"
  check $? "make inspect reports on the data folder ($1)" "make inspect did not name the data folder ($1)"
  [ "$files_before" = "$files_after" ] && [ "$boxes_before" = "$boxes_after" ]
  check $? "no file or container changed" "make inspect changed files or containers ($1)"
}

check_data_rules() {
  # The rules for the data folder come after the world record (ADR-014).
  if ! test_record "$WORK" active; then
    fail "the test world record could not be written"
    return
  fi
  data_state missing
  expect_inspect_readonly "folder missing"
  expect_data_refusal up missing "a missing folder"
  [ ! -e "$DATA" ]
  check $? "the missing folder was not created" "the missing folder was created"
  data_state empty
  expect_inspect_readonly "empty folder"
  expect_data_refusal up empty "a folder without a world"
  data_state foreign
  expect_inspect_readonly "folder with other files and no world"
  expect_data_refusal up foreign "a folder with other files and no world"
  expect_data_refusal data-init foreign "a non-empty folder without a world"
  expect_data_refusal up unreadable "an unreadable folder"
  data_state missing
  rm -f "${SETTINGS:?}/world-state"
}

# --- Checks that boot a server ----------------------------------------------

BASELINE_UP=0

boot_blocker() { # prints why no server may be booted, or nothing
  local image=$1
  if ! operator_accepted_eula; then
    printf 'the Minecraft EULA is not accepted: set MINECRAFT_EULA=TRUE in .env yourself'
  elif ! docker image inspect "$image" >/dev/null 2>&1; then
    printf 'the pinned image is not on this Mac'
  elif [ -n "$(containers_of "$REAL_PROJECT")" ]; then
    printf 'your server is running: stop it (make stop), then run this again'
  elif port_in_use "$GAME_PORT" || port_in_use "$RCON_PORT"; then
    printf 'port %s or %s is already in use on this Mac' "$GAME_PORT" "$RCON_PORT"
  fi
}

container_log() { # container_log CONTAINER [since]
  docker logs ${2:+--since "$2"} "$1" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | tr -d '\r'
}

check_data_init() {
  local id before after
  data_state missing
  run "make data-init, folder missing (first boot, this can take several minutes)" first_world
  [ "$RC" -eq 0 ] && [ -f "$DATA/world/level.dat" ]
  if [ $? -ne 0 ]; then
    fail "make data-init did not create a saved world (exit $RC)"
    return 1
  fi
  pass "make data-init created a saved world (world/level.dat)"
  [ -z "$(running_test_containers)" ]
  check $? "the server is stopped afterwards" "the server is still running after make data-init"
  id=$(all_test_containers | head -n 1)
  if [ -n "$id" ]; then
    log_shows_save "$(container_log "$id")"
    check $? "the log shows the world was saved" "no world-save line in the data-init log"
  else
    note "make data-init removed its container, so its log was not checked here."
  fi

  before=$(snapshot "$DATA")
  run "make data-init, world already present" in_work data-init
  after=$(snapshot "$DATA")
  [ "$RC" -eq 0 ] && [ "$before" = "$after" ] && [ -z "$(running_test_containers)" ]
  check $? "a repeat run leaves the existing world unchanged and starts nothing" \
    "a repeat run of make data-init changed the world, started a server, or failed"
  expect_inspect_readonly "saved world, server stopped"
}

check_versions_in_log() { # check_versions_in_log LOG JAVA MINECRAFT BUILD
  local re=${3//./\\.} lines
  lines=$(printf '%s\n' "$1" | grep -E 'Running Java|Loading Paper')
  show "$lines"
  printf '%s\n' "$lines" | grep -qE "Running Java $2([^0-9]|\$)"
  check $? "the startup log shows Java $2"
  printf '%s\n' "$lines" | grep -qE "Loading Paper $re-$4([^0-9]|\$)"
  check $? "the startup log shows Paper $3 build $4"
  printf '%s\n' "$lines" | grep -qE "for Minecraft $re([^0-9.]|\$)"
  check $? "the startup log shows Minecraft $3"
}

check_logs_target() {
  local pid
  in_work logs </dev/null >"$T/logs.out" 2>&1 &
  pid=$!
  sleep 8
  if kill -0 "$pid" 2>/dev/null; then
    kill_tree "$pid"
    wait "$pid" 2>/dev/null
    grep -qF "Done (" "$T/logs.out"
    check $? "make logs follows the server log" "make logs showed no server log"
  else
    wait "$pid" 2>/dev/null
    fail "make logs ended by itself instead of following the log"
    show "$(tail -n 5 "$T/logs.out")"
  fi
}

# Decision 1, and the record 0.0.3 backups need (3.3): where the password is.
check_rcon_password() { # check_rcon_password CONTAINER
  local files unexpected
  check_no_rcon_variable "$1"
  (umask 077; sed -n 's/^rcon\.password=//p' "$DATA/server.properties" | tr -d '\r' >"$SECRET")
  if ! grep -qE '.{8,}' "$SECRET"; then
    : >"$SECRET"
    fail "no generated RCON password found in server.properties"
    return
  fi
  pass "the image generated an RCON password"
  ! docker inspect "$1" 2>/dev/null | grep -qF -f "$SECRET"
  check $? "the password appears nowhere in docker inspect"
  ! docker logs "$1" 2>&1 | grep -qF -f "$SECRET"
  check $? "the password appears nowhere in the container log"
  files=$(cd "$DATA" && grep -rlF -f "$SECRET" . 2>/dev/null | sed 's|^\./||' | sort)
  note "Files in the data folder that hold the password:"
  show "$files"
  unexpected=$(printf '%s\n' "$files" | grep -vxE '\.rcon-cli\.env|\.rcon-cli\.yaml|server\.properties')
  [ -z "$unexpected" ]
  check $? "only the three known files hold it" "the password is in a file not known for 0.0.3 backups"
}

check_up_and_stop() { # check_up_and_stop JAVA MINECRAFT BUILD
  local id started log stop_time saved_at ready
  run "make up (waits until healthy)" in_work up
  id=$(running_test_containers | head -n 1)
  if [ "$RC" -ne 0 ] || [ -z "$id" ]; then
    fail "make up did not start the server (exit $RC)"
    [ -z "$id" ] || show "$(container_log "$id" | tail -n 30)"
    return
  fi
  pass "make up started the saved world"
  BASELINE_UP=1
  ready=$(printf '%s\n' "$OUT" | grep '^ready:' | head -n 1)
  printf '%s' "$ready" | grep -qE "Java $1([^0-9]|\$)" &&
    printf '%s' "$ready" | grep -qE "Minecraft ${2//./\\.}([^0-9.]|\$)" &&
    printf '%s' "$ready" | grep -qE "Paper (build |${2//./\\.}-)?$3([^0-9]|\$)"
  check $? "the ready line names Java $1, Minecraft $2, and Paper build $3" \
    "no 'ready:' line naming Java $1, Minecraft $2, and Paper build $3"
  [ "$(inspect "$id" '{{.State.Health.Status}}')" = "healthy" ]
  check $? "the container is healthy"
  [ "$(inspect "$id" '{{.HostConfig.RestartPolicy.Name}}')" = "unless-stopped" ]
  check $? "restart policy is unless-stopped (ADR-006)"

  started=$(inspect "$id" '{{.State.StartedAt}}')
  log=$(container_log "$id" "$started")
  check_versions_in_log "$log" "$1" "$2" "$3"
  check_network "$id"
  check_rcon_password "$id"
  check_logs_target

  run "make inspect, server running" in_work inspect
  [ "$(running_test_containers | head -n 1)" = "$id" ] &&
    [ "$(inspect "$id" '{{.State.StartedAt}}')" = "$started" ]
  check $? "make inspect left the running server alone" "the server changed during make inspect"
  has "127.0.0.1"
  check $? "make inspect reports the server address" "make inspect did not report the address"

  # AT-03
  stop_time=$(date +%s)
  run "make stop" in_work stop
  check "$RC" "make stop reports success (AT-03)" "make stop failed (exit $RC)"
  [ -z "$(running_test_containers)" ]
  check $? "no server is running"
  if [ -z "$(inspect "$id" '{{.Id}}')" ]; then
    fail "make stop removed the container, so the shutdown log is gone"
    return
  fi
  [ "$(inspect "$id" '{{.State.ExitCode}}')" = "0" ]
  check $? "the container exited with code 0 (not killed)"
  log=$(container_log "$id" "$started")
  show "$(printf '%s\n' "$log" |
    grep -E 'Stopping (the )?server|Saving worlds|All RegionFile I/O tasks to complete|All dimensions are saved')"
  printf '%s\n' "$log" | grep -qE 'Stopping (the )?server' && log_shows_save "$log"
  check $? "the log shows the world save and a clean shutdown (AT-03)" \
    "the shutdown or world-save lines are missing (AT-03)"
  saved_at=$(/usr/bin/stat -f '%m' "$DATA/world/level.dat" 2>/dev/null || echo 0)
  [ "$saved_at" -ge $((stop_time - 5)) ]
  check $? "level.dat was written by this stop"
}

# The start gate must refuse: nothing runs, the reason is named, and the world
# is not touched.
expect_gate_refusal() { # expect_gate_refusal DESCRIPTION REASON-REGEX [VAR=VALUE...]
  local what=$1 reason=$2 before after
  shift 2
  remove_test_containers
  before=$(snapshot "$DATA")
  run "make up, $what" env UP_TIMEOUT=180 "$@" make --no-print-directory -C "$WORK" up
  after=$(snapshot "$DATA")
  [ "$RC" -ne 0 ] && printf '%s\n' "$OUT" | grep -v '^  PASS' | grep -qiE -- "$reason"
  check $? "refused with $what, and says why" "not refused for $what (exit $RC)"
  [ -z "$(running_test_containers)" ] && ! port_in_use "$RCON_PORT"
  check $? "no server is running and $RCON_PORT is closed" "a server is running after $what"
  [ "$before" = "$after" ]
  check $? "the world is untouched" "the world changed although the start should be refused ($what)"
}

restore_copy() {
  rm -f "$WORK/compose.override.yaml" "$WORK/docker-compose.override.yml"
  cp -p "$T/env.good" "$SETTINGS/.env"
  cp "$T/compose.minecraft.good" "$WORK/compose.minecraft.yaml"
}

check_start_gate() {
  # Extra ports are published on loopback only, so a gate that failed to refuse
  # would still expose nothing to the network.
  printf 'services:\n  minecraft:\n    ports:\n      - "127.0.0.1:%s:%s"\n' \
    "$RCON_PORT" "$RCON_PORT" >"$WORK/compose.override.yaml"
  expect_gate_refusal "a compose.override.yaml that publishes $RCON_PORT" "override"
  restore_copy
  printf 'services: {}\n' >"$WORK/docker-compose.override.yml"
  expect_gate_refusal "a docker-compose.override.yml next to compose.yaml" "docker-compose|override"
  restore_copy
  expect_gate_refusal "COMPOSE_FILE set" "COMPOSE_FILE" COMPOSE_FILE=compose.yaml
  expect_gate_refusal "COMPOSE_ENV_FILES set" "COMPOSE_ENV_FILES" COMPOSE_ENV_FILES=.env
  expect_gate_refusal "COMPOSE_PROJECT_NAME set" "COMPOSE_PROJECT_NAME" \
    COMPOSE_PROJECT_NAME="$TEST_PROJECT-other"
  printf 'PAPER_BUILD=1\n' >>"$SETTINGS/.env"
  expect_gate_refusal "a version pin overridden in .env" "PAPER_BUILD"
  restore_copy
  expect_gate_refusal "a version pin overridden in the shell" "PAPER_BUILD" PAPER_BUILD=1

  # No override file or variable: the checks of the resolved configuration and
  # of the created container must catch these three.
  awk -v p="$RCON_PORT" '{ print }
    $0 == "    ports:" { print "      - \"127.0.0.1:" p ":" p "\"" }' \
    "$T/compose.minecraft.good" >"$WORK/compose.minecraft.yaml"
  expect_gate_refusal "an extra port in the Compose file" "$RCON_PORT|exactly one port"
  [ -z "$(all_test_containers)" ]
  check $? "the refused container was removed"
  restore_copy
  # Still one port, so only the created container shows that it is wrong.
  sed "s/published: \"$GAME_PORT\"/published: \"$RCON_PORT\"/" "$T/compose.minecraft.good" >"$WORK/compose.minecraft.yaml"
  expect_gate_refusal "the game port published as $RCON_PORT" "$RCON_PORT"
  [ -z "$(all_test_containers)" ]
  check $? "the refused container was removed"
  restore_copy
  sed 's/^\( *PAPER_BUILD:\) .*/\1 "1"/' "$T/compose.minecraft.good" >"$WORK/compose.minecraft.yaml"
  expect_gate_refusal "a different Paper build in the Compose file" "PAPER_BUILD|Paper build"
  [ -z "$(all_test_containers)" ]
  check $? "the refused container was removed"
  restore_copy
  remove_test_containers
}

# --- Modes -------------------------------------------------------------------

require_tools() {
  local tool missing=""
  for tool in git make docker nc lsof shasum ifconfig pmset sysctl; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
  done
  if [ -n "$missing" ]; then
    fail "missing tools:$missing"
    return 1
  fi
  pass "required tools found"
}

release_checks() {
  local image java_major mc_version build real_before real_after blocker leftovers docker_ok=0

  step "Tools and Docker engine"
  require_tools || return
  run "docker info (server version and platform)" docker info --format '{{.ServerVersion}} {{.OSType}}/{{.Architecture}}'
  if [ "$RC" -eq 0 ]; then
    pass "Docker engine responds"
    docker_ok=1
  else
    fail "Docker engine is not responding: open Docker Desktop and run again"
    return
  fi
  real_before=$(real_containers)
  leftovers=$(docker ps -a --format '{{.Names}}' | grep '^mcms-test-')
  [ -z "$leftovers" ] || { note "Containers left by an earlier test run (docker rm -f NAME removes one):"; show "$leftovers"; }

  step "Copy the committed files into a temporary folder"
  if combine && prepare_checkout; then
    pass "temporary checkout ready"
  else
    fail "could not prepare the temporary checkout"
    return
  fi
  if copy_is_isolated; then
    pass "the copy uses the project name $TEST_PROJECT, never $REAL_PROJECT"
  else
    fail "the copy could act on your real server; nothing else was run"
    return
  fi

  step "The shutdown log check"
  check_save_matcher

  step "Local files are ignored by Git"
  check_ignored_files

  step "Automated tests (make test)"
  run "make test" in_work test
  check "$RC" "make test" "make test (exit $RC)"

  # Both make their own temporary copy of this checkout, with their own project
  # name, throwaway .env, and data folder, and never read your .env. They create
  # containers but never start a server. (In the copy above, the project name
  # is changed, which test-compose-runtime.sh would rightly reject.)
  step "Lifecycle and Compose tests (no server starts)"
  run "scripts/test-compose-runtime.sh" in_root ./scripts/test-compose-runtime.sh
  check "$RC" "scripts/test-compose-runtime.sh" "scripts/test-compose-runtime.sh (exit $RC)"
  run "scripts/test-lifecycle.sh" in_root ./scripts/test-lifecycle.sh
  # It exits 1 when it only skipped a check (for example while your server
  # runs): that is a SKIP here, not a failure.
  if [ "$RC" -ne 0 ] && has 'Result: INCOMPLETE' && has_re 'Summary: [0-9]+ passed, 0 failed'; then
    skip "scripts/test-lifecycle.sh: nothing failed, but a check was skipped (see above)"
  else
    check "$RC" "scripts/test-lifecycle.sh" "scripts/test-lifecycle.sh (exit $RC)"
  fi

  step "Pins and Compose configuration"
  run "make versions" in_work versions
  [ "$RC" -eq 0 ] && has "PAPER_BUILD="
  check $? "pins printed" "make versions (exit $RC)"
  run "make config" in_work config
  check "$RC" "make config (AT-01)" "make config (AT-01, exit $RC)"
  image=$(sed -n 's/^MINECRAFT_IMAGE=//p' "$WORK/config/versions.env")
  java_major=$(sed -n 's/^JAVA_MAJOR=//p' "$WORK/config/versions.env")
  mc_version=$(sed -n 's/^MINECRAFT_VERSION=//p' "$WORK/config/versions.env")
  build=$(sed -n 's/^PAPER_BUILD=//p' "$WORK/config/versions.env")

  step "Pinned image: ARM64 and Java $java_major"
  check_image "$image" "$java_major"

  step "Preflight reports power and start at sign-in for the Mac's role"
  run "make profile" in_work profile
  if [ "$RC" -eq 0 ] && [ -f "$SETTINGS/site-profile.md" ]; then
    check_power_report
    step "make host-power: refusal and dry run"
    check_host_power
  else
    fail "make profile (exit $RC); preflight role and host-power checks cannot run"
    return
  fi

  step "Data folder rules: make up, make data-init, make inspect"
  if has_lifecycle; then
    check_data_rules
  else
    skip "make up, data-init, stop, logs, and inspect do not exist yet (lifecycle branch)"
  fi

  blocker=""
  has_lifecycle || blocker="the lifecycle commands do not exist yet"
  [ -n "$blocker" ] || blocker=$(boot_blocker "$image")
  step "First boot, ready, listeners, RCON password, and clean stop"
  if [ -n "$blocker" ]; then
    skip "no server was booted: $blocker"
  else
    check_data_init && check_up_and_stop "$java_major" "$mc_version" "$build"
  fi

  step "The start gate refuses unsafe configurations"
  if [ -n "$blocker" ]; then
    skip "not run: $blocker"
  elif [ "$BASELINE_UP" -ne 1 ]; then
    skip "not run: make up did not work with a good configuration, so a refusal would prove nothing"
  else
    check_start_gate
  fi

  step "Your server and Docker were left as they were"
  remove_test_containers
  [ -z "$(all_test_containers)" ]
  check $? "no test container left behind"
  real_after=$(real_containers)
  [ "$docker_ok" -eq 1 ] && [ "$real_before" = "$real_after" ]
  check $? "containers of $REAL_PROJECT are unchanged" "containers of $REAL_PROJECT changed during the run"
}

real_container_id() { containers_of "$REAL_PROJECT" -a --filter label=com.docker.compose.service=minecraft | head -n 1; }

# Waits for something that comes up by itself after sign-in.
wait_for() { # wait_for SECONDS COMMAND...
  local limit=$1 waited=0
  shift
  while ! "$@" >/dev/null 2>&1; do
    [ "$waited" -lt "$limit" ] || return 1
    sleep 10
    waited=$((waited + 10))
  done
}

real_healthy() {
  local id
  id=$(real_container_id)
  [ -n "$id" ] && [ "$(inspect "$id" '{{.State.Running}} {{.State.Health.Status}}')" = "true healthy" ]
}

before_restart() {
  local id boot
  step "Your server is ready for the restart test"
  require_tools || return
  docker info >/dev/null 2>&1 || { fail "Docker engine is not responding"; return; }
  if ! real_healthy; then
    fail "your server is not running and healthy: run 'make up' first, then run this again"
    note "A server stopped with 'make stop' stays stopped after a restart."
    return
  fi
  pass "server is running and healthy"
  id=$(real_container_id)
  [ "$(inspect "$id" '{{.HostConfig.RestartPolicy.Name}}')" = "unless-stopped" ]
  check $? "restart policy is unless-stopped"
  boot=$(boot_epoch)
  if [ -n "$boot" ] && printf 'boot=%s\ncontainer=%s\n' "$boot" "$id" >"$MARKER"; then
    pass "recorded the current boot ($(local_time "$boot"))"
    note "Now restart the Mac, sign in, type nothing else for a few minutes, then run:"
    note "./scripts/test-v0.0.2.sh --after-restart"
  else
    fail "could not record the boot time"
  fi
}

after_restart() {
  local id boot started old_boot="" old_id=""
  step "The server came back by itself"
  require_tools || return
  wait_for 300 docker info || { fail "Docker engine is not responding 5 minutes after the check started"; return; }
  pass "Docker engine responds"
  if ! wait_for 300 real_healthy; then
    fail "your server is not running and healthy (this script starts nothing)"
    return
  fi
  pass "server is running and healthy"
  id=$(real_container_id)
  boot=$(boot_epoch)
  started=$(started_epoch "$id")
  note "Mac started:    $(local_time "$boot")"
  note "Server started: $(local_time "$started")"
  [ -n "$boot" ] && [ -n "$started" ] && [ "$started" -ge "$boot" ]
  check $? "the server started after the Mac did"
  if [ -r "$MARKER" ]; then
    old_boot=$(sed -n 's/^boot=//p' "$MARKER")
    old_id=$(sed -n 's/^container=//p' "$MARKER")
    [ -n "$old_boot" ] && [ -n "$boot" ] && [ "$boot" -gt "$old_boot" ]
    check $? "the Mac was restarted since --before-restart" "the Mac was not restarted since --before-restart"
    [ "$id" = "$old_id" ]
    check $? "it is the same container as before the restart" \
      "the container was replaced, so a command started the server"
  else
    skip "no --before-restart record, so this run cannot prove a restart happened"
  fi
  check_network "$id"
  check_no_rcon_variable "$id"
  note "Confirm yourself: you typed no command to start Docker Desktop or the server."
}

summary() {
  printf '\n=== Summary: %d passed, %d failed, %d skipped\n' "$PASSED" "$FAILED" "$SKIPPED"
  if [ "$FAILED" -ne 0 ]; then
    printf 'Result: FAIL\n'
  elif [ "$SKIPPED" -ne 0 ]; then
    printf 'Result: INCOMPLETE (a check was skipped, so this is not a pass)\n'
  else
    printf 'Result: PASS\n'
  fi
}

main() {
  printf 'v0.0.2 release checks (%s), %s\n' "$MODE" "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  case "$MODE" in
    release) release_checks ;;
    before-restart) before_restart ;;
    after-restart) after_restart ;;
  esac
  summary
}

# main runs in the pipeline's subshell, so its status travels through a file.
{
  main
  printf '%s\n' "$((FAILED + SKIPPED))" >"$T/not-passed"
} 2>&1 | tee "$RESULT"

status=0
[ "$(cat "$T/not-passed" 2>/dev/null)" = "0" ] || status=1
if [ -s "$SECRET" ] && grep -qF -f "$SECRET" "$RESULT"; then
  rm -f "$RESULT"
  echo "FAIL: the test server's RCON password appeared in the output; the results file was deleted." >&2
  exit 1
fi
printf '\nResults saved to %s\n' "$RESULT_REL"
exit "$status"
