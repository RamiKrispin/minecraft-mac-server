#!/bin/bash
# Release checks for v0.0.3: save and recover.
#
# Usage:
#   scripts/test-v0.0.3.sh                  everything (asks before stopping a
#                                           running server)
#   scripts/test-v0.0.3.sh --stop-server    stop your server for the boot tests,
#                                           start it again at the end (no prompt)
#   scripts/test-v0.0.3.sh --no-boot        no test server is booted; the boot
#                                           checks are SKIP, so the result is
#                                           INCOMPLETE at best
#
# What it runs, in order:
#   1. Release files: VERSION, unchanged pins, Docker log rotation, the
#      commands of the release, no secret or world data tracked by Git, the
#      CHANGELOG entry, and shellcheck when it is installed.
#   2. AT-02 (persistent world): in a temporary copy with its own project name
#      and a disposable world, place a sign, stop, REMOVE the container, start
#      a new one with make up, and read the sign again.
#   2b. The rollback rehearsal (5.3), scripts/test-rollback.sh: a pre-upgrade
#      backup, a newer Paper build, and the rollback, in another temporary copy.
#   3. Every suite, through scripts/test-all.sh: your real settings, docs,
#      v0.0.1, preflight-compose, v0.0.2, restore, backup, and schedule.
#   4. Operator step of wave C, read-only: a real scheduled backup in the main
#      checkout's log (5.2).
#   5. The acceptance table: each acceptance test of the plan with PASS, FAIL,
#      or SKIP, from the checks above.
#
# Your world, your backup folder, and your schedule are never changed. The boot
# parts need 127.0.0.1:25565 free: with your OK (the prompt, or --stop-server)
# this script runs "make stop" in the main checkout first and "make up" at the
# end, also on a failure or Control-C. Only the line MINECRAFT_EULA=TRUE is read
# from your .env to allow the boot tests (scripts/test-all.sh reads the rest of
# its settings without printing a value).
#
# Results: printed and saved under tmp/test-results/v0.0.3-<time>.txt, with the
# suite logs of scripts/test-all.sh beside it (ignored by Git).
# Result: PASS (exit 0), FAIL (exit 1), or INCOMPLETE (exit 1): a release check
# that did not run has not passed. Exit 2: usage error.
# Must run on the stock macOS /bin/bash 3.2.

set -u
export LC_ALL=C

usage() { sed -n '3,10p' "$0" | sed 's/^# \{0,1\}//'; }

STOP_SERVER=ask
BOOT=1
while [ $# -gt 0 ]; do
  case "$1" in
    --stop-server) STOP_SERVER=yes ;;
    --no-boot) BOOT=0 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

