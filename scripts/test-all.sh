#!/bin/bash
# Runs every test suite of the project and checks the real server settings.
#
# Usage:
#   scripts/test-all.sh                  settings + every suite (asks before
#                                        stopping a running server)
#   scripts/test-all.sh --stop-server    stop your server for the boot tests,
#                                        start it again at the end (no prompt)
#   scripts/test-all.sh --no-boot        no part that boots a test server; your
#                                        server can keep running
#   scripts/test-all.sh --only LIST      only these parts, comma separated
#   scripts/test-all.sh --list           show the parts and where each one runs
#
# Parts, in the order they run:
#   settings           your real .env, data and backup folders, ports, Compose
#                      configuration, preflight, and the running server
#   docs               scripts/test-docs.sh               (v0.0.3)
#   v0.0.1             scripts/test-preflight.sh          ("make test")
#   preflight-compose  scripts/test-preflight-compose.sh  (v0.0.3)
#   v0.0.2             scripts/test-v0.0.2.sh             (boots a test server;
#                      with --no-boot: test-compose-runtime.sh and test-lifecycle.sh).
#                      In a worktree it reads MINECRAFT_EULA=TRUE from the main
#                      checkout's .env and tests this checkout's code.
#   restore            scripts/test-restore.sh            (v0.0.3, boots)
#   backup             scripts/test-backup.sh             (v0.0.3, boots)
#   schedule           scripts/test-backup-schedule.sh    (v0.0.3; loads a test
#                      LaunchAgent for a moment, never your own schedule)
#
# Where a suite runs: from this checkout when it has the script, otherwise from
# the Git worktree of the branch that holds it (for example
# milestone/v0.0.3/restore) until that branch is merged. A suite found in
# neither place is SKIP.
#
# The settings part reads the .env of the main checkout (the one your server
# uses). It reads values only to judge them and never prints one: each line
# names the setting, not its value. It changes nothing.
#
# The boot tests (v0.0.2, restore, backup) need 127.0.0.1:25565 free, so they
# SKIP while your server runs. With your OK (the prompt, or --stop-server) this
# script runs "make stop" in the main checkout first and "make up" at the end,
# also when a suite fails or you press Ctrl-C. Your world is never touched: the
# suites use their own copies and project names.
#
# Results: each part prints PASS, FAIL, SKIP (or WARN for a setting worth a
# look), then a summary. Saved under tmp/test-results/: test-all-<time>.txt and
# one full log per suite in test-all-<time>/ (ignored by Git).
# Exit 0: nothing failed. Exit 1: something failed. Exit 2: usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

ALL_PARTS="settings docs v0.0.1 preflight-compose v0.0.2 restore backup schedule"
CONTAINER=minecraft-mac-server-minecraft-1

usage() {
  sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
}

STOP_SERVER=ask
BOOT=1
ONLY=""
LIST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --stop-server) STOP_SERVER=yes ;;
    --no-boot) BOOT=0 ;;
    --only)
      [ $# -ge 2 ] || { echo "error: --only needs a list, for example --only settings,docs" >&2; exit 2; }
      ONLY=$(printf '%s' "$2" | tr ',' ' ')
      shift
      ;;
    --only=*) ONLY=$(printf '%s' "${1#--only=}" | tr ',' ' ') ;;
    --list) LIST=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
if [ -n "$ONLY" ]; then
  for p in $ONLY; do
    case " $ALL_PARTS " in
      *" $p "*) ;;
      *) echo "error: unknown part '$p'. Parts: $ALL_PARTS" >&2; exit 2 ;;
    esac
  done
fi

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || {
  echo "error: cannot find the repository root" >&2
  exit 2
}
cd "$ROOT" || exit 2
# The main checkout: the first entry of "git worktree list". Its .env is the
# one the real server uses.
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT

STAMP=$(date '+%Y%m%d-%H%M%S')
OUT_DIR="$ROOT/tmp/test-results"
LOG_DIR="$OUT_DIR/test-all-$STAMP"
OUT="$OUT_DIR/test-all-$STAMP.txt"
mkdir -p "$LOG_DIR" || { echo "error: cannot create $LOG_DIR" >&2; exit 2; }
: >"$OUT"