ROOT=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd -P) || exit 2
cd "$ROOT" || exit 2
MAIN=$(git worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
[ -n "$MAIN" ] && [ -d "$MAIN" ] || MAIN=$ROOT
CONTAINER=minecraft-mac-server-minecraft-1
TEST_PROJECT="mcms-v003-$$"
SIGN_WORDS="v003 sign $$"
SCHEDULE_LABEL=local.minecraft-mac-server.backup

unset MC_BIND_ADDRESS MC_DATA_DIR MC_BACKUP_DIR MC_HEAP_SIZE DOCKER_VM_MEMORY \
  TAILSCALE_NAME RCON_PASSWORD MINECRAFT_EULA MINECRAFT_IMAGE MINECRAFT_VERSION \
  PAPER_BUILD JAVA_MAJOR LEVEL COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES \
  COMPOSE_PROFILES DRY_RUN UP_TIMEOUT LABEL BACKUP MAKEFLAGS MFLAGS

STAMP=$(date '+%Y%m%d-%H%M%S')
RESULT_REL="tmp/test-results/v0.0.3-$STAMP.txt"
RESULT="$ROOT/$RESULT_REL"
if ! git check-ignore -q "$RESULT_REL"; then
  echo "error: tmp/ is not ignored by Git, so no results file can be written." >&2
  exit 1
fi
mkdir -p "$ROOT/tmp/test-results" || exit 1
T=$(mktemp -d "$ROOT/tmp/v0.0.3-test.XXXXXX") || exit 1
# Your real settings file, looked up before this script switches to its own.
# shellcheck source=lib/settings.sh
. "$ROOT/scripts/lib/settings.sh" || exit 1
REAL_ENV=$SETTINGS_ENV
SETTINGS="$T/settings"         # the settings folder of the AT-02 copy, never yours
mkdir -p "$SETTINGS" || exit 1
OWN="$T/own.txt"         # this script's own check lines, for the acceptance table
: >"$RESULT"
: >"$OWN"

N_PASS=0 N_FAIL=0 N_SKIP=0
say() { printf '%s\n' "$*" | tee -a "$RESULT"; }
pass() { N_PASS=$((N_PASS + 1)); say "  PASS  $1"; printf 'PASS  %s\n' "$1" >>"$OWN"; }
fail() {
  N_FAIL=$((N_FAIL + 1))
  say "  FAIL  $1"
  printf 'FAIL  %s\n' "$1" >>"$OWN"
  [ -z "${2:-}" ] || say "        $2"
}
skip() {
  N_SKIP=$((N_SKIP + 1))
  say "  SKIP  $1"
  printf 'SKIP  %s\n' "$1" >>"$OWN"
  [ -z "${2:-}" ] || say "        $2"
}
note() { say "        $1"; }
check() { if [ "$1" -eq 0 ]; then pass "$2"; else fail "$2" "${3:-}"; fi; }
rel() {
  case "$1" in
    "$MAIN") printf 'main checkout' ;;
    "$MAIN"/*) printf '%s' "${1#"$MAIN"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

docker_ok() { docker info >/dev/null 2>&1; }
server_running() { [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ]; }
port_busy() { nc -z -G 2 127.0.0.1 25565 >/dev/null 2>&1; }

# The branch of a worktree that has FILE, for "not merged here yet".
branch_with() {
  local path="" line
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path=${line#worktree } ;;
      "branch "*)
        case "${line#branch refs/heads/}" in
          milestone/v0.0.3/*) [ -e "$path/$1" ] && grep -q "$2" "$path/$1" 2>/dev/null && { printf '%s' "${line#branch refs/heads/}"; return 0; } ;;
        esac
        ;;
    esac
  done <<EOF
$(git worktree list --porcelain 2>/dev/null)
EOF
  return 1
}

# --- Server stop and start (only with the operator's OK) --------------------------

STOPPED_BY_US=0
WORK=""
# Starts the real server again if this script stopped it. Returns 1 if make up
# failed.
restart_server() {
  [ "$STOPPED_BY_US" -eq 1 ] || return 0
  STOPPED_BY_US=0
  say ""
  say "=== Starting your server again (make up in the main checkout)"
  if (cd "$MAIN" && make -s up) >"$ROOT/tmp/test-results/v0.0.3-$STAMP-make-up.log" 2>&1; then
    say "  PASS  your server was started again"
  else
    say "  FAIL  make up failed: see tmp/test-results/v0.0.3-$STAMP-make-up.log, then run make up yourself"
    return 1
  fi
}
cleanup() {
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
  fi
  chmod -R u+w "${T:?}" 2>/dev/null
  rm -rf "${T:?}"
  restart_server
}
trap cleanup EXIT
trap 'say ""; say "Interrupted."; exit 130' INT TERM

say "v0.0.3 release checks: $(git rev-parse --abbrev-ref HEAD) at $(git rev-parse --short HEAD), $(date '+%Y-%m-%d %H:%M %Z')"
say "Uncommitted changes included: $(git status --porcelain | grep -vc '^??') tracked file(s)"
say "Main checkout (settings, server, schedule): $(rel "$MAIN")"
[ "$BOOT" -eq 1 ] || say "Mode: --no-boot (no test server is booted; the result cannot be PASS)"

# --- 1. Release files -------------------------------------------------------------

say ""
say "=== 1. Release files"
[ "$(head -1 VERSION 2>/dev/null | tr -d '\r')" = 0.0.3 ]
check $? "VERSION is 0.0.3"
if git cat-file -e main:config/versions.env 2>/dev/null; then
  git show main:config/versions.env | cmp -s - config/versions.env
  check $? "The version pins are unchanged from main (this release changes no pin)"
else
  skip "The version pins are unchanged from main" "no local branch main"
fi
grep -A4 '^[[:space:]]*logging:' compose.minecraft.yaml | grep -q 'driver: json-file' &&
  grep -A4 '^[[:space:]]*logging:' compose.minecraft.yaml | grep -q 'max-size: "10m"' &&
  grep -A4 '^[[:space:]]*logging:' compose.minecraft.yaml | grep -q 'max-file: "5"'
check $? "Docker log rotation: json-file, 10m, 5 files (ADR-010)"
for target in backup backups backup-verify restore-test restore backup-schedule backup-unschedule; do
  if grep -q "^$target:" Makefile; then
    pass "make $target exists"
  elif b=$(branch_with Makefile "^$target:"); then
    skip "make $target: on $b, not merged here yet"
  else
    fail "make $target is missing"
  fi
done
bad=$(git ls-files | grep -E '(^|/)\.env$|(^|/)\.env\.[^e]|\.pem$|(^|/)key\.[a-z]+$|^runtime/|^backups/|^data/|\.tar\.gz$|\.sha256$|(^|/)\.rcon-cli' )
[ -z "$bad" ]
check $? "Git tracks no .env, key, world, backup, or RCON file" "Tracked: $(printf '%s' "$bad" | tr '\n' ' ')"
if grep -Eq '^## \[?0\.0\.3' CHANGELOG.md 2>/dev/null; then
  pass "CHANGELOG.md has a 0.0.3 entry"
else
  skip "CHANGELOG.md has a 0.0.3 entry" "written in wave C (7.4)"
fi
if command -v shellcheck >/dev/null 2>&1; then
  out=$(shellcheck -x -S warning scripts/*.sh scripts/lib/*.sh 2>&1)
  check $? "shellcheck (warnings and errors) on scripts/" "$(printf '%s\n' "$out" | grep -c '^In ') finding(s); run shellcheck -x -S warning scripts/*.sh"
else
  skip "shellcheck" "not installed (brew install shellcheck)"
fi

# --- Stop the real server for the boot parts, with the operator's OK ----------------

EULA=FALSE
for f in "$REAL_ENV" "$ROOT/.env" "$MAIN/.env"; do
  if [ -f "$f" ]; then
    sed -n 's/^MINECRAFT_EULA=//p' "$f" | tail -1 | tr -d '\r' | grep -qix true && EULA=TRUE
    break
  fi
done
if [ "$BOOT" -eq 1 ] && docker_ok && server_running; then
  say ""
  say "=== Your server is running"
  say "        The boot tests need port 25565 and SKIP while it runs."
  answer=n
  if [ "$STOP_SERVER" = yes ]; then
    answer=y
  elif [ -t 0 ]; then
    printf '        Stop it now (make stop) and start it again at the end (make up)? [y/N] '
    read -r answer || answer=n
    printf 'answer: %s\n' "${answer:-n}" >>"$RESULT"
  else
    say "        No terminal to ask: it keeps running. Use --stop-server to stop it for the run."
  fi
  case "$answer" in
    y | Y | yes | YES)
      if (cd "$MAIN" && make -s stop) >"$T/make-stop.log" 2>&1 && ! server_running; then
        STOPPED_BY_US=1
        say "  ....  your server was stopped for the boot tests (it starts again at the end)"
      else
        fail "make stop failed; the boot tests will SKIP" "$(tail -3 "$T/make-stop.log" | tr '\n' ' ')"
      fi
      ;;
    *) note "Your server keeps running; the boot parts will SKIP." ;;
  esac
fi

# --- 2. AT-02: the world survives a new container ------------------------------------

say ""
say "=== 2. AT-02: the world survives removing and recreating the container"
why=""
if [ "$BOOT" -eq 0 ]; then
  why="--no-boot"
elif ! docker_ok; then
  why="Docker Desktop is not running"
elif [ "$EULA" != TRUE ]; then
  why="the Minecraft EULA is not accepted: set MINECRAFT_EULA=TRUE in .env yourself"
elif port_busy; then
  why="something listens on 127.0.0.1:25565 (your server?)"
elif ! docker image inspect "$(sed -n 's/^MINECRAFT_IMAGE=//p' config/versions.env)" >/dev/null 2>&1; then
  why="the pinned image is not present (nothing is pulled here)"
fi

OUT="" RC=0
mk() { OUT=$(cd "$WORK" && MC_CONFIG_DIR="$SETTINGS" make --no-print-directory "$@" 2>&1); RC=$?; }
expect() { # expect NAME WANT_RC PATTERN
  if [ "$RC" -eq "$2" ] && printf '%s\n' "$OUT" | grep -Eq -- "$3"; then
    pass "$1"
  else
    fail "$1" "exit $RC (wanted $2): $(printf '%s\n' "$OUT" | grep -E 'FAIL|error' | head -2 | tr '\n' ' ')"
  fi
}
cid() { docker ps -a -q --no-trunc --filter "label=com.docker.compose.project=$TEST_PROJECT" 2>/dev/null | head -1; }
rcon() {
  docker exec "$(cid)" rcon-cli "$@" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g' | tr -d '\r'
}
read_sign() {
  local i out=""
  rcon "forceload add 5 5" >/dev/null
  for i in 1 2 3 4 5 6 7 8 9 10; do
    out=$(rcon "data get block 5 200 5 front_text.messages")
    case "$out" in *"not loaded"* | '') sleep 2 ;; *) break ;; esac
  done
  printf '%s' "$out"
}

at02() {
  local c1 c2 out
  WORK="$T/repo"
  mkdir -p "$WORK/config" "$WORK/scripts/lib" "$WORK/runtime/backups" || return
  cp Makefile .env.example .gitignore VERSION compose.minecraft.yaml "$WORK/" &&
    cp config/versions.env "$WORK/config/" && cp scripts/*.sh "$WORK/scripts/" && cp scripts/lib/*.sh "$WORK/scripts/lib/" || {
    fail "AT-02: the temporary copy could not be made"
    return
  }
  sed "s/^name: .*/name: $TEST_PROJECT/" compose.yaml >"$WORK/compose.yaml"
  # Preflight has its own tests; here it always passes.
  printf '#!/bin/bash\necho "stand-in preflight"\n' >"$WORK/scripts/preflight.sh"
  chmod +x "$WORK/scripts/"*.sh
  sed -e 's|^MC_DATA_DIR=.*|MC_DATA_DIR=./runtime/data|' -e 's|^MC_BACKUP_DIR=.*|MC_BACKUP_DIR=./runtime/backups|' \
    -e 's|^MC_HEAP_SIZE=.*|MC_HEAP_SIZE=2G|' -e 's|^MINECRAFT_EULA=.*|MINECRAFT_EULA=TRUE|' .env.example >"$SETTINGS/.env"
  chmod 600 "$SETTINGS/.env"
  printf '| Mac role | development |\n' >"$SETTINGS/site-profile.md"
  grep -qx "name: $TEST_PROJECT" "$WORK/compose.yaml" || { fail "AT-02: the copy has its own project name"; return; }
  note "Temporary copy, project $TEST_PROJECT (a first boot downloads the server files)."

  # There is no record yet: the operator types that this is a new world.
  OUT=$(cd "$WORK" && printf 'new world\n' | MC_CONFIG_DIR="$SETTINGS" make --no-print-directory data-init 2>&1)
  RC=$?
  expect "AT-02: make a disposable world (make data-init)" 0 'data-init: done'
  [ "$RC" -eq 0 ] || return
  mk up
  expect "AT-02: start it (make up)" 0 '^ready:'
  [ "$RC" -eq 0 ] || return
  c1=$(cid)
  rcon "forceload add 5 5" >/dev/null
  sleep 3
  rcon "setblock 5 200 5 minecraft:oak_sign{front_text:{messages:[\"$SIGN_WORDS\",\"\",\"\",\"\"]}}" >/dev/null
  out=$(read_sign)
  printf '%s' "$out" | grep -qF "$SIGN_WORDS"
  check $? "AT-02: a sign is placed through RCON" "The server answered: $out"
  rcon "forceload remove 5 5" >/dev/null
  mk stop
  expect "AT-02, AT-03: make stop saves the world" 0 'stopped: the world was saved'
  (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" rm -f -s >/dev/null 2>&1)
  [ -z "$(cid)" ]
  check $? "AT-02: the container is removed"
  mk up
  expect "AT-02: make up creates a new container from the same data folder" 0 '^ready:'
  [ "$RC" -eq 0 ] || return
  c2=$(cid)
  [ -n "$c2" ] && [ "$c2" != "$c1" ]
  check $? "AT-02: it is a different container"
  out=$(read_sign)
  printf '%s' "$out" | grep -qF "$SIGN_WORDS"
  check $? "AT-02: the sign is still there" "The server answered: $out"
  mk stop
  expect "AT-02: the new container stops cleanly" 0 'stopped: the world was saved'
  (cd "$WORK" && docker compose --env-file "$SETTINGS/.env" down --remove-orphans >/dev/null 2>&1)
}
if [ -n "$why" ]; then
  skip "AT-02: the world survives removing and recreating the container" "$why"
else
  at02
fi

# --- 2b. Rollback rehearsal (5.3), while the port is still free ---------------------

say ""
say "=== 2b. Rollback rehearsal on a disposable copy (scripts/test-rollback.sh)"
if [ "$BOOT" -eq 0 ]; then
  skip "5.3: rollback rehearsal" "--no-boot"
elif [ ! -x scripts/test-rollback.sh ]; then
  skip "5.3: rollback rehearsal" "scripts/test-rollback.sh does not exist here"
else
  ./scripts/test-rollback.sh </dev/null >"$T/rollback.out" 2>&1
  rb=$?
  cp "$T/rollback.out" "$ROOT/tmp/test-results/v0.0.3-$STAMP-rollback.log"
  sed -n '/^=== Summary/,$p' "$T/rollback.out" | sed '/^=== Summary/d; /^Saved:/d; s/^/    /' | tee -a "$RESULT"
  case "$rb" in
    0) pass "5.3: rollback rehearsal (scripts/test-rollback.sh)" ;;
    3) skip "5.3: rollback rehearsal" "$(grep -A1 '  SKIP' "$T/rollback.out" | sed -n '2p' | sed 's/^ *//')" ;;
    *) fail "5.3: rollback rehearsal (scripts/test-rollback.sh)" "$(grep -E '^  FAIL' "$T/rollback.out" | head -2 | sed 's/^ *//' | tr '\n' ' ')" ;;
  esac
fi

# --- 3. Every suite ----------------------------------------------------------------

say ""
say "=== 3. Every suite (scripts/test-all.sh), several minutes"
ALL_ARGS=""
[ "$BOOT" -eq 1 ] || ALL_ARGS="--no-boot"
before=$(ls "$ROOT"/tmp/test-results/test-all-*.txt 2>/dev/null | wc -l | tr -d ' ')
# No terminal: test-all never asks; the server was stopped above if allowed.
# shellcheck disable=SC2086
./scripts/test-all.sh $ALL_ARGS </dev/null >"$T/test-all.out" 2>&1
ALL_RC=$?
ALL_TXT=$(ls -t "$ROOT"/tmp/test-results/test-all-*.txt 2>/dev/null | head -1)
ALL_DIR=${ALL_TXT%.txt}
if [ -z "$ALL_TXT" ] || [ "$(ls "$ROOT"/tmp/test-results/test-all-*.txt | wc -l | tr -d ' ')" -le "$before" ]; then
  fail "scripts/test-all.sh ran and saved its results" "$(tail -3 "$T/test-all.out" | tr '\n' ' ')"
  ALL_TXT=/dev/null ALL_DIR=/nonexistent
else
  sed -n '/^=== Summary/,$p' "$ALL_TXT" | sed '/^Saved:/d; s/^/    /' | tee -a "$RESULT"