say() { printf '%s\n' "$*" | tee -a "$OUT"; }
rel() {
  case "$1" in
    "$MAIN") printf 'main checkout' ;;
    "$MAIN"/*) printf '%s' "${1#"$MAIN"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

N_PASS=0 N_FAIL=0 N_SKIP=0 N_WARN=0
SUMMARY=""
add_summary() { SUMMARY="$SUMMARY$(printf '  %-5s %-18s %s' "$1" "$2" "$3")
"; }
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; }
fail() { N_FAIL=$((N_FAIL + 1)); say "  FAIL  $1"; }
skip() { N_SKIP=$((N_SKIP + 1)); say "  SKIP  $1"; }
warn() { N_WARN=$((N_WARN + 1)); say "  WARN  $1"; }
note() { say "        $1"; }

wanted() {
  [ -z "$ONLY" ] && return 0
  case " $ONLY " in *" $1 "*) return 0 ;; esac
  return 1
}

# find_suite SCRIPT BRANCH: prints the checkout that has scripts/SCRIPT, this
# one first, then the worktree of BRANCH.
find_suite() {
  local path="" branch line
  if [ -r "$ROOT/scripts/$1" ]; then
    printf '%s' "$ROOT"
    return 0
  fi
  [ -n "$2" ] || return 1
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path=${line#worktree } ;;
      "branch "*)
        branch=${line#branch refs/heads/}
        if [ "$branch" = "$2" ] && [ -r "$path/scripts/$1" ]; then
          printf '%s' "$path"
          return 0
        fi
        ;;
    esac
  done <<EOF
$(git worktree list --porcelain 2>/dev/null)
EOF
  return 1
}

docker_ok() { docker info >/dev/null 2>&1; }
server_running() {
  [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ]
}
port_busy() { nc -z -G 2 127.0.0.1 25565 >/dev/null 2>&1; }

# --- .env reading (parsed as text, never sourced, values never printed) -------

# Where the main checkout's code reads its settings: the settings folder, or
# the checkout itself while it is still on 0.0.3 or older.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 2
if [ -f "$MAIN/scripts/lib/settings.sh" ]; then
  ENV_FILE=$SETTINGS_ENV
  PROFILE_FILE=$SETTINGS_PROFILE
else
  ENV_FILE="$MAIN/.env"
  PROFILE_FILE="$MAIN/config/site-profile.md"
fi
# env_get KEY: sets ENV_VALUE to the last KEY= line and ENV_COUNT to how many.
env_get() {
  local line
  ENV_VALUE="" ENV_COUNT=0
  [ -r "$ENV_FILE" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in
      "$1="*) ENV_VALUE=${line#*=}; ENV_COUNT=$((ENV_COUNT + 1)) ;;
    esac
  done <"$ENV_FILE"
  case "$ENV_VALUE" in
    \"*\") ENV_VALUE=${ENV_VALUE#\"}; ENV_VALUE=${ENV_VALUE%\"} ;;
    \'*\') ENV_VALUE=${ENV_VALUE#\'}; ENV_VALUE=${ENV_VALUE%\'} ;;
  esac
}
abs_path() {
  case "$1" in
    ./*) printf '%s/%s' "$MAIN" "${1#./}" ;;
    /*) printf '%s' "$1" ;;
    *) printf '%s/%s' "$MAIN" "$1" ;;
  esac
}
pin() { sed -n "s/^$1=//p" "$MAIN/config/versions.env" 2>/dev/null | tail -1; }

# --- Part: settings ---------------------------------------------------------------

run_settings() {
  local start=$SECONDS f0=$N_FAIL s0=$N_SKIP w0=$N_WARN key mode lib out level msg extra
  local data="" backup="" bind="" role="" ports bad img_pin img_run arch kv
  say ""
  say "=== settings: your real configuration ($(rel "$MAIN"))"

  if [ ! -f "$ENV_FILE" ]; then
    fail ".env exists in $(settings_show "${ENV_FILE%/.env}") (run 'make settings', or 'make settings-migrate' for an older checkout)"
    add_summary FAIL settings "no .env"
    return
  fi
  pass ".env exists in $(settings_show "${ENV_FILE%/.env}")"

  mode=$(stat -f '%Lp' "$ENV_FILE" 2>/dev/null)
  case "$mode" in
    600 | 400) pass ".env is readable only by you (mode $mode)" ;;
    *) fail ".env mode is $mode, should be 600 (chmod 600)" ;;
  esac
  if [ "$ENV_FILE" != "$MAIN/.env" ]; then
    pass ".env is outside the repository"
  elif git -C "$MAIN" ls-files --error-unmatch .env >/dev/null 2>&1; then
    fail ".env is tracked by Git: remove it from Git now"
  elif git -C "$MAIN" check-ignore -q .env; then
    pass ".env is ignored by Git"
  else
    fail ".env is not ignored by Git"
  fi

  # Every setting documented in .env.example is set exactly once.
  for key in $(sed -n 's/^\([A-Z0-9_]*\)=.*/\1/p' "$ROOT/.env.example"); do
    env_get "$key"
    if [ "$ENV_COUNT" -eq 0 ]; then
      fail "$key is missing from .env (see .env.example)"
    elif [ "$ENV_COUNT" -gt 1 ]; then
      fail "$key is set $ENV_COUNT times in .env (keep one line)"
    elif [ -z "$ENV_VALUE" ]; then
      case "$key" in
        TAILSCALE_NAME) pass "$key is empty (fine until Tailscale access in 0.2.0)" ;;
        *) fail "$key is empty in .env" ;;
      esac
    else
      pass "$key is set"
    fi
  done
  if grep -q '^RCON_PASSWORD=' "$ENV_FILE"; then
    fail "RCON_PASSWORD is in .env: remove it, the password is generated inside the container"
  else
    pass "no RCON password in .env"
  fi
  for key in $(sed -n 's/^\([A-Z0-9_]*\)=.*/\1/p' "$MAIN/config/versions.env" 2>/dev/null); do
    if grep -Eq "^[[:space:]]*(export[[:space:]]+)?$key[[:space:]]*[=:]" "$ENV_FILE"; then
      fail "$key is set in .env and would override the pin in config/versions.env"
    fi
  done

  env_get MINECRAFT_EULA
  if [ "$ENV_VALUE" = TRUE ]; then
    pass "MINECRAFT_EULA is TRUE (the server and the boot tests can run)"
  else
    fail "MINECRAFT_EULA is not TRUE: the server will not start and the boot tests SKIP"
  fi

  env_get MC_BIND_ADDRESS
  bind=$ENV_VALUE
  case "$bind" in
    127.0.0.1 | "") pass "MC_BIND_ADDRESS is loopback (private until LAN access in 0.2.0)" ;;
    *) fail "MC_BIND_ADDRESS is not 127.0.0.1: before 0.2.0 the server must listen on loopback only" ;;
  esac

  env_get MC_HEAP_SIZE
  case "$ENV_VALUE" in
    [0-9]*[GgMm]) pass "MC_HEAP_SIZE has a valid size format" ;;
    "") ;;
    *) fail "MC_HEAP_SIZE should be a number with G or M, for example 4G" ;;
  esac
  env_get DOCKER_VM_MEMORY
  case "$ENV_VALUE" in
    [0-9]*[GgMm]) pass "DOCKER_VM_MEMORY has a valid size format" ;;
    "") ;;
    *) fail "DOCKER_VM_MEMORY should be a number with G or M, for example 8G" ;;
  esac

  env_get MC_DATA_DIR
  if [ -n "$ENV_VALUE" ]; then
    data=$(abs_path "$ENV_VALUE")
    if [ -d "$data" ]; then
      pass "MC_DATA_DIR folder exists"
      if [ -f "$data/world/level.dat" ]; then
        pass "MC_DATA_DIR holds a world (world/level.dat)"
      else
        warn "MC_DATA_DIR has no world/level.dat yet (normal before the first start)"
      fi
    else
      fail "MC_DATA_DIR folder does not exist (run make data-init)"
      data=""
    fi
  fi

  role=$(sed -n 's/^| Mac role | *\([a-z]*\) *|.*/\1/p' "$PROFILE_FILE" 2>/dev/null | head -1)
  if [ -n "$role" ]; then
    pass "site profile names the Mac role ($role)"
  else
    warn "site-profile.md has no Mac role (run make profile)"
  fi

  env_get MC_BACKUP_DIR
  backup=$ENV_VALUE
  lib=""
  for d in "$ROOT" "$(find_suite lib/backup-dest.sh milestone/v0.0.3/backup-core)" \
    "$(find_suite lib/backup-dest.sh milestone/v0.0.3/preflight-compose)"; do
    if [ -n "$d" ] && [ -r "$d/scripts/lib/backup-dest.sh" ]; then lib="$d/scripts/lib/backup-dest.sh"; break; fi
  done
  if [ -z "$backup" ]; then
    : # already reported as empty above
  elif [ -n "$lib" ]; then
    # The same checks "make backup" and preflight use (it writes and removes one
    # probe file in the folder). Its messages never contain the path.
    # shellcheck source=/dev/null
    out=$( . "$lib" && bdest_check "$backup" "$data" "$(cd "$MAIN" && pwd -P)" "${role:-unknown}" 2>/dev/null)
    while IFS="$(printf '\t')" read -r level msg extra; do
      case "$level" in
        PASS) pass "$msg" ;;
        WARN) warn "$msg" ;;
        FAIL) fail "$msg" ;;
        *) continue ;;
      esac
      [ -n "$extra" ] && note "$extra"
    done <<EOF