fi

# The settings part checks your running server too. If this script stopped it,
# that check was skipped: start the server now and run the settings part again.
SET_TXT=$ALL_TXT
if [ "$STOPPED_BY_US" -eq 1 ]; then
  if restart_server; then
    pass "your server was started again after the boot tests"
    say ""
    say "=== 3b. Settings again, with your server running"
    before=$(ls "$ROOT"/tmp/test-results/test-all-*.txt 2>/dev/null | wc -l | tr -d ' ')
    ./scripts/test-all.sh --only settings </dev/null >"$T/settings.out" 2>&1
    if [ "$(ls "$ROOT"/tmp/test-results/test-all-*.txt | wc -l | tr -d ' ')" -gt "$before" ]; then
      SET_TXT=$(ls -t "$ROOT"/tmp/test-results/test-all-*.txt | head -1)
      sed -n '/^=== Summary/,/^Result:/p' "$SET_TXT" | sed '/^=== Summary/d; s/^/    /' | tee -a "$RESULT"
    else
      fail "the settings part ran again and saved its results" "$(tail -3 "$T/settings.out" | tr '\n' ' ')"
    fi
  else
    fail "your server was started again after the boot tests"
  fi
fi

# Every suite from the full run, and settings from the latest run of it.
part_states=$( { sed -n '/^=== Summary/,/^$/p' "$ALL_TXT" | grep -v ' settings ';
  sed -n '/^=== Summary/,/^$/p' "$SET_TXT" | grep ' settings '; } 2>/dev/null |
  sed -nE 's/^[[:space:]]*(PASS|FAIL|SKIP)[[:space:]].*/\1/p' | sort -u | tr '\n' ' ')
case "$part_states" in
  *FAIL*) fail "scripts/test-all.sh: something failed (exit $ALL_RC)" "see $(rel "$ALL_TXT") and $(rel "$ALL_DIR")/" ;;
  "PASS ") pass "scripts/test-all.sh: every part passed" ;;
  *) skip "scripts/test-all.sh: nothing failed, but parts were skipped" "see $(rel "$ALL_TXT")" ;;
esac

# --- 4. Operator steps of wave C (read-only) ------------------------------------------

say ""
say "=== 4. Operator step of wave C (read-only)"
plist="$HOME/Library/LaunchAgents/$SCHEDULE_LABEL.plist"
log="$MAIN/runtime/logs/backup.log"
if [ ! -f "$plist" ]; then
  skip "5.2: a real scheduled backup" "not installed: run make backup-schedule in the main checkout and keep the server running for 6 hours"
elif [ "$(plutil -extract ProgramArguments.1 raw -o - "$plist" 2>/dev/null)" != "$MAIN/scripts/backup-schedule.sh" ]; then
  fail "5.2: the installed schedule belongs to the main checkout" "it runs $(rel "$(plutil -extract ProgramArguments.1 raw -o - "$plist" 2>/dev/null)")"
elif ! grep -q '^scheduled backup: .* OK, ' "$log" 2>/dev/null; then
  skip "5.2: a real scheduled backup" "installed, but no OK line in runtime/logs/backup.log yet: keep the server running for 6 hours"