$out
EOF
    note "(backup folder checks from $(rel "${lib%/scripts/lib/backup-dest.sh}"))"
  else
    local bdir
    bdir=$(abs_path "$backup")
    if [ -d "$bdir" ] && [ -w "$bdir" ]; then
      pass "MC_BACKUP_DIR folder exists and is writable"
    else
      fail "MC_BACKUP_DIR folder is missing or not writable (make backup never creates it)"
    fi
  fi

  # Ports in the Compose files: only 25565 is published, RCON (25575) never.
  ports=$(grep -hv '^[[:space:]]*#' "$MAIN"/compose*.yaml | sed -n 's/^[[:space:]]*published:[[:space:]]*"\{0,1\}\([0-9]*\)"\{0,1\}.*/\1/p' | sort -u | tr '\n' ' ')
  bad=""
  for p in $ports; do [ "$p" = 25565 ] || bad="$bad $p"; done
  if [ -z "$ports" ]; then
    fail "no published port found in the Compose files"
  elif [ -n "$bad" ]; then
    fail "Compose publishes port(s)$bad besides 25565"
  else
    pass "Compose publishes only port 25565"
  fi
  if grep -v '^[[:space:]]*#' "$MAIN"/compose*.yaml | grep -q '25575'; then
    fail "RCON port 25575 appears in the Compose files"
  else
    pass "RCON port 25575 is not published"
  fi

  # Compose configuration and preflight, run in the main checkout. Neither
  # prints a secret ("make config" uses --quiet).
  if ! docker_ok; then
    skip "make config (Docker Desktop is not running)"
  elif out=$(cd "$MAIN" && make -s config 2>&1); then
    pass "make config: Compose configuration is valid"
  else
    fail "make config failed:"
    printf '%s\n' "$out" | sed 's/^/          /' | tee -a "$OUT"
  fi
  out=$(cd "$MAIN" && ./scripts/preflight.sh 2>&1)
  rc=$?
  printf '%s\n' "$out" >"$LOG_DIR/settings-preflight.log"
  if [ "$rc" -eq 0 ]; then
    pass "make preflight: no FAIL ($(printf '%s\n' "$out" | grep -c '^  WARN') warning(s))"
  else
    fail "make preflight reported a problem:"
    printf '%s\n' "$out" | grep '^  FAIL' | sed 's/^  /        /' | tee -a "$OUT"
  fi
  printf '%s\n' "$out" | grep '^  WARN' | sed 's/^  WARN  /        preflight warning: /' | tee -a "$OUT"

  # The running server.
  if ! docker_ok; then
    skip "running server checks (Docker Desktop is not running)"
  elif ! server_running; then
    skip "running server checks (your server is not running; make up to start it)"
  else
    pass "your server is running ($CONTAINER)"
    case "$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER" 2>/dev/null)" in
      healthy) pass "server health check is healthy" ;;
      starting) warn "server health check is still starting" ;;
      *) fail "server health check is not healthy" ;;
    esac
    out=$(docker port "$CONTAINER" 2>/dev/null)
    if printf '%s\n' "$out" | grep -q '25575'; then
      fail "the container publishes RCON port 25575 on the Mac"
    else
      pass "the container does not publish RCON port 25575"
    fi
    if [ -n "$out" ] && ! printf '%s\n' "$out" | grep -v '^25565/tcp -> 127\.0\.0\.1:25565$' | grep -q .; then
      pass "the container publishes only 25565, on 127.0.0.1"
    else
      fail "the container publishes something other than 127.0.0.1:25565"
    fi
    if lsof -nP -iTCP:25575 -sTCP:LISTEN >/dev/null 2>&1; then
      fail "something on the Mac listens on port 25575"
    else
      pass "nothing on the Mac listens on port 25575"
    fi
    img_pin=$(docker image inspect -f '{{.Id}}' "$(pin MINECRAFT_IMAGE)" 2>/dev/null)
    img_run=$(docker inspect -f '{{.Image}}' "$CONTAINER" 2>/dev/null)
    if [ -n "$img_pin" ] && [ "$img_pin" = "$img_run" ]; then
      pass "the server runs the pinned image"
    else
      fail "the server does not run the image pinned in config/versions.env"
    fi
    arch=$(docker image inspect -f '{{.Architecture}}' "$img_run" 2>/dev/null)
    if [ "$arch" = arm64 ]; then pass "the image is arm64 (Apple Silicon)"; else fail "the image architecture is ${arch:-unknown}, not arm64"; fi
    # Only these two variables are read from the container's environment.
    for kv in VERSION:MINECRAFT_VERSION PAPER_BUILD:PAPER_BUILD; do
      out=$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$CONTAINER" 2>/dev/null | sed -n "s/^${kv%%:*}=//p")
      if [ -n "$out" ] && [ "$out" = "$(pin "${kv#*:}")" ]; then
        pass "the server's ${kv#*:} matches the pin"
      else
        fail "the server's ${kv#*:} does not match the pin (recreate it with make up)"
      fi
    done
  fi

  if [ $N_FAIL -gt "$f0" ]; then
    add_summary FAIL settings "$((N_FAIL - f0)) setting check(s) failed ($((SECONDS - start))s)"
  elif [ $N_SKIP -gt "$s0" ]; then
    add_summary SKIP settings "nothing failed, $((N_SKIP - s0)) check(s) skipped ($((SECONDS - start))s)"
  else
    add_summary PASS settings "$((N_WARN - w0)) warning(s) ($((SECONDS - start))s)"
  fi
}

# --- Suites -------------------------------------------------------------------------

# run_suite PART SCRIPT BRANCH [ARGS...]
run_suite() {
  local part=$1 script=$2 branch=$3 dir log rc start result summary
  shift 3
  say ""
  dir=$(find_suite "$script" "$branch")
  [ -n "$dir" ] || {
    say "=== $part: scripts/$script"
    skip "$part: scripts/$script is not in this checkout${branch:+ or in a worktree of $branch}"
    add_summary SKIP "$part" "script not found"
    return
  }
  log="$LOG_DIR/$part-${script%.sh}.log"
  say "=== $part: scripts/$script $* (in $(rel "$dir"), $(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null) at $(git -C "$dir" rev-parse --short HEAD 2>/dev/null))"
  say "        running, full output in $(rel "$log") ..."
  start=$SECONDS
  (cd "$dir" && ./scripts/"$script" "$@") </dev/null >"$log" 2>&1
  rc=$?
  result=$(grep -E '^(=== )?Result:' "$log" | tail -1 | sed 's/^=== //')
  summary=$(grep -E 'Summary:' "$log" | tail -1 | sed 's/^=* *//; s/^Summary: //')
  # Show the failed and skipped checks of the suite, not every line.
  grep -E '^[[:space:]]*(FAIL|SKIP)[[:space:]]' "$log" | head -40 | sed 's/^[[:space:]]*/        /' | tee -a "$OUT"
  if [ "$rc" -eq 0 ]; then
    pass "$part: ${summary:-exit 0} ($((SECONDS - start))s)"
    add_summary PASS "$part" "${summary:-exit 0}"
  elif printf '%s' "$result" | grep -q INCOMPLETE; then
    skip "$part: nothing failed, but checks were skipped: ${summary:-} ($((SECONDS - start))s)"
    add_summary SKIP "$part" "${summary:-incomplete}"
  else
    fail "$part: exit $rc, ${summary:-see the log} ($((SECONDS - start))s)"
    add_summary FAIL "$part" "${summary:-exit $rc}"
  fi
}

# --- List ---------------------------------------------------------------------------

if [ "$LIST" -eq 1 ]; then
  for entry in "docs:test-docs.sh:milestone/v0.0.3/docs" "v0.0.1:test-preflight.sh:" \
    "preflight-compose:test-preflight-compose.sh:milestone/v0.0.3/preflight-compose" \
    "v0.0.2:test-v0.0.2.sh:" "restore:test-restore.sh:milestone/v0.0.3/restore" \
    "backup:test-backup.sh:milestone/v0.0.3/backup-core" \
    "schedule:test-backup-schedule.sh:milestone/v0.0.3/schedule"; do
    part=${entry%%:*}; rest=${entry#*:}; script=${rest%%:*}; branch=${rest#*:}
    if dir=$(find_suite "$script" "$branch"); then where=$(rel "$dir"); else where="NOT FOUND"; fi
    printf '  %-18s scripts/%-27s %s\n' "$part" "$script" "$where"
  done
  printf '  %-18s %-35s %s\n' settings "(.env, folders, ports, preflight)" "main checkout"
  rm -rf "$LOG_DIR" "$OUT"
  exit 0
fi

# --- Run ----------------------------------------------------------------------------

STOPPED_BY_US=0
restart_server() {
  [ "$STOPPED_BY_US" -eq 1 ] || return 0
  STOPPED_BY_US=0
  say ""
  say "=== Starting your server again (make up in the main checkout)"
  if (cd "$MAIN" && make -s up) >"$LOG_DIR/make-up.log" 2>&1; then
    pass "your server was started again"
  else
    fail "make up failed: see $(rel "$LOG_DIR/make-up.log"), then run make up yourself"
  fi
}
trap 'restart_server' EXIT
trap 'say ""; say "Interrupted."; exit 130' INT TERM

say "All tests: $(git rev-parse --abbrev-ref HEAD) at $(git rev-parse --short HEAD), $(date '+%Y-%m-%d %H:%M')"
say "Main checkout (settings, server): $(rel "$MAIN")"
[ "$BOOT" -eq 0 ] && say "Mode: --no-boot (no test server is booted)"
[ -n "$ONLY" ] && say "Only: $ONLY"

wanted settings && run_settings

# Boot tests need port 25565: stop the real server only with the operator's OK.
if [ "$BOOT" -eq 1 ] && { wanted v0.0.2 || wanted restore || wanted backup; } && docker_ok && server_running; then
  say ""
  say "=== Your server is running"
  say "        The boot tests (v0.0.2, restore, backup) need port 25565 and SKIP while it runs."
  answer=n
  if [ "$STOP_SERVER" = yes ]; then
    answer=y
  elif [ -t 0 ]; then
    printf '        Stop it now (make stop) and start it again at the end (make up)? [y/N] '
    read -r answer || answer=n
    printf 'answer: %s\n' "${answer:-n}" >>"$OUT"
  else
    say "        No terminal to ask: it keeps running. Use --stop-server to stop it for the run."
  fi
  case "$answer" in
    y | Y | yes | YES)
      if (cd "$MAIN" && make -s stop) >"$LOG_DIR/make-stop.log" 2>&1 && ! server_running; then
        STOPPED_BY_US=1
        pass "your server was stopped for the boot tests (it starts again at the end)"
      else
        fail "make stop failed: see $(rel "$LOG_DIR/make-stop.log"); the boot tests will SKIP"
      fi
      ;;
    *) note "Your server keeps running; the boot parts will SKIP." ;;
  esac