else
  pass "5.2: a real scheduled backup: $(grep '^scheduled backup: .* OK, ' "$log" | tail -1 | sed 's/^scheduled backup: //; s/ OK, .*//')"
fi

# --- 5. Acceptance table -------------------------------------------------------------

# A requirement is PART:TEXT. PART is a test-all part (its suite log), "settings"
# (test-all's settings lines), "all" (test-all's one line per suite), or "own"
# (this script). TEXT is part of a check line.
lines_of() {
  case "$1" in
    own) cat "$OWN" ;;
    settings) sed -n '/^=== settings/,/^=== /p' "$SET_TXT" 2>/dev/null ;;
    all) sed '/^=== Summary/,$d' "$ALL_TXT" 2>/dev/null ;;
    *) cat "$ALL_DIR/$1"-*.log 2>/dev/null ;;
  esac | grep -E '^[[:space:]]*(PASS|FAIL|SKIP)[[:space:]]' | sed 's/^[[:space:]]*//'
}
# at ID TITLE REQ...: prints the row and counts it.
AT_PASS=0 AT_FAIL=0 AT_SKIP=0
at() {
  local id=$1 title=$2 req part text found status=PASS missing=""
  shift 2
  for req in "$@"; do
    part=${req%%:*}
    text=${req#*:}
    found=$(lines_of "$part" | grep -F -- "$text")
    if printf '%s\n' "$found" | grep -q '^FAIL'; then
      status=FAIL
      missing="$missing; FAIL: $text"
    elif ! printf '%s\n' "$found" | grep -q '^PASS'; then
      [ "$status" = FAIL ] || status=SKIP
      missing="$missing; not run: $text ($part)"
    fi
  done
  say "$(printf '  %-5s %-11s %s' "$status" "$id" "$title")"
  [ -z "$missing" ] || say "                    ${missing#; }"
  case "$status" in
    PASS) AT_PASS=$((AT_PASS + 1)) ;;
    FAIL) AT_FAIL=$((AT_FAIL + 1)) ;;
    *) AT_SKIP=$((AT_SKIP + 1)) ;;
  esac
}

say ""
say "=== 5. Acceptance tests of v0.0.3 (ai/plans/v0.0.3-plan.md)"
at AT-01 "make config passes with MC_BACKUP_DIR set" \
  "settings:MC_BACKUP_DIR is set" "settings:make config: Compose configuration is valid"