fi

wanted docs && run_suite docs test-docs.sh milestone/v0.0.3/docs
wanted v0.0.1 && run_suite v0.0.1 test-preflight.sh ""
wanted preflight-compose && run_suite preflight-compose test-preflight-compose.sh milestone/v0.0.3/preflight-compose
if wanted v0.0.2; then
  if [ "$BOOT" -eq 1 ]; then
    run_suite v0.0.2 test-v0.0.2.sh ""
  else
    run_suite v0.0.2 test-compose-runtime.sh ""
    run_suite v0.0.2 test-lifecycle.sh ""
  fi
fi
if [ "$BOOT" -eq 1 ]; then
  wanted restore && run_suite restore test-restore.sh milestone/v0.0.3/restore
  wanted backup && run_suite backup test-backup.sh milestone/v0.0.3/backup-core
else
  wanted restore && run_suite restore test-restore.sh milestone/v0.0.3/restore --no-boot
  wanted backup && run_suite backup test-backup.sh milestone/v0.0.3/backup-core --no-boot
fi

wanted schedule && run_suite schedule test-backup-schedule.sh milestone/v0.0.3/schedule

restart_server

say ""
say "=== Summary"
printf '%s' "$SUMMARY" | tee -a "$OUT"
say ""
say "Checks: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped, $N_WARN warnings"
if [ "$N_FAIL" -gt 0 ]; then
  say "Result: FAIL"
  rc=1
elif [ "$N_SKIP" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed, but something was skipped)"
  rc=0
else
  say "Result: PASS"
  rc=0
fi
say "Saved: $(rel "$OUT") (suite logs in $(rel "$LOG_DIR")/)"
exit "$rc"