at AT-02 "a sign survives removing and recreating the container" \
  "own:AT-02: the sign is still there" "own:AT-02: it is a different container"
at AT-03 "make stop ends with the save lines" \
  "own:AT-02, AT-03: make stop saves the world" "v0.0.2:the log shows the world save and a clean shutdown (AT-03)"
at AT-10 "a backup is listed, verified, has the pins, and holds no secret" \
  "backup:make backup works with the server stopped" "backup:The .sha256 file works with plain" \
  "backup:The manifest has the version pins, label, and role" "backup:make backups lists it with its checksum result" \
  "backup:No RCON files, EULA, Floodgate key, .env, server files, or old logs are in it" \
  "backup:The planted password and key appear nowhere in it" "backup:The real RCON password is nowhere in the archive"
at "AT-10 fail" "missing, unmounted, read-only, or full destination fails visibly" \
  "backup:A missing folder (and it is not created)" "backup:A drive that is not connected" \
  "backup:A drive mounted read-only is refused" "backup:A full disk is refused" \
  "backup:no unfinished archive is left, and the older backup stays" \
  "schedule:A failed run (read-only backup folder) exits nonzero, logs FAILED, and notifies"
at "AT-10 sched" "a scheduled run writes a verified backup" \
  "schedule:launchd loads the test LaunchAgent" "schedule:Run by launchd, it writes a verified backup" \
  "schedule:Skips when Docker is down, no container, stopped, or starting" "own:5.2: a real scheduled backup"
at Consistency "the server keeps running and saves again, also after a failure" \
  "backup:make backup works while the server runs" "backup:the server kept running, without a restart" \
  "backup:world saving is on afterwards" "backup:and world saving is on again" \
  "backup:Stopping the backup in the middle of the copy turns saving on again" \
  "backup:If the backup is killed outright, the timer in the container turns saving on again"
at Retention "48/14/8/6 kept; pre-upgrade, others' and other files untouched" \
  "backup:Exactly 48 recent, 14 daily, 8 weekly, and 6 monthly backups are left" \
  "backup:A pre-upgrade backup prunes nothing" \
  "backup:Pre-upgrade and named backups, another Mac's, links, folders, and other files stay"
at AT-11 "restore-test: separate server, no port, versions and sign match" \
  "restore:make restore-test loads the newest backup (AT-11)" "restore:restore-test: Publishes no port" \
  "restore:restore-test: Sees only the unpacked backup" "restore:restore-test: No port is open on this Mac" \
  "restore:restore-test: Running versions match the manifest" "restore:restore-test: Sign at" \
  "restore:the live data folder is unchanged" "restore:Your data folder is as it was"
at Restore "make restore refuses while running, keeps the old folder, restored world starts" \
  "restore:Refused while the server runs" "restore:the previous folder is kept, unchanged" \
  "restore:The restored world starts with make up" "restore:make restore is refused while this server runs"
at Rollback "rollback rehearsal on a disposable copy (5.3)" "own:5.3: rollback rehearsal"
at Preflight "release 0.0.3, backup folder checks, log rotation (1.1-1.4)" \
  "preflight-compose:Release is 0.0.3" "all:preflight-compose: " "own:Docker log rotation"
at Regression "make test, v0.0.2 gate, docs, and real settings pass" \
  "all:v0.0.1: " "all:v0.0.2: " "all:docs: " "own:scripts/test-all.sh: every part passed"

# --- Summary -------------------------------------------------------------------------

say ""
say "=== Summary"
say "Acceptance tests: $AT_PASS passed, $AT_FAIL failed, $AT_SKIP not complete"
say "Checks in this script: $N_PASS passed, $N_FAIL failed, $N_SKIP skipped"
if [ "$N_FAIL" -gt 0 ] || [ "$AT_FAIL" -gt 0 ]; then
  say "Result: FAIL"
  rc=1
elif [ "$N_SKIP" -gt 0 ] || [ "$AT_SKIP" -gt 0 ]; then
  say "Result: INCOMPLETE (nothing failed, but not every release check ran)"
  rc=1
else
  say "Result: PASS"
  rc=0
fi
say "Saved: $(rel "$RESULT") (suite logs in $(rel "$ALL_DIR")/)"
exit "$rc"
